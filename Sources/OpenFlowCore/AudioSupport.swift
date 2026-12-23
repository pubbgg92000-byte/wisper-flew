import Foundation

public enum RecordingLimits {
    public static let sampleRate = 16_000
    /// A recording stops here and the controller transcribes what was kept. 12 minutes of 16 kHz mono 16-bit WAV is
    /// about 23 MB, which fits Groq's 25 MB upload limit; a longer recording would be rejected outright.
    public static let maxDuration: TimeInterval = 12 * 60
    public static var maxSamples: Int { Int(maxDuration) * sampleRate }
}

/// Keeps 16 kHz mono samples up to a hard cap. Once full it keeps what it has and refuses more,
/// so a long recording ends cleanly instead of silently dropping audio.
public struct SampleAccumulator: Sendable {
    public let maxSamples: Int
    public private(set) var samples: [Int16] = []
    public private(set) var isFull = false

    public struct AppendResult: Equatable, Sendable {
        public var accepted: Int
        /// True only for the append that reached the cap.
        public var becameFull: Bool
    }

    public init(maxSamples: Int) { self.maxSamples = max(0, maxSamples) }

    public mutating func reserve(_ count: Int) { samples.reserveCapacity(min(count, maxSamples)) }

    public mutating func reset() {
        samples = []
        isFull = false
    }

    /// Takes the samples and resets, leaving the accumulator ready for the next recording.
    public mutating func drain() -> (samples: [Int16], hitCap: Bool) {
        let result = (samples, isFull)
        reset()
        return result
    }

    /// Peak (0...1) of the newest `count` samples, or nil when there are not that many yet.
    public func recentPeak(_ count: Int) -> Float? {
        guard count > 0, samples.count >= count else { return nil }
        return samples[(samples.count - count)...].reduce(Float(0)) { max($0, abs(Float($1)) / 32768) }
    }

    @discardableResult
    public mutating func append(_ buffer: UnsafeBufferPointer<Int16>) -> AppendResult {
        guard !isFull else { return AppendResult(accepted: 0, becameFull: false) }
        let room = maxSamples - samples.count
        let take = min(room, buffer.count)
        if take > 0 { samples.append(contentsOf: buffer.prefix(take)) }
        if samples.count >= maxSamples {
            isFull = true
            return AppendResult(accepted: take, becameFull: true)
        }
        return AppendResult(accepted: take, becameFull: false)
    }
}

/// The most recent samples, kept while the microphone is open but nobody is dictating. When dictation starts, the
/// tail of this is put in front of the new recording, so speech that began just before (or just as) the shortcut was
/// pressed is still there.
public struct SampleRing: Sendable {
    public let capacity: Int
    private var storage: [Int16]
    private var next = 0
    public private(set) var count = 0

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = [Int16](repeating: 0, count: self.capacity)
    }

    public mutating func append(_ buffer: UnsafeBufferPointer<Int16>) {
        guard !buffer.isEmpty else { return }
        var source = buffer
        if source.count > capacity { source = UnsafeBufferPointer(rebasing: source.suffix(capacity)) }
        let first = min(source.count, capacity - next)
        for i in 0..<first { storage[next + i] = source[i] }
        let rest = source.count - first
        for i in 0..<rest { storage[i] = source[first + i] }
        next = (next + source.count) % capacity
        count = min(capacity, count + source.count)
    }

    /// Up to `n` of the newest samples, oldest first.
    public func last(_ n: Int) -> [Int16] {
        let take = max(0, min(n, count))
        guard take > 0 else { return [] }
        var out = [Int16]()
        out.reserveCapacity(take)
        let start = (next - take + capacity * 2) % capacity
        for i in 0..<take { out.append(storage[(start + i) % capacity]) }
        return out
    }

    public mutating func reset() { next = 0; count = 0 }
}

/// A Bluetooth headset that is switching to its microphone delivers buffers of exact zeros for up to a second or so
/// before real sound arrives. These helpers tell the two apart.
public enum DigitalSilence {
    /// True when any sample is non-zero, i.e. real microphone signal (even a quiet room is never exactly zero).
    public static func hasSignal(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        for sample in samples where sample != 0 { return true }
        return false
    }

