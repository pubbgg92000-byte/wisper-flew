import Foundation

/// Keeps at most one recoverable recording after a transcription failure.
public actor FailedTakeStore {
    public let fileURL: URL

    public init(directory: URL, filename: String = "failed-take.wav") {
        self.fileURL = directory.appendingPathComponent(filename)
    }

    public func save(_ wav: Data) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try wav.write(to: fileURL, options: .atomic)
    }

    public func load() -> Data? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    public func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    public func exists() -> Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }
}

/// UserDefaults keys that sit beside the on-disk history file.
public enum SessionDefaults {
    public static let lastTranscriptKey = "lastTranscript"

    public static func clearLastTranscript(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: lastTranscriptKey)
    }
}

/// Shared dictation phase so Home and the menu bar cannot disagree.
public enum DictationPhase: Equatable, Sendable {
    case idle
    case recording
    case processing
}

/// Result of an insertion attempt, decided only after Accessibility or Command-V finishes.
public enum InsertionResult: Equatable, Sendable {
    case pasted
    case copiedOnly(String)
    case skipped

    public static func afterAttempt(
        accessibilitySucceeded: Bool,
        pastePosted: Bool,
        copyMessage: String
    ) -> InsertionResult {
        if accessibilitySucceeded || pastePosted { return .pasted }
        return .copiedOnly(copyMessage)
    }
}
