import AudioToolbox
import AVFoundation
import Foundation
import OpenFlowCore

struct MicrophoneChoice: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
}

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when capture stopped because the 20-minute cap was reached.
    var hitDurationLimit = false
}

enum RecorderError: LocalizedError {
    case microphoneDenied, noInputDevice, converterUnavailable
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Allow Microphone access for OpenFlow in System Settings → Privacy & Security → Microphone."
        case .noInputDevice: DictationMicrophoneGate.missingStatusMessage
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
    /// Called on the main queue once, when the duration cap is reached.
    var onDurationLimit: (() -> Void)?
    /// Called on the main queue when the input device disappears. The session should stop.
    var onRouteLost: (() -> Void)?

    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var acceptRouteChanges = false
    private var activeDeviceID: String?
    private var routeArmedAt: Date?
    private var routeObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!
    private var samples: [Int16] = []
    private var preroll: [Int16] = []
    private var capturing = false
    private var peak: Float = 0
    private var hitDurationLimit = false
    private var didSignalLimit = false
    private let lock = NSLock()

    var isRunning: Bool { engine?.isRunning ?? false }

    /// Opens the microphone without saving speech. Safe to call again.
    func warm(inputDeviceUniqueID: String? = nil) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        // No input device: don't touch AVAudioEngine. inputNode can fail outside Swift's do/catch,
        // which made the shortcut look dead. Leave an in-progress take for the route-lost handler.
        if Self.inputDevicesMissing {
            if !isCapturing { shutdown() }
            return
        }
        if isRunning, deviceMatches(inputDeviceUniqueID) { return }
        try? openEngine(inputDeviceUniqueID: inputDeviceUniqueID, capturing: false)
    }

    func start(inputDeviceUniqueID: String? = nil) throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw RecorderError.microphoneDenied }
        if Self.inputDevicesMissing {
            if !isCapturing { shutdown() }
            throw RecorderError.noInputDevice
        }
        if isRunning, deviceMatches(inputDeviceUniqueID) {
            armCapture()
            return
        }
        try openEngine(inputDeviceUniqueID: inputDeviceUniqueID, capturing: true)
    }

    private var isCapturing: Bool { lock.withLock { capturing } }

    /// True only when CoreAudio reports zero input devices. A failed query does not block dictation.
    static var inputDevicesMissing: Bool {
        guard let count = connectedInputCount() else { return false }
        return !DictationMicrophoneGate.evaluate(connectedInputCount: count).canRecord
    }

    private func deviceMatches(_ uniqueID: String?) -> Bool {
        let choices = Self.availableInputs()
        let wanted: String? = {
            guard let uniqueID, choices.contains(where: { $0.id == uniqueID }) else { return nil }
            return uniqueID
        }()
        return activeDeviceID == wanted
    }

    private func armCapture() {
        lock.withLock {
            samples = preroll
            preroll.removeAll(keepingCapacity: true)
            peak = 0
            hitDurationLimit = false
            didSignalLimit = false
            capturing = true
        }
    }

    private func openEngine(inputDeviceUniqueID: String?, capturing: Bool) throws {
        shutdownEngine()
        acceptRouteChanges = false
        let engine = AVAudioEngine()
        try applyInputDevice(inputDeviceUniqueID, engine: engine)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw RecorderError.converterUnavailable }
        lock.withLock {
            samples = []
            preroll = []
            self.capturing = capturing
            peak = 0
            hitDurationLimit = false
            didSignalLimit = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        self.engine = engine
        observeRouteChanges(on: engine)
        routeArmedAt = Date()
        acceptRouteChanges = true
    }

    /// Devices the public AVFoundation discovery session can see. Nothing is invented.
    static func availableInputs() -> [MicrophoneChoice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        var seen = Set<String>()
        var choices: [MicrophoneChoice] = []
        for device in session.devices {
            let id = device.uniqueID
            let name = device.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !name.isEmpty, seen.insert(id).inserted else { continue }
            choices.append(MicrophoneChoice(id: id, name: name))
        }
        return choices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Input-capable CoreAudio devices. Nil when the device list cannot be read.
    static func connectedInputCount() -> Int? {
        guard let devices = audioDeviceIDs() else { return nil }
        return devices.reduce(0) { $0 + (hasInputStream($1) ? 1 : 0) }
    }

    func stop() -> RecordedAudio {
        let (captured, peakValue, limited) = lock.withLock {
            let result = (samples, peak, hitDurationLimit)
            capturing = false
            samples = []
            preroll = []
            peak = 0
            hitDurationLimit = false
            didSignalLimit = false
            return result
        }
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: captured, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: captured.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            hitDurationLimit: limited
        )
    }

    func cancel() {
        lock.withLock {
            capturing = false
            samples = []
            preroll = []
            peak = 0
            hitDurationLimit = false
            didSignalLimit = false
        }
    }

    func shutdown() {
        shutdownEngine()
        lock.withLock {
            capturing = false
            samples = []
            preroll = []
            peak = 0
        }
    }

    private func shutdownEngine() {
        acceptRouteChanges = false
        removeRouteObservers()
        guard let engine else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        self.engine = nil
    }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if lock.withLock({ hitDurationLimit }) { return }
        let capturingNow = lock.withLock { capturing }
        let metrics = Self.levelMetrics(from: buffer)
        if capturingNow, let metrics {
            lock.withLock { peak = max(peak, metrics.peak) }
            if let onLevel, !lock.withLock({ hitDurationLimit }) {
                let level = metrics.level
                DispatchQueue.main.async { onLevel(level) }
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
        let convertedPeak = count > 0 ? AudioLevelMeter.metrics(int16: data, count: count).peak : 0
        var reachedLimit = false
        if !capturingNow {
            lock.withLock {
                CapturePreroll.push(UnsafeBufferPointer(start: data, count: count), into: &preroll, maxCount: AudioCaptureLimits.prerollSampleCount)
            }
            return
        }
        lock.withLock {
            peak = max(peak, convertedPeak)
            guard samples.count < AudioCaptureLimits.maxSampleCount else {
                hitDurationLimit = true
                reachedLimit = true
                return
            }
            let room = AudioCaptureLimits.maxSampleCount - samples.count
            if count > room {
                samples.append(contentsOf: UnsafeBufferPointer(start: data, count: room))
                hitDurationLimit = true
                reachedLimit = true
            } else {
                samples.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
            }
        }
        if reachedLimit { signalDurationLimit() }
    }

    private func signalDurationLimit() {
        var signal = false
        lock.withLock {
            if !didSignalLimit {
                didSignalLimit = true
                signal = true
            }
        }
        guard signal, let onDurationLimit else { return }
        DispatchQueue.main.async { onDurationLimit() }
    }

    /// Float and integer PCM, including interleaved buffers that don't expose channel pointers.
    private static func levelMetrics(from buffer: AVAudioPCMBuffer) -> (peak: Float, level: Float)? {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return nil }
        if let channel = buffer.floatChannelData?[0] {
            return AudioLevelMeter.metrics(floats: channel, count: frames)
        }
        if let channel = buffer.int16ChannelData?[0] {
            return AudioLevelMeter.metrics(int16: channel, count: frames)
        }
        if let channel = buffer.int32ChannelData?[0] {
            return AudioLevelMeter.metrics(int32: channel, count: frames)
        }
        let audioBuffer = buffer.audioBufferList.pointee.mBuffers
        guard let data = audioBuffer.mData else { return nil }
        let channels = max(Int(buffer.format.channelCount), 1)
        let count = buffer.format.isInterleaved ? frames * channels : frames
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            return AudioLevelMeter.metrics(floats: data.assumingMemoryBound(to: Float.self), count: count)
        case .pcmFormatInt16:
            return AudioLevelMeter.metrics(int16: data.assumingMemoryBound(to: Int16.self), count: count)
        case .pcmFormatInt32:
            return AudioLevelMeter.metrics(int32: data.assumingMemoryBound(to: Int32.self), count: count)
        default:
            return nil
        }
    }

    private func applyInputDevice(_ uniqueID: String?, engine: AVAudioEngine) throws {
        let choices = Self.availableInputs()
        guard let uniqueID, choices.contains(where: { $0.id == uniqueID }) else {
            activeDeviceID = nil
            return
        }
        guard let deviceID = Self.audioDeviceID(matching: uniqueID),
              let unit = engine.inputNode.audioUnit else { throw RecorderError.noInputDevice }
        var selected = deviceID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &selected,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw RecorderError.noInputDevice }
        activeDeviceID = uniqueID
    }

    private func observeRouteChanges(on engine: AVAudioEngine) {
        removeRouteObservers()
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleRouteLoss()
        }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.acceptRouteChanges, let active = self.activeDeviceID else { return }
            guard let device = note.object as? AVCaptureDevice, device.uniqueID == active else { return }
            self.handleRouteLoss()
        }
    }

    private func handleRouteLoss() {
        guard acceptRouteChanges else { return }
        let inputsGone = Self.inputDevicesMissing
        let selectedGone = inputsGone || (activeDeviceID.map { id in !Self.availableInputs().contains { $0.id == id } } ?? false)
        if !selectedGone, let routeArmedAt, Date().timeIntervalSince(routeArmedAt) < 0.35 { return }
        acceptRouteChanges = false
        tapInstalled = false
        engine = nil
        removeRouteObservers()
        onRouteLost?()
    }

    private func removeRouteObservers() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
        routeObserver = nil
        disconnectObserver = nil
    }

    private static func audioDeviceIDs() -> [AudioDeviceID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &dataSize) == noErr else { return nil }
        if dataSize == 0 { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &dataSize, &devices) == noErr else { return nil }
        return devices
    }

    private static func hasInputStream(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &dataSize) == noErr && dataSize > 0
    }

    private static func audioDeviceID(matching uniqueID: String) -> AudioDeviceID? {
        audioDeviceIDs()?.first { deviceUID($0) == uniqueID }
    }

    private static func deviceUID(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var unmanaged: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &unmanaged) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr, let unmanaged else { return nil }
        return unmanaged.takeRetainedValue() as String
    }
}
