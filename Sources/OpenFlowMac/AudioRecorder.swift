import AVFoundation
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when recording stopped because it reached `RecordingLimit.maxDuration`.
    var hitCap = false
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
    static let maxDuration = RecordingLimit.maxDuration

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second.
    /// Only reported for audio that is being kept.
    var onLevel: ((Float) -> Void)?
    /// Called once on the main queue when the recording reaches `maxDuration`. Nothing is kept after
    /// that point, so the owner should call `stop()` and use what was recorded.
    var onCapReached: (() -> Void)?

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var kept = CappedSampleBuffer(capacity: RecordingLimit.maxSamples(sampleRate: AudioRecorder.sampleRate))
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
        lock.withLock { kept.reset(reservingCapacity: Self.sampleRate * 30) }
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
        let captured = lock.withLock { () -> CappedSampleBuffer in
            let copy = kept
            kept.reset()
            return copy
        }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured.samples, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.samples.count, sampleRate: Self.sampleRate),
            peak: captured.peak,
            hitCap: captured.hitCap
        )
    }

    func cancel() {
        stopEngine()
        lock.withLock { kept.reset() }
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
        guard status != .error else { return }
        keep(output, reportLevel: false)
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        // Past the cap nothing is kept, so nothing is metered either: the waveform must not look
        // alive while audio is being dropped.
        if lock.withLock({ kept.hitCap }) { return }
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
        guard status != .error else { return }
        keep(output, reportLevel: true)
    }

    /// Stores converted samples and meters them. Peak and level come from the converted 16-bit
    /// samples, so they are right whatever sample format the microphone delivers.
    private func keep(_ output: AVAudioPCMBuffer, reportLevel: Bool) {
        let count = Int(output.frameLength)
        guard count > 0, let data = output.int16ChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: data, count: count)
        let (reachedCap, full) = lock.withLock { (kept.append(samples), kept.hitCap) }
        if reachedCap, let onCapReached { DispatchQueue.main.async { onCapReached() } }
        guard !full, reportLevel, let onLevel else { return }
        let level = AudioLevel.measure(samples).normalized
        DispatchQueue.main.async { onLevel(level) }
    }
}
