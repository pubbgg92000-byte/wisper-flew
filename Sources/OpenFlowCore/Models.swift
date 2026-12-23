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
    /// Bumped when a release changes defaults that existing settings files must be moved to (see `SettingsMigration`).
    public static let currentVersion = 5
    public var settingsVersion = AppSettings.currentVersion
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
    /// Read a little text around the cursor so capitals, spacing and names match what is already there. It is sent to
    /// the cleanup model together with the transcript. Never read from password fields or terminals.
    public var useSurroundingText = true
    /// Use Apple on-device speech if the cloud request fails.
    public var appleSpeechFallback = true

    // Learning
    /// Learn words from edits you make to inserted text and from terms you use often. All stored on this Mac.
    public var autoLearn = true
    /// How many times the same correction must be seen before it becomes an automatic replacement (1 or 2).
    public var learnThreshold = 2
    public var learnedWords: [LearnedWord] = []
    /// Personal speaker profile (names, projects, accent, style) used for speech hints and cleanup.
    public var profile = PersonalProfile()

    // Microphone
    /// Keep a slow-starting microphone (Bluetooth, or an iPhone/iPad used as a microphone) open between dictations, remembering the last second or so, so speech is caught
    /// from the moment the shortcut is pressed. A Bluetooth headset otherwise needs 1–2 s to bring up its microphone
    /// link, and everything said in that time is lost. It stays open only for `keepMicrophoneReadyMinutes` after the
    /// last dictation (0.16). While it is open macOS shows its orange microphone indicator and a headset plays at call quality.
    public var keepMicrophoneReady = true
    /// Release the kept-open microphone this many minutes after the last dictation. 0 means never while the Mac is in
    /// use. It also closes when the screen locks or the Mac sleeps.
    public var keepMicrophoneReadyMinutes = MicrophoneKeepReady.defaultIdleMinutes
    /// Unique ID of the microphone to dictate with, or nil to pick automatically: an iPhone/iPad Continuity mic when
    /// one is connected, otherwise a full-quality input, otherwise the system default.
    public var inputDeviceUID: String?

    /// Legacy flag kept for older callers: true unless cleanup is off.
    public var cleanupEnabled: Bool {
        get { cleanupLevel != .none }
        set { cleanupLevel = newValue ? (cleanupLevel == .none ? .full : cleanupLevel) : .none }
    }

    public init() {}

    /// Settings with learned corrections added to the dictionary. Use this copy for transcription and cleanup.
    public func withLearnedVocabulary() -> AppSettings {
        var copy = self
        copy.dictionary = LearnedVocabulary.effectiveDictionary(base: dictionary, learned: learnedWords)
        return copy
    }

    /// Preferred spellings for the cleanup model: the Dictionary first, then active learned words.
    public var spellingTerms: [String] {
        var seen = Set<String>()
        return (PromptBuilder.dictionaryTerms(dictionary) + profile.cleanedTerms + LearnedVocabulary.spellingTerms(learned: learnedWords))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// Vocabulary for the speech model's hint: Dictionary, personal profile, learned and pending words, then snippet triggers.
    public var hintTerms: [String] {
        var terms = dictionary.filter(\.isEnabled).map(\.replacement)
        terms += profile.cleanedTerms
        terms += LearnedVocabulary.hintTerms(learned: learnedWords)
        terms += snippets.filter(\.isEnabled).map(\.trigger)
        return terms
    }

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
             appleSpeechFallback, settingsVersion, autoLearn, learnThreshold, learnedWords,
             keepMicrophoneReady, keepMicrophoneReadyMinutes, inputDeviceUID, profile, useSurroundingText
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
        // A file without a version was written before 0.12 and still needs the one-time migration.
        settingsVersion = try values.decodeIfPresent(Int.self, forKey: .settingsVersion) ?? 1
        autoLearn = try values.decodeIfPresent(Bool.self, forKey: .autoLearn) ?? true
        learnThreshold = min(2, max(1, try values.decodeIfPresent(Int.self, forKey: .learnThreshold) ?? 2))
        learnedWords = try values.decodeIfPresent([LearnedWord].self, forKey: .learnedWords) ?? []
        profile = try values.decodeIfPresent(PersonalProfile.self, forKey: .profile) ?? PersonalProfile()
        keepMicrophoneReady = try values.decodeIfPresent(Bool.self, forKey: .keepMicrophoneReady) ?? defaults.keepMicrophoneReady
        keepMicrophoneReadyMinutes = max(0, try values.decodeIfPresent(Int.self, forKey: .keepMicrophoneReadyMinutes) ?? defaults.keepMicrophoneReadyMinutes)
        inputDeviceUID = try values.decodeIfPresent(String.self, forKey: .inputDeviceUID)
        useSurroundingText = try values.decodeIfPresent(Bool.self, forKey: .useSurroundingText) ?? defaults.useSurroundingText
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
        try c.encode(keepMicrophoneReady, forKey: .keepMicrophoneReady)
        try c.encode(keepMicrophoneReadyMinutes, forKey: .keepMicrophoneReadyMinutes)
        try c.encodeIfPresent(inputDeviceUID, forKey: .inputDeviceUID)
        try c.encode(groqTranscriptionModel, forKey: .groqTranscriptionModel)
        try c.encode(groqCleanupModel, forKey: .groqCleanupModel)
        try c.encode(openAITranscriptionModel, forKey: .openAITranscriptionModel)
        try c.encode(openAICleanupModel, forKey: .openAICleanupModel)
        try c.encode(contextAwareness, forKey: .contextAwareness)
        try c.encode(useSelectedTextAsContext, forKey: .useSelectedTextAsContext)
        try c.encode(useSurroundingText, forKey: .useSurroundingText)
        try c.encode(appleSpeechFallback, forKey: .appleSpeechFallback)
        try c.encode(settingsVersion, forKey: .settingsVersion)
        try c.encode(autoLearn, forKey: .autoLearn)
        try c.encode(learnThreshold, forKey: .learnThreshold)
        try c.encode(learnedWords, forKey: .learnedWords)
        try c.encode(profile, forKey: .profile)
    }
}

