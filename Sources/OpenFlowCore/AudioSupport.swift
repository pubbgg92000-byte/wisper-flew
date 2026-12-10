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

/// Peak and RMS level of converted 16-bit samples. Metering the converted output means any microphone
/// format (float, 16-bit, 24/32-bit) is measured, instead of only buffers that expose `floatChannelData`.
public enum AudioMeter {
    public struct Reading: Equatable, Sendable {
        /// Peak absolute value, 0...1.
        public var peak: Float
        /// Normalized loudness for the overlay, 0...1.
        public var level: Float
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
        return Reading(peak: min(1, peak), level: min(1, max(0, (db + 55) / 45)))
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
