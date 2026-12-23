import AVFoundation
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when recording stopped because the 20-minute cap was hit.
    let didReachLimit: Bool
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
    static let sampleRate = SampleAccumulator.defaultSampleRate
    static let maxDuration: TimeInterval = SampleAccumulator.defaultMaxDuration   // 20 minutes

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second while below the cap.
    var onLevel: ((Float) -> Void)?
    /// Called once on the main queue when the 20-minute cap is reached.
    var onLimitReached: (() -> Void)?

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var accumulator: SampleAccumulator
    private let lock = NSLock()

    init(maxDuration: TimeInterval = AudioRecorder.maxDuration) {
        self.accumulator = SampleAccumulator(sampleRate: Self.sampleRate, maxDuration: maxDuration)
    }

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
            accumulator.reset(reserveSeconds: 30)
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
        let (captured, peakValue, hitCap) = lock.withLock {
            let result = (accumulator.samples, accumulator.peak, accumulator.didReachCap)
            accumulator.reset(reserveSeconds: 0)
            return result
        }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            didReachLimit: hitCap
        )
    }

    func cancel() {
        stopEngine()
        lock.withLock { accumulator.reset(reserveSeconds: 0) }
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
        let alreadyCapped = lock.withLock { accumulator.didReachCap }
        guard !alreadyCapped else { return }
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
        let slice = UnsafeBufferPointer(start: data, count: count)
        let reading = AudioLevelMeter.measureInt16(slice)
        lock.withLock {
            if let reading { _ = accumulator.recordReading(reading) }
            _ = accumulator.append(slice)
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        let alreadyCapped = lock.withLock { accumulator.didReachCap }
        guard !alreadyCapped else { return }

        let inputReading = Self.measureBuffer(buffer)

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
        let convertedSlice = UnsafeBufferPointer(start: data, count: max(0, count))
        // Fallback to the converted Int16 PCM slice if the input format exposed neither float, int16, nor int32 channel pointers.
        let effectiveReading = inputReading ?? AudioLevelMeter.measureInt16(convertedSlice)

        let (emitLevel, hitCapNow): (Float?, Bool) = lock.withLock {
            var levelToSend: Float?
            if let reading = effectiveReading, accumulator.recordReading(reading) {
                levelToSend = reading.normalizedLevel
            }
            let reachedNow = accumulator.append(convertedSlice)
            if accumulator.didReachCap {
                // Never emit a live waveform reading once the cap is hit.
                levelToSend = nil
            }
            return (levelToSend, reachedNow)
        }

        if hitCapNow {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let engine = self.engine, engine.isRunning {
                    engine.inputNode.removeTap(onBus: 0)
                    engine.stop()
                    self.engine = nil
                }
                self.onLimitReached?()
            }
            return
        }

        if let emitLevel, let onLevel {
            DispatchQueue.main.async { onLevel(emitLevel) }
        }
    }

    /// Computes peak and RMS level across float32, int16, and int32 AVAudioPCMBuffers (interleaved or non-interleaved).
    static func measureBuffer(_ buffer: AVAudioPCMBuffer) -> AudioLevelReading? {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return nil }
        let isInterleaved = buffer.format.isInterleaved

        if let floatChannels = buffer.floatChannelData {
            if isInterleaved {
                return AudioLevelMeter.measureFloat(UnsafeBufferPointer(start: floatChannels[0], count: frames * channels))
            }
            let readings = (0..<channels).compactMap { ch in
                AudioLevelMeter.measureFloat(UnsafeBufferPointer(start: floatChannels[ch], count: frames))
            }
            return AudioLevelMeter.combine(readings)
        }

        if let int16Channels = buffer.int16ChannelData {
            if isInterleaved {
                return AudioLevelMeter.measureInt16(UnsafeBufferPointer(start: int16Channels[0], count: frames * channels))
            }
            let readings = (0..<channels).compactMap { ch in
                AudioLevelMeter.measureInt16(UnsafeBufferPointer(start: int16Channels[ch], count: frames))
            }
            return AudioLevelMeter.combine(readings)
        }

        if let int32Channels = buffer.int32ChannelData {
            if isInterleaved {
                return AudioLevelMeter.measureInt32(UnsafeBufferPointer(start: int32Channels[0], count: frames * channels))
            }
            let readings = (0..<channels).compactMap { ch in
                AudioLevelMeter.measureInt32(UnsafeBufferPointer(start: int32Channels[ch], count: frames))
            }
            return AudioLevelMeter.combine(readings)
        }

        return nil
    }
}
