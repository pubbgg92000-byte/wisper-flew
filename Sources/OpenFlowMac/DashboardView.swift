import SwiftUI
import OpenFlowCore

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""

    var body: some View {
        TabView {
            HomeView(model: model)
                .tabItem { Label("Home", systemImage: "waveform") }
            history
                .tabItem { Label("History", systemImage: "clock") }
            vocabulary
                .tabItem { Label("Dictionary", systemImage: "text.book.closed") }
            AISettingsView(model: model)
                .tabItem { Label("AI", systemImage: "sparkles") }
            settings
                .tabItem { Label("Settings", systemImage: "gear") }
        }
        .frame(minWidth: 800, minHeight: 580)
        .padding(12)
    }

    // MARK: History

    private var history: some View {
        VStack {
            HStack {
                TextField("Search transcripts", text: $search)
                    .textFieldStyle(.roundedBorder)
                Button("Clear All", role: .destructive) { Task { await model.clearHistory() } }
            }
            List {
                ForEach(filteredHistory) { entry in
                    HistoryRow(entry: entry, copy: { model.copy($0) }, delete: { Task { await model.deleteHistoryEntry(entry) } })
                }
            }
            .overlay {
                if filteredHistory.isEmpty { ContentUnavailableView("No transcripts", systemImage: "waveform.slash") }
            }
        }
        .padding()
    }

    private var filteredHistory: [TranscriptEntry] {
        search.isEmpty ? model.history : model.history.filter {
            $0.cleanedText.localizedCaseInsensitiveContains(search) || $0.rawText.localizedCaseInsensitiveContains(search)
        }
    }

    // MARK: Dictionary & snippets

    private var vocabulary: some View {
        HSplitView {
            VStack(alignment: .leading) {
                HStack { Text("Dictionary").font(.title2.bold()); Spacer(); Button("Add") { model.addDictionaryEntry() } }
                Text("Names, jargon and spellings. Sent to the speech model as a vocabulary hint and to the cleanup model as preferred spellings; the spoken form is replaced locally too.")
                    .font(.caption).foregroundStyle(.secondary)
                List {
                    ForEach($model.settings.dictionary) { $entry in
                        HStack {
                            Toggle("", isOn: $entry.isEnabled).labelsHidden()
                            TextField("Heard as", text: $entry.spoken)
                            Image(systemName: "arrow.right")
                            TextField("Write as", text: $entry.replacement)
                        }
                    }
                    .onDelete(perform: model.removeDictionaryEntries)
                }
            }
            VStack(alignment: .leading) {
                HStack { Text("Snippets").font(.title2.bold()); Spacer(); Button("Add") { model.addSnippet() } }
                Text("Say the trigger phrase and the full text is inserted exactly as written.")
                    .font(.caption).foregroundStyle(.secondary)
                List {
                    ForEach($model.settings.snippets) { $snippet in
                        VStack(alignment: .leading) {
                            HStack {
                                Toggle("", isOn: $snippet.isEnabled).labelsHidden()
                                TextField("Spoken trigger", text: $snippet.trigger)
                            }
                            TextEditor(text: $snippet.expansion).frame(minHeight: 55)
                        }
                    }
                    .onDelete(perform: model.removeSnippets)
                }
            }
        }
        .padding()
    }

    // MARK: Settings

    private var settings: some View {
        Form {
            Section("Shortcut") {
                Picker("Dictation key", selection: $model.settings.triggerKey) {
                    Text("Fn / Globe 🌐").tag(TriggerKey.fn)
                    Text("Right Option ⌥").tag(TriggerKey.rightOption)
                    Text("Right Command ⌘").tag(TriggerKey.rightCommand)
                    Text("Custom shortcut…").tag(TriggerKey.customShortcut)
                }
                if model.settings.triggerKey == .customShortcut {
                    Picker("Modifiers", selection: $model.settings.shortcutModifiers) {
                        Text("Control + Option").tag(ShortcutModifiers.controlOption)
                        Text("Command + Option").tag(ShortcutModifiers.commandOption)
                        Text("Command + Shift").tag(ShortcutModifiers.commandShift)
                        Text("Control + Shift").tag(ShortcutModifiers.controlShift)
                        Text("Option + Shift").tag(ShortcutModifiers.optionShift)
                    }
                    Picker("Key", selection: $model.settings.shortcutKeyCode) {
                        Text("None — just the modifiers").tag(AppSettings.modifiersOnlyKeyCode)
                        Text("Space").tag(UInt16(49))
                        Text("D").tag(UInt16(2))
                        Text("R").tag(UInt16(15))
                        Text("F").tag(UInt16(3))
                        Text("Return").tag(UInt16(36))
                    }
                }
                if model.settings.triggerKey == .fn {
                    Text("Tip: in System Settings → Keyboard, set “Press 🌐 key to” → “Do Nothing” so macOS doesn’t also open emoji or its own dictation.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Picker("Behavior", selection: $model.settings.shortcutMode) {
                    Text("Hold to talk · double-tap for hands-free (recommended)").tag(ShortcutMode.smart)
                    Text("Press to start · press again to stop").tag(ShortcutMode.toggle)
                    Text("Hold to talk only").tag(ShortcutMode.pushToTalk)
                }
                Text(ShortcutText.behaviorExplanation(model.settings))
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Command mode (\(ShortcutText.commandChord(model.settings)) edits selected text)", isOn: $model.settings.commandModeEnabled)
            }
            Section("Dictation") {
                Picker("Language", selection: $model.settings.localeIdentifier) {
                    Text("Auto-detect (cloud only)").tag(AppSettings.autoLanguage)
                    ForEach(Self.commonLocales, id: \.identifier) { locale in
                        Text(locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier).tag(locale.identifier)
                    }
                    if !Self.commonLocales.map(\.identifier).contains(model.settings.localeIdentifier), model.settings.localeIdentifier != AppSettings.autoLanguage {
                        Text(model.settings.localeIdentifier).tag(model.settings.localeIdentifier)
                    }
                }
                Toggle("Paste automatically", isOn: $model.settings.automaticPaste)
                Toggle("Restore my clipboard after pasting", isOn: $model.settings.restoreClipboard)
                    .disabled(!model.settings.automaticPaste)
                Toggle("Play start and finish sounds", isOn: $model.settings.soundEnabled)
                Toggle("Open when you log in", isOn: $model.settings.launchAtLogin)
                if let note = model.launchAtLoginNote {
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                    Button("Open Login Items Settings") { LoginItem.openSettings() }
                }
                Stepper("Keep \(model.settings.historyLimit) transcripts", value: $model.settings.historyLimit, in: 0...500, step: 25)
            }
            Section("Privacy") {
                Text("No OpenFlow account, server or analytics. With a Groq/OpenAI key, each recording and its transcript are sent to that provider under your own account; without a key everything stays on this Mac. History is stored locally in ~/Library/Application Support/OpenFlow.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reset All OpenFlow Data", role: .destructive) { Task { await model.resetAllData() } }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    static let commonLocales = ["en-US", "en-GB", "en-IN", "hi-IN", "te-IN", "ta-IN", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR", "ja-JP", "ko-KR", "zh-CN"].map(Locale.init(identifier:))
}

enum ShortcutText {
    static let keyNames: [UInt16: String] = [49: "Space", 2: "D", 15: "R", 3: "F", 9: "V", 8: "C", 36: "Return"]
    static let modifierNames: [ShortcutModifiers: String] = [.commandOption: "⌘⌥", .controlOption: "⌃⌥", .commandShift: "⌘⇧", .controlShift: "⌃⇧", .optionShift: "⌥⇧"]

    static func trigger(_ settings: AppSettings) -> String {
        switch settings.triggerKey {
        case .fn: return "Fn"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .customShortcut:
            let modifiers = modifierNames[settings.shortcutModifiers] ?? "⌃⌥"
            return settings.shortcutKeyCode == AppSettings.modifiersOnlyKeyCode ? modifiers : "\(modifiers) \(keyNames[settings.shortcutKeyCode] ?? "Key")"
        }
    }

    static func commandChord(_ settings: AppSettings) -> String {
        let extra = CommandModifier.extra(for: settings.triggerKey, chord: settings.shortcutModifiers)
        return "\(trigger(settings)) + \(CommandModifier.name(extra))"
    }

    static func behaviorExplanation(_ settings: AppSettings) -> String {
        let key = trigger(settings)
        switch settings.shortcutMode {
        case .smart: return "Hold \(key) while you speak and let go to insert. Double-tap \(key) to keep listening hands-free, then press \(key) once more to finish. Esc cancels."
        case .toggle: return "Press \(key) once to start and once more to insert. Esc cancels."
        case .pushToTalk: return "Hold \(key) while you speak; letting go always inserts. Esc cancels."
        }
    }
}

private struct HistoryRow: View {
    let entry: TranscriptEntry
    let copy: (String) -> Void
    let delete: () -> Void
    @State private var showRaw = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.cleanedText).textSelection(.enabled)
            if showRaw {
                Text("Raw: \(entry.rawText)")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                if let app = entry.appName { Text("· \(app)") }
                if entry.mode == "command" { Text("· command") }
                if let engine = entry.engine { Text("· \(engine)").lineLimit(1) }
                Spacer()
                if entry.rawText != entry.cleanedText {
                    Button(showRaw ? "Hide raw" : "Show raw") { showRaw.toggle() }
                    Button("Copy raw") { copy(entry.rawText) }
                }
                Button("Copy") { copy(entry.cleanedText) }
                Button("Delete", role: .destructive, action: delete)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
    }
}
