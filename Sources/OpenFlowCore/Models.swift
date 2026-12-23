import Foundation

public struct TranscriptEntry: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let rawText: String
    public let cleanedText: String
    /// Name of the app that was frontmost when dictation started.
    public let appName: String?
    /// "dictation" or "command".
    public let mode: String?
    /// Human-readable description of the speech/cleanup engines used.
    public let engine: String?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        rawText: String,
        cleanedText: String,
        appName: String? = nil,
        mode: String? = nil,
        engine: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.rawText = rawText
        self.cleanedText = cleanedText
        self.appName = appName
        self.mode = mode
        self.engine = engine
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

/// How the dictation shortcut behaves.
public enum ShortcutMode: String, Codable, CaseIterable, Sendable {
    /// Hold to talk; double-tap to lock hands-free; press again to finish.
    case smart
    /// Press once to start, press again to stop.
    case toggle
    /// Hold to talk only. Releasing always stops.
    case pushToTalk
}

/// The key used to trigger dictation.
public enum TriggerKey: String, Codable, CaseIterable, Sendable {
    /// The Fn / Globe key on its own.
    case fn
    case rightOption
    case rightCommand
    /// The configurable modifier chord (+ optional key) below.
    case customShortcut
}

/// Which service turns speech into text and rewrites it.
public enum AIProvider: String, Codable, CaseIterable, Sendable {
    case groq
    case openAI
    /// Apple Speech, strictly on-device; local rule-based cleanup only.
    case appleOnDevice
}

public enum CleanupLevel: String, Codable, CaseIterable, Sendable {
    /// Insert the transcript as spoken (dictionary/snippets still apply).
    case none
    /// Punctuation, casing, filler removal; keep the wording.
    case light
    /// Polished rewrite: self-corrections, lists, grammar, tone for the app.
    case full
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

public struct AppSettings: Codable, Sendable, Equatable {
    /// Locale such as "en-US", or `AppSettings.autoLanguage` to let the cloud model detect it.
    public var localeIdentifier = Locale.current.identifier
    public static let autoLanguage = "auto"
    public var shortcutMode = ShortcutMode.smart
    public static let modifiersOnlyKeyCode: UInt16 = .max

    /// Legacy single-trigger fields (pre-0.11); kept so old settings files migrate. Use `shortcuts`.
    public var triggerKey = TriggerKey.fn
    public var shortcutKeyCode: UInt16 = 49
    public var shortcutModifiers = ShortcutModifiers.controlOption
    /// Recorded shortcuts for push-to-talk, hands-free, command mode and cancel.
    public var shortcuts = ShortcutBindings.defaults
    /// Hold the command shortcut to edit selected text by voice.
    public var commandModeEnabled = true
    public var automaticPaste = true
    public var restoreClipboard = true
    public var soundEnabled = true
    public var launchAtLogin = true
    public var historyLimit = 100
    public var dictionary: [DictionaryEntry] = []
    public var snippets: [Snippet] = []

    // AI
    public var provider = AIProvider.groq
    public var cleanupLevel = CleanupLevel.full
    public var groqTranscriptionModel = ProviderCatalog.defaultTranscriptionModel(for: .groq)
    public var groqCleanupModel = ProviderCatalog.defaultCleanupModel(for: .groq)
    public var openAITranscriptionModel = ProviderCatalog.defaultTranscriptionModel(for: .openAI)
    public var openAICleanupModel = ProviderCatalog.defaultCleanupModel(for: .openAI)
    /// Adapt tone/format to the frontmost app.
    public var contextAwareness = true
    /// Send the currently selected text (if readable through Accessibility) as context.
    public var useSelectedTextAsContext = false
    /// Use Apple on-device speech if the cloud request fails.
    public var appleSpeechFallback = true

    /// Legacy flag kept for older callers: true unless cleanup is off.
    public var cleanupEnabled: Bool {
        get { cleanupLevel != .none }
        set { cleanupLevel = newValue ? (cleanupLevel == .none ? .full : cleanupLevel) : .none }
    }

    public init() {}

    public func transcriptionModel(for provider: AIProvider) -> String {
        switch provider {
        case .groq: groqTranscriptionModel
        case .openAI: openAITranscriptionModel
        case .appleOnDevice: "apple-on-device"
        }
    }