    /// Removes the leading run of exact zeros, but only when real signal follows. A clip that is entirely zeros is
    /// left alone (it is a muted microphone, and the silence check should see it as it is).
    public static func trimLeading(_ samples: [Int16]) -> (samples: [Int16], trimmed: Int) {
        guard let firstSignal = samples.firstIndex(where: { $0 != 0 }), firstSignal > 0 else { return (samples, 0) }
        return (Array(samples[firstSignal...]), firstSignal)
    }
}

/// Peak and RMS level of converted 16-bit samples. Metering the converted output means any microphone
/// format (float, 16-bit, 24/32-bit) is measured, instead of only buffers that expose `floatChannelData`.
public enum AudioMeter {
    public struct Reading: Equatable, Sendable {
        /// Peak absolute value, 0...1.
        public var peak: Float
        /// Normalized loudness for the overlay, 0...1.
        public var level: Float
        public var rms: Float = 0
    }

    public static func measure(_ samples: UnsafeBufferPointer<Int16>) -> Reading {
        guard !samples.isEmpty else { return Reading(peak: 0, level: 0) }
        var sum: Float = 0
        var peak: Float = 0
        for raw in samples {
            let value = Float(raw) / 32768
            sum += value * value
            peak = max(peak, abs(value))
        }
        let rms = (sum / Float(samples.count)).squareRoot()
        let db = 20 * log10(max(rms, 0.000_01))
        return Reading(peak: min(1, peak), level: min(1, max(0, (db + 55) / 45)), rms: rms)
    }
}

/// One retained recording after a failed transcription, so the user can retry without re-speaking.
/// There is only ever one file: a newer take replaces it, and success or cancel deletes it.
public final class FailedTakeStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    public init(directory: URL) {
        fileURL = directory.appendingPathComponent("last-failed-take.wav")
    }

    public var exists: Bool { lock.withLock { FileManager.default.fileExists(atPath: fileURL.path) } }

    public func save(_ wav: Data) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try wav.write(to: fileURL, options: .atomic)
            // Audio is sensitive: owner-only permissions.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
    }

    public func load() -> Data? { lock.withLock { try? Data(contentsOf: fileURL) } }

    public func discard() {
        lock.withLock { try? FileManager.default.removeItem(at: fileURL) }
    }
}

/// What the app is doing right now. Home, the menu bar and the overlay all read this one value.
public enum DictationStage: Equatable, Sendable {
    case idle, listening, transcribing, refining, inserting

    public var isBusy: Bool { self != .idle && self != .listening }
    public var isActive: Bool { self != .idle }

    /// Short honest label. No percentages: the stages do not report progress.
    public var label: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening…"
        case .transcribing: "Transcribing…"
        case .refining: "Refining…"
        case .inserting: "Inserting…"
        }
    }

    public var headline: String { self == .idle ? "OpenFlow is ready" : label }
}

public enum ElapsedTime {
    /// "0:07", "12:03", "1:02:03".
    public static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// The text "Paste Last Transcript" inserts. Persisted only while history is kept, and cleared with history.
public final class LastTranscriptStore {
    public static let defaultsKey = "lastTranscript"
    private let defaults: UserDefaults
    private var memory: String?

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var value: String? {
        if let memory, !memory.isEmpty { return memory }
        let stored = defaults.string(forKey: Self.defaultsKey)
        return stored?.isEmpty == false ? stored : nil
    }

    public func remember(_ text: String, persist: Bool) {
        memory = text
        if persist { defaults.set(text, forKey: Self.defaultsKey) } else { defaults.removeObject(forKey: Self.defaultsKey) }
    }

