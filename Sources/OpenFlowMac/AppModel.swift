import AppKit
import Foundation
import SwiftUI
import OpenFlowCore

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
            if settings.historyLimit != oldValue.historyLimit { Task { await applyHistoryLimit() } }
        }
    }
    @Published var history: [TranscriptEntry] = []
    @Published var stateText = "Ready"
    /// The one dictation phase. Home, the menu bar and the overlay all read this value.
    @Published var phase: DictationPhase = .idle
    var isRecording: Bool { phase.isListening }
    /// The recording kept after a failed transcription, if any. Only its description is published.
    @Published private(set) var failedAudio: FailedAudioInfo? {
        didSet { if failedAudio != oldValue { onFailedAudioChanged?() } }
    }
    @Published var permissionRevision = 0
    @Published var launchAtLoginNote: String?
    @Published var permissionWarning: String?

    // Live permission state (refreshed on a timer).
    @Published private(set) var microphoneGranted = false
    @Published private(set) var speechGranted = false
    @Published private(set) var accessibilityTrusted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published var shortcutListenerActive = false

    // API keys: only presence is published; the key itself stays in the Keychain.
    @Published private(set) var storedKeys: Set<AIProvider> = []
    @Published var connectionStatus: [AIProvider: String] = [:]
    @Published var testingProvider: AIProvider?

    var onSettingsChanged: (() -> Void)?
    var onStartStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onRetryFailedAudio: (() -> Void)?
    var onDiscardFailedAudio: (() -> Void)?
    var onFailedAudioChanged: (() -> Void)?
    var requestDashboard: (() -> Void)?
    /// Called when a Settings shortcut recorder starts/stops capturing, so global shortcuts pause.
    var onShortcutRecording: ((Bool) -> Void)?

    static let lastTranscriptKey = "lastTranscript"
    /// The most recent result, for "Paste Last Transcript". Written to UserDefaults only while history is kept.
    private(set) var lastTranscript: String?

    private let settingsURL: URL
    private let historyStore: HistoryStore
    private let failedAudioStore: FailedAudioStore

    init(appSupportURL: URL) {
        settingsURL = appSupportURL.appendingPathComponent("settings.json")
        failedAudioStore = FailedAudioStore(directory: appSupportURL.appendingPathComponent("FailedAudio", isDirectory: true))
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
        // The file store keeps exactly as many entries as the setting says, not a larger hidden backlog.
        historyStore = HistoryStore(fileURL: appSupportURL.appendingPathComponent("history.json"), limit: loaded.historyLimit)
        settings = loaded
        failedAudio = failedAudioStore.pending()
        if loaded.historyLimit > 0 {
            lastTranscript = UserDefaults.standard.string(forKey: Self.lastTranscriptKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.lastTranscriptKey)
        }
        if migrateShortcut { saveSettings() }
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

    /// Makes the file on disk follow the "Keep N transcripts" setting.
    private func applyHistoryLimit() async {
        try? await historyStore.setLimit(settings.historyLimit)
        if settings.historyLimit <= 0 { UserDefaults.standard.removeObject(forKey: Self.lastTranscriptKey) }
        await reloadHistory()
    }

    func clearHistory() async {
        try? await historyStore.clear()
        history = []
        forgetLastTranscript()
    }

    func rememberLastTranscript(_ text: String) {
        lastTranscript = text
        if settings.historyLimit > 0 {
            UserDefaults.standard.set(text, forKey: Self.lastTranscriptKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.lastTranscriptKey)
        }
    }

    func forgetLastTranscript() {
        lastTranscript = nil
        UserDefaults.standard.removeObject(forKey: Self.lastTranscriptKey)
    }

    // MARK: Failed audio

    /// Keeps the recording of a failed transcription so it can be retried. Replaces any older one.
    @discardableResult
    func keepFailedAudio(wav: Data, info: FailedAudioInfo) -> Bool {
        do {
            try failedAudioStore.save(wav: wav, info: info)
            failedAudio = info
            return true
        } catch {
            failedAudio = failedAudioStore.pending()
            return false
        }
    }

    func loadFailedAudio() -> (wav: Data, info: FailedAudioInfo)? {
        guard let info = failedAudioStore.pending(), let wav = failedAudioStore.loadAudio() else {
            discardFailedAudio()
            return nil
        }
        return (wav, info)
    }

    func discardFailedAudio() {
        failedAudioStore.clear()
        failedAudio = nil
    }

    /// Remembers wording fixes from an explicit History correction and applies them on later dictations.
    /// Nothing is learned automatically, and rows are keyed only by what the raw transcript contained.
    @discardableResult
    func trainCorrection(for entry: TranscriptEntry, corrected: String) async -> Int {
        let written = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty else { return 0 }
        let unique = CorrectionLearner.explicitCorrections(raw: entry.rawText, cleaned: entry.cleanedText, corrected: written)
        if !unique.isEmpty {
            settings.dictionary = CorrectionLearner.merge(unique, into: settings.dictionary)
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
        stateText = unique.isEmpty ? "No wording change to learn" : "Learned \(unique.count) correction\(unique.count == 1 ? "" : "s"). They will auto-correct next time."
        return unique.count
    }

    func deleteHistoryEntry(_ entry: TranscriptEntry) async {
        let remaining = history.filter { $0.id != entry.id }
        try? await historyStore.replace(with: remaining)
        history = remaining
        if entry.cleanedText == lastTranscript { forgetLastTranscript() }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        stateText = "Copied to clipboard"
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
        await clearHistory()
        onDiscardFailedAudio?()
        discardFailedAudio()
        try? FileManager.default.removeItem(at: settingsURL)
        settings = AppSettings()
        saveSettings()
    }
}

/// How a dictation phase looks. Shared by Home and the menu bar so they always match.
extension DictationPhase {
    var menuBarSymbol: String {
        switch self {
        case .idle: "waveform"
        case .listening: "waveform.circle.fill"
        case .transcribing, .refining, .inserting: "ellipsis.circle"
        }
    }

    var homeSymbol: String {
        switch self {
        case .idle: "waveform.circle"
        case .listening: "waveform.circle.fill"
        case .transcribing, .refining, .inserting: "ellipsis.circle"
        }
    }

    var headline: String { self == .idle ? "OpenFlow is ready" : "\(title)…" }
}
