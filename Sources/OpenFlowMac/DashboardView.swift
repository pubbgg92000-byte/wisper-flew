import SwiftUI
import Speech
import AVFoundation
import ApplicationServices
import OpenFlowCore

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""

    var body: some View {
        TabView {
            home
                .tabItem { Label("Home", systemImage: "waveform") }
            history
                .tabItem { Label("History", systemImage: "clock") }
            vocabulary
                .tabItem { Label("Vocabulary", systemImage: "text.book.closed") }
            settings
                .tabItem { Label("Settings", systemImage: "gear") }
        }
        .frame(minWidth: 760, minHeight: 520)
        .padding(12)
    }

    private var home: some View {
        VStack(spacing: 22) {
            Image(systemName: model.isRecording ? "waveform.circle.fill" : "waveform.circle")
                .font(.system(size: 72))
                .foregroundStyle(model.isRecording ? Color.red : Color.accentColor)
                .accessibilityLabel(model.isRecording ? "Recording" : "Ready")
            Text(model.isRecording ? "Listening…" : "OpenFlow is ready")
                .font(.largeTitle.bold())
            Text(model.stateText).foregroundStyle(.secondary)
            Button(model.isRecording ? "Stop Dictation" : "Start Dictation") {
                model.onStartStop?()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text(shortcutDescription)
                .font(.headline)
            permissionCards
            Spacer()
            Text("Audio and transcripts stay on this Mac. No account, analytics, or OpenFlow server.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24)
    }

    private var permissionCards: some View {
        HStack(spacing: 12) {
            PermissionCard(title: "Microphone", status: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? .granted : .missing) {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    Task { @MainActor in model.permissionRevision += 1 }
                }
            }
            PermissionCard(title: "Speech", status: SFSpeechRecognizer.authorizationStatus() == .authorized ? .granted : .missing) {
                SFSpeechRecognizer.requestAuthorization { _ in
                    Task { @MainActor in model.permissionRevision += 1 }
                }
            }
            PermissionCard(title: "Text Insertion", status: SystemPermission.canInsertText ? .granted : (SystemPermission.isManagedBySystemSettings ? .systemManaged : .missing)) {
                SystemPermission.requestTextInsertionAccess()
                model.permissionRevision += 1
            }
        }
        .id(model.permissionRevision)
    }

    private var history: some View {
        VStack {
            HStack {
                TextField("Search transcripts", text: $search)
                    .textFieldStyle(.roundedBorder)
                Button("Clear All", role: .destructive) { Task { await model.clearHistory() } }
            }
            List {
                ForEach(filteredHistory) { entry in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(entry.cleanedText).textSelection(.enabled)
                        HStack {
                            Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Copy") { model.copy(entry.cleanedText) }
                            Button("Delete", role: .destructive) { Task { await model.deleteHistoryEntry(entry) } }
                        }
                    }
                    .padding(.vertical, 5)
                }
            }
            .overlay {
                if filteredHistory.isEmpty { ContentUnavailableView("No transcripts", systemImage: "waveform.slash") }
            }
        }
        .padding()
    }

    private var vocabulary: some View {
        HSplitView {
            VStack(alignment: .leading) {
                HStack { Text("Dictionary").font(.title2.bold()); Spacer(); Button("Add") { model.addDictionaryEntry() } }
                List {
                    ForEach($model.settings.dictionary) { $entry in
                        HStack {
                            Toggle("", isOn: $entry.isEnabled).labelsHidden()
                            TextField("Spoken", text: $entry.spoken)
                            Image(systemName: "arrow.right")
                            TextField("Written", text: $entry.replacement)
                        }
                        .onChange(of: entry) { model.saveSettings() }
                    }
                    .onDelete(perform: model.removeDictionaryEntries)
                }
            }
            VStack(alignment: .leading) {
                HStack { Text("Snippets").font(.title2.bold()); Spacer(); Button("Add") { model.addSnippet() } }
                List {
                    ForEach($model.settings.snippets) { $snippet in
                        VStack(alignment: .leading) {
                            HStack {
                                Toggle("", isOn: $snippet.isEnabled).labelsHidden()
                                TextField("Spoken trigger", text: $snippet.trigger)
                            }
                            TextEditor(text: $snippet.expansion).frame(minHeight: 55)
                        }
                        .onChange(of: snippet) { model.saveSettings() }
                    }
                    .onDelete(perform: model.removeSnippets)
                }
            }
        }
        .padding()
    }

    private var settings: some View {
        Form {
            Section("Dictation") {
                Picker("Mode", selection: $model.settings.shortcutMode) {
                    Text("Smart: hold or double-tap").tag(ShortcutMode.smart)
                    Text("Toggle").tag(ShortcutMode.toggle)
                    Text("Push to talk").tag(ShortcutMode.pushToTalk)
                }
                Picker("Shortcut modifiers", selection: $model.settings.shortcutModifiers) {
                    Text("Command + Option").tag(ShortcutModifiers.commandOption)
                    Text("Control + Option").tag(ShortcutModifiers.controlOption)
                    Text("Command + Shift").tag(ShortcutModifiers.commandShift)
                    Text("Control + Shift").tag(ShortcutModifiers.controlShift)
                    Text("Option + Shift").tag(ShortcutModifiers.optionShift)
                }
                Picker("Shortcut key", selection: $model.settings.shortcutKeyCode) {
                    Text("None — hold the modifiers").tag(AppSettings.modifiersOnlyKeyCode)
                    Text("Space").tag(UInt16(49))
                    Text("D").tag(UInt16(2))
                    Text("R").tag(UInt16(15))
                    Text("F").tag(UInt16(3))
                    Text("V").tag(UInt16(9))
                    Text("C").tag(UInt16(8))
                    Text("Return").tag(UInt16(36))
                }
                Picker("Language", selection: $model.settings.localeIdentifier) {
                    ForEach(Self.commonLocales, id: \.identifier) { locale in
                        Text(locale.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                            .tag(locale.identifier)
                    }
                }
                Toggle("Clean up speech", isOn: $model.settings.cleanupEnabled)
                Toggle("Paste automatically", isOn: $model.settings.automaticPaste)
                Toggle("Play start and finish sounds", isOn: $model.settings.soundEnabled)
                Toggle("Open when you log in", isOn: $model.settings.launchAtLogin)
                if let note = model.launchAtLoginNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Open Login Items Settings") { LoginItem.openSettings() }
                }
                Stepper("Keep \(model.settings.historyLimit) transcripts", value: $model.settings.historyLimit, in: 0...500, step: 25)
            }
            Section("Privacy") {
                Text("OpenFlow does not include telemetry or a cloud account. Apple Speech is required to use on-device recognition; unsupported locales are rejected instead of uploaded.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reset All OpenFlow Data", role: .destructive) { Task { await model.resetAllData() } }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.settings.localeIdentifier) { model.saveSettings() }
        .onChange(of: model.settings.shortcutMode) { model.saveSettings() }
        .onChange(of: model.settings.shortcutKeyCode) { model.saveSettings() }
        .onChange(of: model.settings.shortcutModifiers) { model.saveSettings() }
        .onChange(of: model.settings.cleanupEnabled) { model.saveSettings() }
        .onChange(of: model.settings.automaticPaste) { model.saveSettings() }
        .onChange(of: model.settings.soundEnabled) { model.saveSettings() }
        .onChange(of: model.settings.launchAtLogin) { model.saveSettings() }
        .onChange(of: model.settings.historyLimit) { model.saveSettings(); Task { await model.reloadHistory() } }
        .padding()
    }

    private var filteredHistory: [TranscriptEntry] {
        search.isEmpty ? model.history : model.history.filter { $0.cleanedText.localizedCaseInsensitiveContains(search) }
    }

    private var shortcutDescription: String {
        let modifiers = Self.modifierNames[model.settings.shortcutModifiers] ?? "Control + Option"
        let combo = model.settings.shortcutKeyCode == AppSettings.modifiersOnlyKeyCode
            ? modifiers
            : "\(modifiers) + \(Self.keyNames[model.settings.shortcutKeyCode] ?? "Key")"
        switch model.settings.shortcutMode {
        case .smart: return "Hold \(combo) to talk · double-tap for continuous"
        case .toggle: return "Press \(combo) to start or stop"
        case .pushToTalk: return "Hold \(combo) while speaking"
        }
    }

    static let keyNames: [UInt16: String] = [49: "Space", 2: "D", 15: "R", 3: "F", 9: "V", 8: "C", 36: "Return"]
    static let modifierNames: [ShortcutModifiers: String] = [.commandOption: "Command + Option", .controlOption: "Control + Option", .commandShift: "Command + Shift", .controlShift: "Control + Shift", .optionShift: "Option + Shift"]

    static let commonLocales = ["en-US", "en-GB", "en-IN", "hi-IN", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR", "ja-JP", "ko-KR", "zh-CN"].map(Locale.init(identifier:))
}

private enum PermissionDisplayStatus { case granted, missing, systemManaged }

private struct PermissionCard: View {
    let title: String
    let status: PermissionDisplayStatus
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: status == .missing ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(status == .missing ? .orange : .green)
            Text(title).font(.headline)
            Button(buttonTitle, action: action).disabled(status == .granted)
        }
        .frame(maxWidth: .infinity).padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var buttonTitle: String {
        switch status { case .granted: "Granted"; case .missing: "Enable"; case .systemManaged: "Open Settings" }
    }
}

