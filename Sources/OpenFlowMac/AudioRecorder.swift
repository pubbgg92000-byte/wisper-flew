import AVFoundation
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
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
    static let sampleRate = 16_000
    static let maxDuration: TimeInterval = 10 * 60

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second.
    var onLevel: ((Float) -> Void)?

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var samples: [Int16] = []
    private var peak: Float = 0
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
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    func stop() -> RecordedAudio {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning { engine.stop() }
            self.engine = nil
        }
        flushConverter()
        converter = nil
        let (captured, peakValue) = lock.withLock { (samples, peak) }
        lock.withLock { samples = [] }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue
        )
    }

    func cancel() {
        stopEngine()
        lock.withLock { samples = []; peak = 0 }
    }

    private func stopEngine() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        if engine.isRunning { engine.stop() }
        self.engine = nil
        converter = nil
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
        lock.withLock {
            guard samples.count < Int(Self.maxDuration) * Self.sampleRate else { return }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let frames = Int(buffer.frameLength)
        if let channel = buffer.floatChannelData?[0], frames > 0 {
            var sum: Float = 0
            var localPeak: Float = 0
            for i in 0..<frames {
                let value = channel[i]
                sum += value * value
                localPeak = max(localPeak, abs(value))
            }
            let rms = sqrt(sum / Float(frames))
            let db = 20 * log10(max(rms, 0.000_01))
            let normalized = min(1, max(0, (db + 55) / 45))
            lock.withLock { peak = max(peak, localPeak) }
            if let onLevel { DispatchQueue.main.async { onLevel(normalized) } }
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
        lock.withLock {
            guard samples.count < Int(Self.maxDuration) * Self.sampleRate else { return }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
        }
    }
}