    public func forget() {
        memory = nil
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}

/// Which microphone connections are slow enough to start that "Keep microphone ready" keeps them open between
/// dictations. Takes the CoreAudio transport type of the input device (a four-character code).
public enum MicrophoneReadiness {
    static func fourCC(_ code: String) -> UInt32 { code.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
    /// Bluetooth ('blue') and Bluetooth LE ('blea') headsets: 1–2 s to bring up the microphone link.
    public static let bluetoothTransports: Set<UInt32> = [fourCC("blue"), fourCC("blea")]
    /// An iPhone or iPad used as the Mac's microphone, over USB ('ccwd') or wirelessly ('ccwl'): about 0.8–1.8 s.
    public static let continuityTransports: Set<UInt32> = [fourCC("ccwd"), fourCC("ccwl")]

    public static func isBluetooth(transport: UInt32) -> Bool { bluetoothTransports.contains(transport) }
    public static func isContinuity(transport: UInt32) -> Bool { continuityTransports.contains(transport) }
    /// Continuity mics sometimes report an unknown transport. The device name still says iPhone or iPad.
    public static func isContinuity(transport: UInt32, name: String, uid: String) -> Bool {
        isContinuity(transport: transport) || looksLikePhoneMicrophone(name: name, uid: uid)
    }
    public static func looksLikePhoneMicrophone(name: String, uid: String) -> Bool {
        let n = name.lowercased()
        let u = uid.lowercased()
        return n.contains("iphone") || n.contains("ipad") || u.contains("iphone") || u.contains("ipad")
    }
    /// Bluetooth speakerphones (JBL, Echo, and similar) drop to 8–16 kHz call quality and take many seconds to start.
    public static func isCallQuality(bluetooth: Bool, sampleRate: Double) -> Bool {
        bluetooth && sampleRate > 0 && sampleRate <= 16_000
    }
    /// Built-in, USB, wired and virtual microphones start in about 100 ms and are not kept open.
    public static func isSlowToStart(transport: UInt32) -> Bool { isBluetooth(transport: transport) || isContinuity(transport: transport) }
    public static func isSlowToStart(transport: UInt32, name: String, uid: String) -> Bool {
        isBluetooth(transport: transport) || isContinuity(transport: transport, name: name, uid: uid)
    }
}

/// One connected input, used to pick which microphone OpenFlow records from.
public struct MicrophoneCandidate: Equatable, Sendable {
    public var uid: String
    public var name: String
    public var bluetooth: Bool
    public var continuity: Bool
    public var callQuality: Bool

    public init(uid: String, name: String, bluetooth: Bool, continuity: Bool, callQuality: Bool) {
        self.uid = uid
        self.name = name
        self.bluetooth = bluetooth
        self.continuity = continuity
        self.callQuality = callQuality
    }
}

/// Picks the microphone OpenFlow records from.
public enum MicrophoneChoice {
    /// A chosen UID wins when that device is still connected. Otherwise an iPhone or iPad Continuity mic is preferred,
    /// then a full-quality input over a Bluetooth speakerphone, then the system default.
    public static func uid(chosen: String?, devices: [MicrophoneCandidate], defaultUID: String?) -> String? {
        if let chosen, devices.contains(where: { $0.uid == chosen }) { return chosen }
        if let phone = devices.first(where: { $0.continuity }) { return phone.uid }
        if let fallback = defaultUID, let def = devices.first(where: { $0.uid == fallback }) {
            if def.callQuality, let better = devices.first(where: { !$0.callQuality && !$0.bluetooth }) {
                return better.uid
            }
            return def.uid
        }
        return devices.first(where: { !$0.callQuality })?.uid ?? devices.first?.uid ?? defaultUID
    }
}

/// After AUHAL is bound to a chosen device, AVAudioEngine's output format can still describe the system default
/// (for example an 8 kHz Bluetooth speaker) while the hardware format is the chosen microphone. Capture must follow
/// the hardware format, or the tap delivers no buffers.
public enum CaptureFormatChoice {
    public static func hardwareIsUsable(sampleRate: Double, channelCount: Int) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    /// Prefer the bound device's hardware format whenever it is usable.
    public static func useHardwareFormat(hardwareRate: Double, hardwareChannels: Int, outputRate: Double, outputChannels: Int) -> Bool {
        hardwareIsUsable(sampleRate: hardwareRate, channelCount: hardwareChannels)
            || !(outputRate > 0 && outputChannels > 0)
    }
}
