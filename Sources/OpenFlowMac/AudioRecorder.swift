import AVFoundation
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    var hitDurationCap: Bool = false
}

enum RecorderError: LocalizedError {
    case microphoneDenied, noInputDevice, converterUnavailable
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Allow Microphone access for OpenFlow in System Settings → Privacy & Security → Microphone."
        case .noInputDevice: "No microphone input is available. Check System Settings → Sound → Input."
        case .converterUnavailable: "Could not prepare audio conversion for this microphone."
        }
    }
}

/// Captures microphone audio with AVAudioEngine and keeps it in memory as 16 kHz mono 16-bit PCM.
final class AudioRecorder: @unchecked Sendable {
    static let sampleRate = AudioCaptureLimits.sampleRate
    static let maxDuration: TimeInterval = AudioCaptureLimits.maxDuration

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second.
    var onLevel: ((Float) -> Void)?
    /// Called on the main queue once when the recording hits `maxDuration`. Capture has already stopped.
    var onCapReached: (() -> Void)?

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var samples: [Int16] = []
    private var peak: Float = 0
    private var hitDurationCap = false
    private var didNotifyCap = false
    private let lock = NSLock()

    var isRunning: Bool { engine?.isRunning ?? false }

    func start() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw RecorderError.microphoneDenied }
        cancel()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw RecorderError.converterUnavailable }
        self.converter = converter
        lock.withLock {
            samples = []
            samples.reserveCapacity(Self.sampleRate * 30)
            peak = 0
            hitDurationCap = false
            didNotifyCap = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    func stop() -> RecordedAudio {
        haltCapture()
        flushConverter()
        converter = nil
        let (captured, peakValue, capped) = lock.withLock { (samples, peak, hitDurationCap) }
        lock.withLock { samples = [] }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            hitDurationCap: capped
        )
    }

    func cancel() {
        haltCapture()
        converter = nil
        lock.withLock {
            samples = []
            peak = 0
            hitDurationCap = false
            didNotifyCap = false
        }
    }

    private func haltCapture() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        self.engine = nil
    }

    /// Pull any samples the converter was still holding so the end of the utterance is not dropped.
    private func flushConverter() {
        guard let converter else { return }
        let capacity = AVAudioFrameCount(target.sampleRate * 0.25)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error, let data = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        guard count > 0 else { return }
        appendConverted(UnsafeBufferPointer(start: data, count: count), metered: true)
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if lock.withLock({ hitDurationCap }) { return }

        let frames = Int(buffer.frameLength)
        var metered = false
        if frames > 0 {
            if let channel = buffer.floatChannelData?[0] {
                applyMeter(AudioLevelMeter.metrics(floats: channel, count: frames))
                metered = true
            } else if let channel = buffer.int16ChannelData?[0] {
                applyMeter(AudioLevelMeter.metrics(int16: channel, count: frames))
                metered = true
            } else if let channel = buffer.int32ChannelData?[0] {
                applyMeter(AudioLevelMeter.metrics(int32: channel, count: frames))
                metered = true
            }
        }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if provided {
                inputStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        guard count > 0 else { return }
        appendConverted(UnsafeBufferPointer(start: data, count: count), metered: metered)
    }

    private func applyMeter(_ metrics: (peak: Float, level: Float)) {
        lock.withLock { peak = max(peak, metrics.peak) }
        if let onLevel { DispatchQueue.main.async { onLevel(metrics.level) } }
    }

    private func appendConverted(_ converted: UnsafeBufferPointer<Int16>, metered: Bool) {
        var shouldNotifyCap = false
        lock.withLock {
            if hitDurationCap { return }
            if !metered {
                for sample in converted {
                    peak = max(peak, abs(Float(sample) / 32768))
                }
            }
            let room = AudioCaptureLimits.maxSampleCount - samples.count
            if room <= 0 {
                hitDurationCap = true
                shouldNotifyCap = !didNotifyCap
                didNotifyCap = true
                return
            }
            if converted.count <= room {
                samples.append(contentsOf: converted)
            } else {
                samples.append(contentsOf: converted.prefix(room))
                hitDurationCap = true
            }
            if samples.count >= AudioCaptureLimits.maxSampleCount {
                hitDurationCap = true
            }
            if hitDurationCap, !didNotifyCap {
                didNotifyCap = true
                shouldNotifyCap = true
            }
        }
        if shouldNotifyCap {
            DispatchQueue.main.async { [weak self] in
                self?.haltCapture()
                self?.onCapReached?()
            }
        }
    }
}
