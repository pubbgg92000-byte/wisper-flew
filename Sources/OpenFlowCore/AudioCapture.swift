import Foundation

public enum RecordingLimit {
    /// Longest single recording. At this point capture stops and what was recorded is transcribed.
    public static let maxDuration: TimeInterval = 20 * 60
    /// How long before the limit the user is warned.
    public static let warningLeadTime: TimeInterval = 60

    public static func maxSamples(sampleRate: Int) -> Int { Int(maxDuration) * sampleRate }

    public static func isNearLimit(elapsed: TimeInterval) -> Bool {
        elapsed >= maxDuration - warningLeadTime
    }
}

/// Peak and meter level of a block of 16-bit PCM. Measured on the converted samples that are
/// actually kept, so it does not depend on the microphone's native buffer format.
public struct AudioLevel: Equatable, Sendable {
    /// Largest absolute sample, 0...1.
    public var peak: Float
    /// Loudness mapped to 0...1 for a level meter.
    public var normalized: Float

    public init(peak: Float, normalized: Float) {
        self.peak = peak
        self.normalized = normalized
    }

    public static let silent = AudioLevel(peak: 0, normalized: 0)

    public static func measure(_ samples: UnsafeBufferPointer<Int16>) -> AudioLevel {
        guard !samples.isEmpty else { return .silent }
        var sum: Float = 0
        var peak: Float = 0
        for sample in samples {
            let value = Float(sample) / 32_768
            sum += value * value
            peak = max(peak, abs(value))
        }
        let rms = (sum / Float(samples.count)).squareRoot()
        let decibels = 20 * log10(max(rms, 0.000_01))
        return AudioLevel(peak: min(1, peak), normalized: min(1, max(0, (decibels + 55) / 45)))
    }

    public static func measure(_ samples: [Int16]) -> AudioLevel {
        samples.withUnsafeBufferPointer { measure($0) }
    }
}

/// Recorded samples with a hard cap. Once the cap is reached nothing more is kept and `hitCap` stays set.
public struct CappedSampleBuffer: Sendable {
    public let capacity: Int
    public private(set) var samples: [Int16] = []
    public private(set) var peak: Float = 0
    public private(set) var hitCap = false

    public init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    /// Keeps as much of `new` as fits. Returns true only for the call that reaches the cap.
    @discardableResult
    public mutating func append(_ new: UnsafeBufferPointer<Int16>) -> Bool {
        guard !hitCap else { return false }
        let kept = min(capacity - samples.count, new.count)
        if kept > 0 {
            let slice = UnsafeBufferPointer(rebasing: new[..<kept])
            samples.append(contentsOf: slice)
            peak = max(peak, AudioLevel.measure(slice).peak)
        }
        guard samples.count >= capacity else { return false }
        hitCap = true
        return true
    }

    @discardableResult
    public mutating func append(_ new: [Int16]) -> Bool {
        new.withUnsafeBufferPointer { append($0) }
    }

    public mutating func reset(reservingCapacity reserve: Int = 0) {
        samples = []
        if reserve > 0 { samples.reserveCapacity(min(reserve, capacity)) }
        peak = 0
        hitCap = false
    }
}

/// What is known about the one recording kept after a failed transcription.
public struct FailedAudioInfo: Codable, Equatable, Sendable {
    public var createdAt: Date
    public var duration: TimeInterval
    /// "dictation" or "command".
    public var mode: String
    public var reason: String
    public var appName: String?

    public init(createdAt: Date = Date(), duration: TimeInterval, mode: String, reason: String, appName: String? = nil) {
        self.createdAt = createdAt
        self.duration = duration
        self.mode = mode
        self.reason = reason
        self.appName = appName
    }
}

/// Keeps at most one WAV on disk so a failed transcription can be retried.
/// Audio is only ever written here after a failure; a newer save replaces the older file.
public struct FailedAudioStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public var audioURL: URL { directory.appendingPathComponent("failed-dictation.wav") }
    var infoURL: URL { directory.appendingPathComponent("failed-dictation.json") }

    public func save(wav: Data, info: FailedAudioInfo) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        clear()
        try wav.write(to: audioURL, options: .atomic)
        try JSONEncoder().encode(info).write(to: infoURL, options: .atomic)
        for url in [audioURL, infoURL] {
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// The kept recording, if both the audio and its description are present.
    public func pending() -> FailedAudioInfo? {
        guard FileManager.default.fileExists(atPath: audioURL.path),
              let data = try? Data(contentsOf: infoURL) else { return nil }
        return try? JSONDecoder().decode(FailedAudioInfo.self, from: data)
    }

    public func loadAudio() -> Data? {
        guard let data = try? Data(contentsOf: audioURL), !data.isEmpty else { return nil }
        return data
    }

    public func clear() {
        for url in [audioURL, infoURL] { try? FileManager.default.removeItem(at: url) }
    }
}
