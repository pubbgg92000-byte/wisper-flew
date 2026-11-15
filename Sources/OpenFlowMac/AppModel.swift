import AppKit
import Foundation
import SwiftUI
import OpenFlowCore

@MainActor
final class AppModel: ObservableObject {
    @Published var settings: AppSettings
    @Published var history: [TranscriptEntry] = []
    @Published var stateText = "Ready"
    @Published var isRecording = false
    @Published var permissionRevision = 0
    @Published var launchAtLoginNote: String?

    var onSettingsChanged: (() -> Void)?
    var onStartStop: (() -> Void)?
    var onCancel: (() -> Void)?

    private let settingsURL: URL
    private let historyStore: HistoryStore

    init(appSupportURL: URL) {
        settingsURL = appSupportURL.appendingPathComponent("settings.json")
        historyStore = HistoryStore(fileURL: appSupportURL.appendingPathComponent("history.json"), limit: 500)
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            settings = decoded
        } else {
            settings = AppSettings()
        }
        if !UserDefaults.standard.bool(forKey: "didAdoptSmartShortcut") {
            settings.shortcutMode = .smart
            UserDefaults.standard.set(true, forKey: "didAdoptSmartShortcut")
        }
        Task { await reloadHistory() }
    }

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

    func appendHistory(raw: String, cleaned: String) async {
        try? await historyStore.append(.init(rawText: raw, cleanedText: cleaned))
        await reloadHistory()
    }

    func reloadHistory() async {
        let all = await historyStore.load()
        history = Array(all.prefix(max(0, settings.historyLimit)))
    }

    func clearHistory() async {
        try? await historyStore.clear()
        history = []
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

    func addDictionaryEntry() {
        settings.dictionary.append(.init(spoken: "spoken form", replacement: "Written Form"))
        saveSettings()
    }

    func removeDictionaryEntries(at offsets: IndexSet) {
        settings.dictionary.remove(atOffsets: offsets)
        saveSettings()
    }

    func addSnippet() {
        settings.snippets.append(.init(trigger: "my snippet", expansion: "Expanded text"))
        saveSettings()
    }

    func removeSnippets(at offsets: IndexSet) {
        settings.snippets.remove(atOffsets: offsets)
        saveSettings()
    }

    func resetAllData() async {
        await clearHistory()
        settings = AppSettings()
        try? FileManager.default.removeItem(at: settingsURL)
        saveSettings()
    }
}

