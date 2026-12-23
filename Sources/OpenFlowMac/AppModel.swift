import AppKit
import Foundation
import SwiftUI
import OpenFlowCore

enum DashboardTab: Hashable {
    case home, history, dictionary, personalize, ai, settings
}

@MainActor
final class AppModel: ObservableObject {
    @Published var selectedTab: DashboardTab = .home
    /// When set, the matching History row opens immediately in edit/train mode ("Fix Last Dictation…").
    @Published var trainingEntryID: UUID?
    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            if settings.historyLimit != oldValue.historyLimit { Task { await applyHistoryLimit() } }
        }
    }
    @Published var history: [TranscriptEntry] = []
    @Published var stateText = "Ready"
    /// The one source of truth for what dictation is doing. Home, the menu bar and the overlay all read it.
    @Published var stage: DictationStage = .idle
    @Published var isRecording = false
    /// What the microphone is doing, for the menu bar and Settings.
    @Published var microphoneStatus: MicrophoneStatus = .off
    /// A failed transcription kept its audio on disk and can be retried.
    @Published var retryAvailable = false
    @Published var permissionRevision = 0
    @Published var launchAtLoginNote: String?
    @Published var permissionWarning: String?

    // Live permission state (refreshed on a timer).
    @Published private(set) var microphoneGranted = false
    @Published private(set) var speechGranted = false
    @Published private(set) var accessibilityTrusted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published var shortcutListenerActive = false
    /// The default microphone, for the "Keep microphone ready" suggestion.
    @Published private(set) var inputDeviceName: String?
    @Published private(set) var inputIsBluetooth = false
    /// The microphone in use is slow to start (Bluetooth or an iPhone/iPad Continuity mic), so it benefits from being kept ready.
    @Published private(set) var inputIsSlowToStart = false
    /// The microphone in use is an iPhone or iPad (Continuity).
    @Published private(set) var inputIsContinuity = false
    /// Microphones that are connected now, for the picker in Settings.
    @Published private(set) var inputDevices: [AudioInputInfo.Device] = []
    /// An iPhone or iPad is plugged in over USB, but Continuity Camera is not offering its microphone.
    @Published private(set) var phoneAttachedWithoutMic = false

    // API keys: only presence is published; the key itself stays in the Keychain.
    @Published private(set) var storedKeys: Set<AIProvider> = []
    @Published var connectionStatus: [AIProvider: String] = [:]
    @Published var testingProvider: AIProvider?

    var onSettingsChanged: (() -> Void)?
    var onStartStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onReleaseMicrophone: (() -> Void)?
    var onWarmUpMicrophone: (() -> Void)?
    var onRetry: (() -> Void)?
    var onDiscardRetry: (() -> Void)?
    var requestDashboard: (() -> Void)?
    var onStartPractice: ((@escaping (Float) -> Void, @escaping (String) -> Void) -> Bool)?
    var onStopPractice: ((String, @escaping (Result<(heard: String, corrections: [LearnedCorrection]), Error>) -> Void) -> Void)?
    var onCancelPractice: (() -> Void)?
    /// Called when a Settings shortcut recorder starts/stops capturing, so global shortcuts pause.
    var onShortcutRecording: ((Bool) -> Void)?

    let appSupportURL: URL
    private let settingsURL: URL
    private let historyStore: HistoryStore

    init(appSupportURL: URL) {
        self.appSupportURL = appSupportURL
        settingsURL = appSupportURL.appendingPathComponent("settings.json")
        var loaded: AppSettings
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            loaded = decoded
        } else {
            loaded = AppSettings()
        }
        if !UserDefaults.standard.bool(forKey: "didAdoptSmartShortcut") {
            loaded.shortcutMode = .smart
            UserDefaults.standard.set(true, forKey: "didAdoptSmartShortcut")
        }
        // One-time move to the Wispr-style default: hold Fn to talk, double-tap to lock.
        // Hold-to-talk still works exactly like the old push-to-talk mode.
        let migrateShortcut = !UserDefaults.standard.bool(forKey: "didAdoptFnHoldShortcut")
        if migrateShortcut {
            loaded.shortcutMode = .smart
            loaded.triggerKey = .fn
            loaded.shortcuts = .defaults
            UserDefaults.standard.set(true, forKey: "didAdoptFnHoldShortcut")
        }
        // 0.12: move older settings to the accurate Whisper model and seed the vocabulary list once.
        let migrated = SettingsMigration.apply(to: &loaded, seedTerms: Self.seedVocabulary, seedProfile: Self.defaultSeedProfile(for: loaded.localeIdentifier))
        settings = loaded
        historyStore = HistoryStore(fileURL: appSupportURL.appendingPathComponent("history.json"), limit: loaded.historyLimit)
        if migrateShortcut || migrated { saveSettings() }
        refreshKeys()
        refreshPermissions()
        Task { await applyHistoryLimit() }
    }

    // MARK: Settings

    func saveSettings() {
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(settings)
            try data.write(to: settingsURL, options: .atomic)
            onSettingsChanged?()
        } catch {
            stateText = "Could not save settings: \(error.localizedDescription)"
        }
    }

    var microphoneStatusTitle: String {
        microphoneStatus.title { $0.formatted(date: .omitted, time: .shortened) }
    }

    // MARK: Permissions

    func refreshPermissions() {
        let mic = SystemPermission.microphoneGranted
        let speech = SystemPermission.speechGranted
        let ax = SystemPermission.accessibilityTrusted
        let input = SystemPermission.inputMonitoringGranted
        if mic != microphoneGranted { microphoneGranted = mic }
        if speech != speechGranted { speechGranted = speech }
        if ax != accessibilityTrusted { accessibilityTrusted = ax }
        if input != inputMonitoringGranted { inputMonitoringGranted = input }
        if ax, permissionWarning != nil { permissionWarning = nil }
        let devices = AudioInputInfo.inputDevices()
        if devices != inputDevices { inputDevices = devices }
        let device = AudioInputInfo.selected(uid: settings.inputDeviceUID)
        if device?.name != inputDeviceName { inputDeviceName = device?.name }
        if (device?.bluetooth ?? false) != inputIsBluetooth { inputIsBluetooth = device?.bluetooth ?? false }
        if (device?.slowToStart ?? false) != inputIsSlowToStart { inputIsSlowToStart = device?.slowToStart ?? false }
        if (device?.continuity ?? false) != inputIsContinuity { inputIsContinuity = device?.continuity ?? false }
        let missing = PhonePresence.usbPhoneAttached() && !devices.contains(where: \.continuity)
        if missing != phoneAttachedWithoutMic { phoneAttachedWithoutMic = missing }
    }

    // MARK: Providers & keys

    func refreshKeys() {
        storedKeys = Set(AIProvider.allCases.filter { KeychainStore.hasKey(for: $0) })
    }

    func hasKey(_ provider: AIProvider) -> Bool { storedKeys.contains(provider) }

    /// The provider actually used: the chosen cloud provider if its key is stored, otherwise Apple on-device.
    var effectiveProvider: AIProvider {
        settings.provider != .appleOnDevice && hasKey(settings.provider) ? settings.provider : .appleOnDevice
    }

    var engineSummary: String {
        let provider = effectiveProvider
        switch provider {
        case .appleOnDevice:
            if settings.provider != .appleOnDevice {
                return "Apple on-device speech + local cleanup (add a \(ProviderCatalog.displayName(for: settings.provider)) key in AI to enable cloud)"
            }
            return "Apple on-device speech + local cleanup"
        default:
            let cleanup = settings.cleanupLevel == .none ? "no cleanup" : "\(settings.cleanupModel(for: provider)) cleanup (\(settings.cleanupLevel.rawValue))"
            return "\(ProviderCatalog.displayName(for: provider)) · \(settings.transcriptionModel(for: provider)) · \(cleanup)"
        }
    }

    func saveKey(_ key: String, for provider: AIProvider) {
        do {
            try KeychainStore.setAPIKey(key, for: provider)
            connectionStatus[provider] = key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Key removed" : "Key saved to Keychain"
        } catch {
            connectionStatus[provider] = "Could not save key: \(error.localizedDescription)"
        }
        refreshKeys()
    }

    func deleteKey(for provider: AIProvider) {
        try? KeychainStore.deleteAPIKey(for: provider)
        connectionStatus[provider] = "Key removed"
        refreshKeys()
    }

    func testConnection(_ provider: AIProvider) async {
        guard let base = ProviderCatalog.baseURL(for: provider) else { return }
        guard let key = KeychainStore.apiKey(for: provider) else {
            connectionStatus[provider] = "Add a key first"
            return
        }
        testingProvider = provider
        defer { testingProvider = nil }
        connectionStatus[provider] = "Testing…"
        let client = OpenAICompatibleClient(baseURL: base, apiKey: key)
        do {
            let models = try await client.listModels()
            let stt = settings.transcriptionModel(for: provider)
            let llm = settings.cleanupModel(for: provider)
            func mark(_ id: String) -> String { models.contains(id) ? "\(id) ✓" : "\(id) ✗ not listed" }
            var message = "Connected · \(mark(stt)) · \(mark(llm))"
            // Quick end-to-end check of the cleanup model.
            do {
                let reply = try await client.chat(model: llm, messages: [
                    ChatMessage(role: "system", content: "Reply with exactly: ok"),
                    ChatMessage(role: "user", content: "ping")
                ], timeout: 15)
                message += reply.lowercased().contains("ok") ? " · cleanup responds" : " · cleanup replied"
            } catch {
                message += " · cleanup error: \(error.localizedDescription)"
            }
            connectionStatus[provider] = message
        } catch {
            connectionStatus[provider] = "Failed: \(error.localizedDescription)"
        }
    }

    // MARK: History

    func appendHistory(raw: String, cleaned: String, appName: String? = nil, mode: String? = nil, engine: String? = nil) async {
        guard settings.historyLimit > 0 else { return }
        try? await historyStore.append(.init(rawText: raw, cleanedText: cleaned, appName: appName, mode: mode, engine: engine))
        await reloadHistory()
    }

    func reloadHistory() async {
        let all = await historyStore.load()
        history = Array(all.prefix(max(0, settings.historyLimit)))
    }

    /// Writes the retention limit through to the history file, so a lower limit deletes older entries on disk.
    func applyHistoryLimit() async {
        try? await historyStore.setLimit(settings.historyLimit)
        if settings.historyLimit == 0 { forgetLastTranscript() }
        await reloadHistory()
    }

    /// "Paste Last Transcript" source: in memory always, in UserDefaults only while history is kept.
    let lastTranscriptStore = LastTranscriptStore()

    func rememberLastTranscript(_ text: String) {
        lastTranscriptStore.remember(text, persist: settings.historyLimit > 0)
    }

    func forgetLastTranscript() { lastTranscriptStore.forget() }

    var pasteableLastTranscript: String? { lastTranscriptStore.value }

    func clearHistory() async {
        try? await historyStore.clear()
        history = []
        forgetLastTranscript()
    }

    /// Remembers wording fixes when the user explicitly saves a correction in History. Only the raw transcript is
    /// compared, never OpenFlow's own cleaned text, and nothing is learned automatically.
    /// Opens the dashboard directly on History with the latest dictation ready to edit and teach.
    func openFixLastDictation() {
        selectedTab = .history
        trainingEntryID = history.first?.id
        requestDashboard?()
    }

    /// Remembers wording fixes when the user explicitly saves a correction in History (works for VS Code, Warp and every app).
    /// Compares against the raw transcript so OpenFlow's own edits are never double-learned, and saves directly into
    /// Learned words as active, reviewed corrections (visible and removable in Personalize → Learned words).
    @discardableResult
    func trainCorrection(for entry: TranscriptEntry, corrected: String) async -> Int {
        let written = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty else { return 0 }
        let result = CorrectionLearner.learn(from: entry, corrected: written, into: [])
        let unique = result.learned.filter { EditDetector.isLearnable($0) }
        if !unique.isEmpty {
            var words = settings.learnedWords
            for item in unique {
                if let saved = LearnedVocabulary.recordCorrection(item, threshold: 1, into: &words) {
                    LearnedVocabulary.approve(saved.id, in: &words)
                }
            }
            settings.learnedWords = words
        }
        var items = history
        if let index = items.firstIndex(where: { $0.id == entry.id }) {
            let current = items[index]
            items[index] = TranscriptEntry(
                id: current.id, createdAt: current.createdAt, rawText: current.rawText, cleanedText: written,
                appName: current.appName, mode: current.mode, engine: current.engine
            )
            try? await historyStore.replace(with: items)
            history = items
        }
        if unique.isEmpty {
            stateText = "Saved text (no safe word replacement to learn)"
        } else {
            let summary = unique.prefix(3).map { "“\($0.spoken)” → “\($0.written)”" }.joined(separator: ", ")
            stateText = "Learned \(summary). It will auto-correct next time."
            learningNote = "Learned from History: \(summary)."
        }
        return unique.count
    }

    /// Saves user-approved corrections from Voice Setup as active, reviewed learned words.
    @discardableResult
    func saveVoiceSetupCorrections(_ corrections: [LearnedCorrection]) -> Int {
        let safe = corrections.filter { EditDetector.isLearnable($0) }
        guard !safe.isEmpty else { return 0 }
        var words = settings.learnedWords
        var savedCount = 0
        for item in safe {
            if let word = LearnedVocabulary.recordCorrection(item, threshold: 1, into: &words) {
                LearnedVocabulary.approve(word.id, in: &words)
                savedCount += 1
            }
        }
        if savedCount > 0 {
            settings.learnedWords = words
            let summary = safe.prefix(3).map { "“\($0.spoken)” → “\($0.written)”" }.joined(separator: ", ")
            learningNote = "Saved \(savedCount) correction\(savedCount == 1 ? "" : "s") from Voice setup: \(summary)."
        }
        return savedCount
    }

    func deleteHistoryEntry(_ entry: TranscriptEntry) async {
        let remaining = history.filter { $0.id != entry.id }
        try? await historyStore.replace(with: remaining)
        history = remaining
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        stateText = "Copied to clipboard"
    }

    // MARK: Learning

    /// Names and tools the first learned-word list starts with (all editable in the Learned tab).
    static let seedVocabulary = ["Keydemand", "OpenFlow", "VS Code", "Cursor", "Codex", "Muse", "Warp", "AWS", "S3", "EC2"]

    /// One-time starting profile seeded on upgrade to 0.15 (all fields are visible and editable in Personalize → Profile).
    static func defaultSeedProfile(for localeIdentifier: String) -> PersonalProfile {
        PersonalProfile(
            displayName: "Arvind",
            roleAndDomain: "Software & DevOps engineer working on Keydemand and AI tools",
            accentNote: PersonalProfile.defaultAccentNote(for: localeIdentifier),
            peopleAndProjects: ["Keydemand", "OpenFlow", "Grok Bot", "Grok Build", "Pratik", "Stephen", "Blender", "APIs", "PRs", "Dynamic Island", "Skydive", "Freefall"],
            preferredStyle: "Concise and direct; preserve technical terms and identifiers",
            keepNumbersAsDigits: true
        )
    }

    @Published var learningNote: String?
    @Published var isImprovingVocabulary = false

    /// Learns from edits the user made to inserted text. A correction needs to be seen `learnThreshold` times before it
    /// becomes an automatic replacement; until then it only helps the speech model.
    func learnCorrections(_ corrections: [LearnedCorrection]) {
        guard settings.autoLearn, !corrections.isEmpty else { return }
        var words = settings.learnedWords
        var activated = 0
        var noted = 0
        for correction in corrections {
            let before = words.first { $0.term == correction.written && $0.spoken == correction.spoken }?.status
            if let word = LearnedVocabulary.recordCorrection(correction, threshold: settings.learnThreshold, into: &words) {
                noted += 1
                if word.status == .active, before != .active { activated += 1 }
            }
        }
        guard noted > 0 else { return }
        settings.learnedWords = words
        learningNote = activated > 0
            ? "Learned \(activated) new correction\(activated == 1 ? "" : "s") from your edits."
            : "Noticed \(noted) edit\(noted == 1 ? "" : "s"); will learn it if you fix it again."
    }

    /// Adds technical terms and names that keep showing up in recent dictations.
    func runFrequencyLearning() {
        guard settings.autoLearn else { return }
        let texts = history.filter { $0.mode != "command" }.map(\.cleanedText)
        guard texts.count >= 3 else { return }
        var known = Set(settings.dictionary.flatMap { [$0.spoken.lowercased(), $0.replacement.lowercased()] })
        for word in settings.learnedWords { known.insert(word.term.lowercased()) }
        let found = FrequencyLearner.candidates(in: texts, known: known)
        guard !found.isEmpty else { return }
        var words = settings.learnedWords
        let added = LearnedVocabulary.recordFrequency(found, into: &words)
        guard !added.isEmpty else { return }
        settings.learnedWords = words
        learningNote = "Learned \(added.count) word\(added.count == 1 ? "" : "s") you use often: \(added.prefix(3).map(\.term).joined(separator: ", "))."
    }

    @discardableResult
    func addLearnedWord(_ term: String) -> Bool {
        var words = settings.learnedWords
        guard LearnedVocabulary.addManual(term, into: &words) else { return false }
        settings.learnedWords = words
        return true
    }

    func approveLearnedWord(_ id: UUID) {
        var words = settings.learnedWords
        LearnedVocabulary.approve(id, in: &words)
        settings.learnedWords = words
    }

    func removeLearnedWord(_ id: UUID) {
        var words = settings.learnedWords
        LearnedVocabulary.remove(id, from: &words)
        settings.learnedWords = words
    }

    /// User-triggered only: sends recent dictation text to the cleanup model and adds its vocabulary proposals as
    /// suggestions that stay unused until approved.
    func improveVocabularyWithAI() async {
        let provider = effectiveProvider
        guard provider != .appleOnDevice, let base = ProviderCatalog.baseURL(for: provider), let key = KeychainStore.apiKey(for: provider) else {
            learningNote = "Add a Groq or OpenAI key in the AI tab first."
            return
        }
        let texts = history.filter { $0.mode != "command" }.prefix(60).map(\.cleanedText)
        guard texts.count >= 3 else {
            learningNote = "Dictate a few times first, then try again."
            return
        }
        isImprovingVocabulary = true
        defer { isImprovingVocabulary = false }
        let sample = String(texts.joined(separator: "\n").prefix(6000))
        let known = settings.spellingTerms.prefix(150).joined(separator: ", ")
        let messages = [
            ChatMessage(role: "system", content: "You help a speech-to-text tool spell the user's own vocabulary. From the dictated transcripts, list names, product names, tools, acronyms and technical terms that a speech recognizer could easily mishear and whose correct spelling is clear from the text. Skip ordinary English words and anything already known. Reply with ONLY a JSON array of at most 25 strings, no commentary."),
            ChatMessage(role: "user", content: "Already known: \(known)\n\nTranscripts:\n\(sample)")
        ]
        do {
            let client = OpenAICompatibleClient(baseURL: base, apiKey: key)
            let reply = try await client.chat(model: settings.cleanupModel(for: provider), messages: messages, timeout: 30)
            let terms = Self.parseTermList(reply)
            var words = settings.learnedWords
            let added = LearnedVocabulary.addSuggestions(terms, into: &words)
            settings.learnedWords = words
            learningNote = added > 0 ? "AI suggested \(added) word\(added == 1 ? "" : "s"). Approve the ones you want." : "No new words suggested."
        } catch {
            learningNote = "Could not get suggestions: \(error.localizedDescription)"
        }
    }

    /// Reads a JSON array of strings out of a model reply, tolerating code fences and surrounding text.
    static func parseTermList(_ reply: String) -> [String] {
        guard let start = reply.firstIndex(of: "["), let end = reply.lastIndex(of: "]"), start < end,
              let data = String(reply[start...end]).data(using: .utf8),
              let array = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return array
    }

    // MARK: Vocabulary

    func addDictionaryEntry() {
        settings.dictionary.append(.init(spoken: "spoken form", replacement: "Written Form"))
    }

    func removeDictionaryEntries(at offsets: IndexSet) {
        settings.dictionary.remove(atOffsets: offsets)
    }

    func addSnippet() {
        settings.snippets.append(.init(trigger: "my snippet", expansion: "Expanded text"))
    }

    func removeSnippets(at offsets: IndexSet) {
        settings.snippets.remove(atOffsets: offsets)
    }

    func resetAllData() async {
        onDiscardRetry?()
        await clearHistory()
        try? FileManager.default.removeItem(at: settingsURL)
        settings = AppSettings()
        saveSettings()
    }
}
