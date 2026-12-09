import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import OpenFlowCore

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when the recording stopped because it reached `AudioRecorder.maxDuration`.
    var hitCap = false
}

enum RecorderError: LocalizedError {
    case microphoneDenied, noInputDevice, converterUnavailable, selectedDeviceUnavailable
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Allow Microphone access for OpenFlow in System Settings → Privacy & Security → Microphone."
        case .noInputDevice: "No microphone input is available. Check System Settings → Sound → Input."
        case .converterUnavailable: "Could not prepare audio conversion for this microphone."
        case .selectedDeviceUnavailable: "The selected microphone could not be opened."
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
    /// Called on the main queue when the microphone went away mid-recording and could not be reopened.
    /// What was captured so far is kept; the owner should stop and transcribe it.
    var onInterrupted: (() -> Void)?
    /// Called on the main queue after the audio route changed and recording resumed (e.g. Bluetooth profile switch).
    var onRouteChanged: (() -> Void)?

    private var engine: AVAudioEngine?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var accumulator = SampleAccumulator(maxSamples: RecordingLimits.maxSamples)
    private var peak: Float = 0
    private let lock = NSLock()
    /// Identifies the current recording so a late main-queue callback from an older one is ignored.
    private var session = 0
    private var configObserver: NSObjectProtocol?
    private var restartsThisSession = 0
    /// Route changes tolerated per recording before giving up and transcribing what was kept.
    static let maxRestarts = 4

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Starts recording from `deviceUID`, or from the macOS default input when nil.
    func start(deviceUID: String? = nil) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw RecorderError.microphoneDenied }
        cancel()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let deviceUID {
            guard var deviceID = AudioDevices.deviceID(forUID: deviceUID), let unit = input.audioUnit else {
                throw RecorderError.selectedDeviceUnavailable
            }
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw RecorderError.selectedDeviceUnavailable }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw RecorderError.converterUnavailable }
        self.converter = converter
        lock.withLock {
            accumulator.reset()
            accumulator.reserve(Self.sampleRate * 30)
            peak = 0
        }
        session += 1
        restartsThisSession = 0
        let currentSession = session
        installTap(on: input, format: format, converter: converter, session: currentSession)
        engine.prepare()
        try engine.start()
        self.engine = engine
        // Bluetooth headsets switch profile (and sample rate) right after capture starts, and devices can be
        // unplugged. AVAudioEngine stops itself on such changes; without this the recording silently goes quiet.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange(session: currentSession)
        }
    }

    private func installTap(on input: AVAudioInputNode, format: AVAudioFormat, converter: AVAudioConverter, session: Int) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter, session: session)
        }
    }

    /// Re-reads the input format and resumes into the same recording, keeping what was already captured.
    private func handleConfigurationChange(session changed: Int) {
        guard changed == session, let engine else { return }
        restartsThisSession += 1
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        flushConverter()
        let format = input.outputFormat(forBus: 0)
        guard restartsThisSession <= Self.maxRestarts,
              format.sampleRate > 0, format.channelCount > 0,
              let converter = AVAudioConverter(from: format, to: target) else {
            onInterrupted?()
            return
        }
        self.converter = converter
        installTap(on: input, format: format, converter: converter, session: changed)
        do {
            engine.prepare()
            if !engine.isRunning { try engine.start() }
            onRouteChanged?()
        } catch {
            onInterrupted?()
        }
    }

    private func removeConfigObserver() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
    }

    func stop() -> RecordedAudio {
        session += 1
        removeConfigObserver()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning { engine.stop() }
            self.engine = nil
        }
        flushConverter()
        converter = nil
        let (captured, hitCap, peakValue) = lock.withLock { () -> ([Int16], Bool, Float) in
            let drained = accumulator.drain()
            return (drained.samples, drained.hitCap, peak)
        }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            hitCap: hitCap
        )
    }

    func cancel() {
        stopEngine()
        lock.withLock { accumulator.reset(); peak = 0 }
    }

    private func stopEngine() {
        session += 1
        removeConfigObserver()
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
            peak = max(peak, reading.peak)
            return accumulator.append(chunk)
        }
        if result.accepted > 0 {
            let level = reading.level
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == session else { return }
                self.onLevel?(level)
            }
        }
        if result.becameFull {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session == session else { return }
                self.onCapReached?()
            }
        }
    }
}
