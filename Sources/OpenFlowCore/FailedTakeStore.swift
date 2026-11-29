import Foundation

/// Keeps at most one recoverable recording after a transcription failure.
public actor FailedTakeStore {
    public static let fileName = "failed-take.wav"
    public let fileURL: URL

    public init(directory: URL, filename: String = FailedTakeStore.fileName) {
        self.fileURL = directory.appendingPathComponent(filename)
    }

    public static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    public static func fileExists(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(in: directory).path)
    }

    public static func removeFile(in directory: URL) {
        let url = fileURL(in: directory)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func save(_ wav: Data) throws {
        guard !wav.isEmpty else { return }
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
}

/// UserDefaults keys that sit beside the on-disk history file.
public enum SessionDefaults {
    public static let lastTranscriptKey = "lastTranscript"

    public static func clearLastTranscript(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: lastTranscriptKey)
    }
}

/// Result of an insertion attempt. A paste keystroke is not proof the field changed,
/// so a posted paste also leaves the transcript on the clipboard.
public enum InsertionResult: Equatable, Sendable {
    case pasted(String)
    case copiedOnly(String)

    public static func afterKeystroke(posted: Bool, restoreClipboard: Bool) -> InsertionResult {
        guard posted else {
            return .copiedOnly("Copied, but the paste keystroke could not be sent. Press ⌘V.")
        }
        if restoreClipboard {
            return .pasted("Inserted. The text stays on the clipboard for a few seconds — press ⌘V if you do not see it.")
        }
        return .pasted("Inserted and copied. Press ⌘V if you do not see it.")
    }
}
