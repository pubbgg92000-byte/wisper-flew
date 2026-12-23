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
            if settings.historyLimit != oldValue.historyLimit {
                let newLimit = settings.historyLimit
                Task {
                    try? await historyStore.setLimit(newLimit)
                    await reloadHistory()
                }
            }
        }
    }
    @Published var history: [TranscriptEntry] = []
    @Published var phase: DictationPhase = .idle
    @Published var stateText = "Ready"
    @Published private(set) var hasFailedAudio = false
    @Published var permissionRevision = 0
    @Published var launchAtLoginNote: String?
    @Published var permissionWarning: String?

    var isRecording: Bool { phase.isListening }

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
    var requestDashboard: (() -> Void)?
    /// Called when a Settings shortcut recorder starts/stops capturing, so global shortcuts pause.
    var onShortcutRecording: ((Bool) -> Void)?

    private let settingsURL: URL
    private let historyStore: HistoryStore
    let failedAudioStore: FailedAudioStore

    init(appSupportURL: URL) {
        settingsURL = appSupportURL.appendingPathComponent("settings.json")
        failedAudioStore = FailedAudioStore(appSupportURL: appSupportURL)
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
        let migrateShortcut = !UserDefaults.standard.bool(forKey: "didAdoptFnHoldShortcut")
        if migrateShortcut {
            loaded.shortcutMode = .smart
            loaded.triggerKey = .fn
            loaded.shortcuts = .defaults
            UserDefaults.standard.set(true, forKey: "didAdoptFnHoldShortcut")
        }
        historyStore = HistoryStore(
            fileURL: appSupportURL.appendingPathComponent("history.json"),
            limit: loaded.historyLimit
        )
        settings = loaded
        hasFailedAudio = failedAudioStore.hasAudio
        if migrateShortcut { saveSettings() }
        refreshKeys()
        refreshPermissions()
        let initialLimit = loaded.historyLimit
        Task {
            try? await historyStore.setLimit(initialLimit)
            await reloadHistory()
        }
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

    // MARK: Recoverable failed audio

    @discardableResult
    func saveFailedAudio(_ wav: Data) -> Bool {
        let ok = failedAudioStore.save(wav: wav)
        hasFailedAudio = failedAudioStore.hasAudio
        return ok
    }

    func loadFailedAudio() -> Data? {
        failedAudioStore.load()
    }

    func clearFailedAudio() {
        failedAudioStore.clear()
        if hasFailedAudio { hasFailedAudio = false }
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

    func clearHistory() async {
        try? await historyStore.clear()
        UserDefaults.standard.removeObject(forKey: HistoryStore.lastTranscriptKey)
        history = []
    }

    /// Learns dictionary entries ONLY from an explicit History save and ONLY from `entry.rawText`.
    @discardableResult
    func trainCorrection(for entry: TranscriptEntry, corrected: String) async -> Int {
        guard let outcome = CorrectionLearner.train(entry: entry, corrected: corrected, into: settings.dictionary) else {
            return 0
        }
        if !outcome.learned.isEmpty {
            settings.dictionary = outcome.dictionary
        }
        var items = history
        if let index = items.firstIndex(where: { $0.id == entry.id }) {
            items[index] = outcome.updatedEntry
            try? await historyStore.replace(with: items)
            history = items
        }
        let count = outcome.learned.count
        stateText = count == 0
            ? "Saved transcript edit (no raw wording change to learn)"
            : "Learned \(count) correction\(count == 1 ? "" : "s") from raw speech."
        return count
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
        clearFailedAudio()
        try? FileManager.default.removeItem(at: settingsURL)
        settings = AppSettings()
        saveSettings()
    }
}
