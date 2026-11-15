import Foundation

public struct TranscriptEntry: Codable, Identifiable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let rawText: String
    public let cleanedText: String

    public init(id: UUID = UUID(), createdAt: Date = Date(), rawText: String, cleanedText: String) {
        self.id = id
        self.createdAt = createdAt
        self.rawText = rawText
        self.cleanedText = cleanedText
    }
}

public protocol TranscriptionProvider: Sendable {
    var displayName: String { get }
    func transcribe(audioURL: URL, locale: Locale) async throws -> String
}

public struct DictionaryEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var spoken: String
    public var replacement: String
    public var isEnabled: Bool

    public init(id: UUID = UUID(), spoken: String, replacement: String, isEnabled: Bool = true) {
        self.id = id
        self.spoken = spoken
        self.replacement = replacement
        self.isEnabled = isEnabled
    }
}

public struct Snippet: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var trigger: String
    public var expansion: String
    public var isEnabled: Bool

    public init(id: UUID = UUID(), trigger: String, expansion: String, isEnabled: Bool = true) {
        self.id = id
        self.trigger = trigger
        self.expansion = expansion
        self.isEnabled = isEnabled
    }
}

public enum ShortcutMode: String, Codable, CaseIterable, Sendable {
    case smart
    case toggle
    case pushToTalk
}

public enum ShortcutModifiers: String, Codable, CaseIterable, Sendable {
    case controlOption
    case commandOption
    case commandShift
    case controlShift
    case optionShift
}

public struct ModifierChord: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let command = ModifierChord(rawValue: 1 << 0)
    public static let option = ModifierChord(rawValue: 1 << 1)
    public static let control = ModifierChord(rawValue: 1 << 2)
    public static let shift = ModifierChord(rawValue: 1 << 3)

    public static func required(for modifiers: ShortcutModifiers) -> ModifierChord {
        switch modifiers {
        case .controlOption: [.control, .option]
        case .commandOption: [.command, .option]
        case .commandShift: [.command, .shift]
        case .controlShift: [.control, .shift]
        case .optionShift: [.option, .shift]
        }
    }

    public func matchesExactly(_ modifiers: ShortcutModifiers) -> Bool {
        self == Self.required(for: modifiers)
    }
}

public struct AppSettings: Codable, Sendable {
    public var localeIdentifier = Locale.current.identifier
    public var shortcutMode = ShortcutMode.smart
    public static let modifiersOnlyKeyCode: UInt16 = .max

    public var shortcutKeyCode: UInt16 = 49
    public var shortcutModifiers = ShortcutModifiers.controlOption
    public var cleanupEnabled = true
    public var automaticPaste = true
    public var soundEnabled = true
    public var launchAtLogin = true
    public var historyLimit = 100
    public var dictionary: [DictionaryEntry] = []
    public var snippets: [Snippet] = []

    public init() {}

    enum CodingKeys: String, CodingKey {
        case localeIdentifier, shortcutMode, shortcutKeyCode, shortcutModifiers, cleanupEnabled,
             automaticPaste, soundEnabled, launchAtLogin, historyLimit, dictionary, snippets
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        localeIdentifier = try values.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? Locale.current.identifier
        shortcutMode = try values.decodeIfPresent(ShortcutMode.self, forKey: .shortcutMode) ?? .smart
        shortcutKeyCode = try values.decodeIfPresent(UInt16.self, forKey: .shortcutKeyCode) ?? 49
        shortcutModifiers = try values.decodeIfPresent(ShortcutModifiers.self, forKey: .shortcutModifiers) ?? .controlOption
        cleanupEnabled = try values.decodeIfPresent(Bool.self, forKey: .cleanupEnabled) ?? true
        automaticPaste = try values.decodeIfPresent(Bool.self, forKey: .automaticPaste) ?? true
        soundEnabled = try values.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
        launchAtLogin = try values.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
        historyLimit = try values.decodeIfPresent(Int.self, forKey: .historyLimit) ?? 100
        dictionary = try values.decodeIfPresent([DictionaryEntry].self, forKey: .dictionary) ?? []
        snippets = try values.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
    }
}

public actor HistoryStore {
    private let fileURL: URL
    private let limit: Int

    public init(fileURL: URL, limit: Int = 100) {
        self.fileURL = fileURL
        self.limit = limit
    }

    public func load() -> [TranscriptEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([TranscriptEntry].self, from: data)) ?? []
    }

    public func append(_ entry: TranscriptEntry) throws {
        var entries = load()
        entries.insert(entry, at: 0)
        entries = Array(entries.prefix(limit))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    public func replace(with entries: [TranscriptEntry]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Array(entries.prefix(limit)))
        try data.write(to: fileURL, options: .atomic)
    }
}

