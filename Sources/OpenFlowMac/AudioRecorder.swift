import AVFoundation
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when the recording stopped because it reached `AudioRecorder.maxDuration`.
    var hitCap = false
    /// Loudness and speech measurements of the original recording. Nil for a retried take.
    var analysis: AudioAnalysis?
    /// Seconds between starting the engine and the first microphone buffer arriving (audio before that is lost).
    var startLatency: TimeInterval?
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
    static let sampleRate = RecordingLimits.sampleRate
    static let maxDuration = RecordingLimits.maxDuration

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second.
    var onLevel: ((Float) -> Void)?
    /// Called once on the main queue when the recording reaches `maxDuration`. Nothing more is captured after that;
    /// the owner should stop and transcribe what was kept.
    var onCapReached: (() -> Void)?
    /// Called once on the main queue when the first microphone audio of a recording arrives. A Bluetooth headset can
    /// take over a second to switch to its microphone, so the overlay shows "starting" until this fires.
    var onFirstAudio: (() -> Void)?

    /// Every engine start/stop runs here, off the main thread: starting a microphone can block for 100 ms to over a
    /// second (a Bluetooth headset switching profile), and the main thread must stay free to draw the overlay and
    /// to receive the shortcut's key-up.
    private let audioQueue = DispatchQueue(label: "dev.openflow.audio", qos: .userInitiated)

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var accumulator = SampleAccumulator(maxSamples: RecordingLimits.maxSamples)
    private var peak: Float = 0
    private var startedAt = Date()
    private var firstBufferAt: Date?
    private let lock = NSLock()

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Throws when the microphone permission is missing. Cheap; safe to call on the main thread.
    func preflight() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw RecorderError.microphoneDenied }
    }

    /// Starts recording without blocking the caller. `completion` runs on the main queue once the engine is running
    /// (or failed). Audio starts arriving shortly after; `onFirstAudio` marks that moment.
    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        do { try preflight() } catch { completion(.failure(error)); return }
        let token = nextSession()
        audioQueue.async { [self] in
            guard currentSession == token else { DispatchQueue.main.async { completion(.success(())) }; return }
            let result = Result { try startEngine(token: token) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Creates the audio engine's hardware objects ahead of the first recording so the first shortcut press is as
    /// quick as later ones. Opens no microphone and shows no indicator.
    func prewarm() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        audioQueue.async {
            let engine = AVAudioEngine()
            _ = engine.inputNode.outputFormat(forBus: 0)
            engine.prepare()
        }
    }

    private var sessionValue = 0
    private var currentSession: Int { lock.withLock { sessionValue } }
    /// Invalidates callbacks of any earlier recording and returns the id of the new one.
    private func nextSession() -> Int { lock.withLock { sessionValue += 1; return sessionValue } }
    private func isCurrent(_ id: Int) -> Bool { currentSession == id }

    private func startEngine(token: Int) throws {
        stopEngineLocked()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw RecorderError.converterUnavailable }
        self.converter = converter
        lock.withLock {
            accumulator.reset()
            accumulator.reserve(Self.sampleRate * 30)
            peak = 0
            startedAt = Date()
            firstBufferAt = nil
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter, session: token)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    /// Stops recording and hands back the audio on the main queue. Nothing here blocks the main thread: the engine
    /// shutdown, the quiet-speech boost and the WAV encoding all happen on the audio queue.
    func stop(completion: @escaping (RecordedAudio) -> Void) {
        _ = nextSession()
        audioQueue.async { [self] in
            let audio = stopAndCollect()
            DispatchQueue.main.async { completion(audio) }
        }
    }

    private func stopAndCollect() -> RecordedAudio {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning { engine.stop() }
            self.engine = nil
        }
        flushConverter()
        converter = nil
        let (captured, hitCap, peakValue, latency) = lock.withLock { () -> ([Int16], Bool, Float, TimeInterval?) in
            let drained = accumulator.drain()
            return (drained.samples, drained.hitCap, peak, firstBufferAt.map { $0.timeIntervalSince(startedAt) })
        }
        // Quiet speech is amplified and a little silence is added on both ends, so the first and last words are
        // not cut off at the file edge. `duration` stays the length of what was actually spoken/recorded.
        let prepared = AudioPreparer.prepare(captured)
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: prepared.samples, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            hitCap: hitCap,
            analysis: prepared.analysis,
            startLatency: latency
        )
    }

    /// Discards the recording. Returns immediately; the engine is shut down on the audio queue.
    func cancel() {
        _ = nextSession()
        audioQueue.async { [self] in
            stopEngineLocked()
            lock.withLock { accumulator.reset(); peak = 0 }
        }
    }

    private func stopEngineLocked() {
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
        lock.withLock { _ = accumulator.append(UnsafeBufferPointer(start: data, count: count)) }
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, session: Int) {
        // Once the cap is reached nothing more is kept, so nothing more is metered either.
        if lock.withLock({ accumulator.isFull }) { return }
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
        // Measure the converted 16-bit samples, so float, 16-bit and 32-bit microphones are all metered.
        let chunk = UnsafeBufferPointer(start: data, count: count)
        let reading = AudioMeter.measure(chunk)
        let result = lock.withLock { () -> SampleAccumulator.AppendResult in
            if firstBufferAt == nil {
                firstBufferAt = Date()
                Latency.mark("First microphone audio arrived")
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrent(session) else { return }
                    self.onFirstAudio?()
                }
            }
            peak = max(peak, reading.peak)
            return accumulator.append(chunk)
        }
        if result.accepted > 0 {
            let level = reading.level
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(session) else { return }
                self.onLevel?(level)
            }
        }
        if result.becameFull {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(session) else { return }
                self.onCapReached?()
            }
        }
    }
}