    public func cleanupModel(for provider: AIProvider) -> String {
        switch provider {
        case .groq: groqCleanupModel
        case .openAI: openAICleanupModel
        case .appleOnDevice: "local-rules"
        }
    }

    enum CodingKeys: String, CodingKey {
        case localeIdentifier, shortcutMode, triggerKey, shortcuts, shortcutKeyCode, shortcutModifiers, commandModeEnabled,
             cleanupEnabled, cleanupLevel, automaticPaste, restoreClipboard, soundEnabled, launchAtLogin,
             historyLimit, dictionary, snippets, provider, groqTranscriptionModel, groqCleanupModel,
             openAITranscriptionModel, openAICleanupModel, contextAwareness, useSelectedTextAsContext,
             appleSpeechFallback
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        localeIdentifier = try values.decodeIfPresent(String.self, forKey: .localeIdentifier) ?? Locale.current.identifier
        shortcutMode = try values.decodeIfPresent(ShortcutMode.self, forKey: .shortcutMode) ?? .smart
        triggerKey = try values.decodeIfPresent(TriggerKey.self, forKey: .triggerKey) ?? defaults.triggerKey
        shortcutKeyCode = try values.decodeIfPresent(UInt16.self, forKey: .shortcutKeyCode) ?? 49
        shortcutModifiers = try values.decodeIfPresent(ShortcutModifiers.self, forKey: .shortcutModifiers) ?? .controlOption
        commandModeEnabled = try values.decodeIfPresent(Bool.self, forKey: .commandModeEnabled) ?? true
        shortcuts = try values.decodeIfPresent(ShortcutBindings.self, forKey: .shortcuts)
            ?? ShortcutBindings.migrated(trigger: triggerKey, chord: shortcutModifiers, keyCode: shortcutKeyCode)
        if let level = try values.decodeIfPresent(CleanupLevel.self, forKey: .cleanupLevel) {
            cleanupLevel = level
        } else {
            let legacy = try values.decodeIfPresent(Bool.self, forKey: .cleanupEnabled) ?? true
            cleanupLevel = legacy ? .full : .none
        }
        automaticPaste = try values.decodeIfPresent(Bool.self, forKey: .automaticPaste) ?? true
        restoreClipboard = try values.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? true
        soundEnabled = try values.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
        launchAtLogin = try values.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? true
        historyLimit = try values.decodeIfPresent(Int.self, forKey: .historyLimit) ?? 100
        dictionary = try values.decodeIfPresent([DictionaryEntry].self, forKey: .dictionary) ?? []
        snippets = try values.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        provider = try values.decodeIfPresent(AIProvider.self, forKey: .provider) ?? defaults.provider
        groqTranscriptionModel = try values.decodeIfPresent(String.self, forKey: .groqTranscriptionModel) ?? defaults.groqTranscriptionModel
        groqCleanupModel = try values.decodeIfPresent(String.self, forKey: .groqCleanupModel) ?? defaults.groqCleanupModel
        openAITranscriptionModel = try values.decodeIfPresent(String.self, forKey: .openAITranscriptionModel) ?? defaults.openAITranscriptionModel
        openAICleanupModel = try values.decodeIfPresent(String.self, forKey: .openAICleanupModel) ?? defaults.openAICleanupModel
        contextAwareness = try values.decodeIfPresent(Bool.self, forKey: .contextAwareness) ?? true
        useSelectedTextAsContext = try values.decodeIfPresent(Bool.self, forKey: .useSelectedTextAsContext) ?? false
        appleSpeechFallback = try values.decodeIfPresent(Bool.self, forKey: .appleSpeechFallback) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(localeIdentifier, forKey: .localeIdentifier)
        try c.encode(shortcutMode, forKey: .shortcutMode)
        try c.encode(triggerKey, forKey: .triggerKey)
        try c.encode(shortcuts, forKey: .shortcuts)
        try c.encode(shortcutKeyCode, forKey: .shortcutKeyCode)
        try c.encode(shortcutModifiers, forKey: .shortcutModifiers)
        try c.encode(commandModeEnabled, forKey: .commandModeEnabled)
        try c.encode(cleanupLevel, forKey: .cleanupLevel)
        try c.encode(automaticPaste, forKey: .automaticPaste)
        try c.encode(restoreClipboard, forKey: .restoreClipboard)
        try c.encode(soundEnabled, forKey: .soundEnabled)
        try c.encode(launchAtLogin, forKey: .launchAtLogin)
        try c.encode(historyLimit, forKey: .historyLimit)
        try c.encode(dictionary, forKey: .dictionary)
        try c.encode(snippets, forKey: .snippets)
        try c.encode(provider, forKey: .provider)
        try c.encode(groqTranscriptionModel, forKey: .groqTranscriptionModel)
        try c.encode(groqCleanupModel, forKey: .groqCleanupModel)
        try c.encode(openAITranscriptionModel, forKey: .openAITranscriptionModel)
        try c.encode(openAICleanupModel, forKey: .openAICleanupModel)
        try c.encode(contextAwareness, forKey: .contextAwareness)
        try c.encode(useSelectedTextAsContext, forKey: .useSelectedTextAsContext)
        try c.encode(appleSpeechFallback, forKey: .appleSpeechFallback)
    }
}

public enum ListeningMode: String, Codable, Sendable, Equatable {
    case hold
    case handsFree
    case command
}

public enum ProcessingStage: String, Codable, Sendable, Equatable {
    case transcribing
    case refining
    case inserting