/// One-time upgrades of an existing settings file to the current defaults.
public enum SettingsMigration {
    /// Moves settings written by an older version forward. Returns true when anything changed (so it should be saved).
    /// - Parameter seedTerms: personal vocabulary to start the learned list with (added once, as "added by you").
    @discardableResult
    public static func apply(to settings: inout AppSettings, seedTerms: [String] = [], seedProfile: PersonalProfile? = nil) -> Bool {
        guard settings.settingsVersion < AppSettings.currentVersion else { return false }
        if settings.settingsVersion < 2 {
            // 0.12: Groq's whisper-large-v3 is the default; the turbo variant misheard numbers and codes.
            if settings.groqTranscriptionModel == "whisper-large-v3-turbo" {
                settings.groqTranscriptionModel = ProviderCatalog.defaultTranscriptionModel(for: .groq)
            }
            for term in seedTerms { LearnedVocabulary.addManual(term, into: &settings.learnedWords) }
        }
        if settings.settingsVersion < 3 {
            // 0.14: catch speech from the moment the shortcut is pressed. Keep a Bluetooth microphone ready, and keep it
            // open while the Mac is in use (it closes on lock or sleep) instead of closing after 15 idle minutes.
            settings.keepMicrophoneReady = true
            settings.keepMicrophoneReadyMinutes = 0
        }
        if settings.settingsVersion < 4 {
            // 0.15: remove any invalid placeholder corrections (e.g. "Queue another message…") and seed profile once.
            LearnedVocabulary.pruneInvalidCorrections(in: &settings.learnedWords)
            if settings.profile.isEmpty, let seedProfile {
                settings.profile = seedProfile
            } else if settings.profile.accentNote.isEmpty {
                settings.profile.accentNote = PersonalProfile.defaultAccentNote(for: settings.localeIdentifier)
            }
        }
        if settings.settingsVersion < 5 {
            // 0.16: the microphone is kept ready for 15 minutes after a dictation instead of all day. People who had
            // turned it off because it never closed get the new behavior once; after that their choice sticks.
            if settings.keepMicrophoneReadyMinutes == 0 {
                settings.keepMicrophoneReadyMinutes = MicrophoneKeepReady.defaultIdleMinutes
                settings.keepMicrophoneReady = true
            }
            settings.restoreClipboard = true
        }
        settings.settingsVersion = AppSettings.currentVersion
        return true
    }
}

public actor HistoryStore {
    private let fileURL: URL
    private var limit: Int

    public init(fileURL: URL, limit: Int = 100) {
        self.fileURL = fileURL
        self.limit = max(0, limit)
    }

    /// Persists a new retention limit: older entries beyond it are removed from the file, not just hidden.
    public func setLimit(_ newLimit: Int) throws {
        limit = max(0, newLimit)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let entries = load()
        if limit == 0 {
            try clear()
        } else if entries.count > limit {
            try replace(with: entries)
        }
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