    public var label: String {
        switch self {
        case .transcribing: "Transcribing…"
        case .refining: "Refining…"
        case .inserting: "Inserting…"
        }
    }
}

/// Shared lifecycle state across DictationController, Home, Menu Bar, and Overlay.
public enum DictationPhase: Sendable, Equatable {
    case idle
    case listening(ListeningMode)
    case processing(ProcessingStage)

    public var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    public var isProcessing: Bool {
        if case .processing = self { return true }
        return false
    }

    public var isBusy: Bool { self != .idle }

    public var homeHeadline: String {
        switch self {
        case .idle: "OpenFlow is ready"
        case .listening(.hold): "Listening…"
        case .listening(.handsFree): "Listening (Hands-free)…"
        case .listening(.command): "Listening (Command)…"
        case .processing(let stage): stage.label
        }
    }

    public var homeAccessibilityLabel: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening"
        case .processing(let stage): stage.label
        }
    }

    public var homeSymbol: String {
        switch self {
        case .idle: "waveform.circle"
        case .listening: "waveform.circle.fill"
        case .processing: "ellipsis.circle"
        }
    }

    public var statusBarSymbol: String {
        switch self {
        case .idle: "waveform"
        case .listening: "waveform.circle.fill"
        case .processing: "ellipsis.circle"
        }
    }

    public var primaryActionTitle: String {
        switch self {
        case .idle: "Start Dictation"
        case .listening: "Stop Dictation"
        case .processing(let stage): stage.label
        }
    }
}

public actor HistoryStore {
    public static let lastTranscriptKey = "lastTranscript"

    private let fileURL: URL
    private(set) public var limit: Int
    private nonisolated(unsafe) let defaults: UserDefaults

    public init(fileURL: URL, limit: Int = 100, defaults: UserDefaults = .standard) {
        self.fileURL = fileURL
        self.limit = max(0, limit)
        self.defaults = defaults
    }

    public func load() -> [TranscriptEntry] {
        guard limit > 0, let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoded = (try? JSONDecoder().decode([TranscriptEntry].self, from: data)) ?? []
        return Array(decoded.prefix(limit))
    }

    public func setLimit(_ newLimit: Int) throws {
        limit = max(0, newLimit)
        guard limit > 0 else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        guard let data = try? Data(contentsOf: fileURL),
              let existing = try? JSONDecoder().decode([TranscriptEntry].self, from: data) else { return }
        let trimmed = Array(existing.prefix(limit))
        if trimmed.count != existing.count {
            try writeEntries(trimmed)
        }
    }

    public func append(_ entry: TranscriptEntry) throws {
        guard limit > 0 else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        var entries = load()
        entries.insert(entry, at: 0)
        entries = Array(entries.prefix(limit))
        try writeEntries(entries)
    }

    public func clear() throws {
        defaults.removeObject(forKey: Self.lastTranscriptKey)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    public func replace(with entries: [TranscriptEntry]) throws {
        guard limit > 0 else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        try writeEntries(Array(entries.prefix(limit)))
    }

    private func writeEntries(_ entries: [TranscriptEntry]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }
}

