import SwiftUI
import OpenFlowCore

struct DashboardView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""

    var body: some View {
        TabView(selection: $model.selectedTab) {
            HomeView(model: model)
                .tabItem { Label("Home", systemImage: "waveform") }
                .tag(DashboardTab.home)
            history
                .tabItem { Label("History", systemImage: "clock") }
                .tag(DashboardTab.history)
            vocabulary
                .tabItem { Label("Dictionary", systemImage: "text.book.closed") }
                .tag(DashboardTab.dictionary)
            PersonalizeView(model: model)
                .tabItem { Label("Personalize", systemImage: "person.crop.circle.badge.checkmark") }
                .tag(DashboardTab.personalize)
            AISettingsView(model: model)
                .tabItem { Label("AI", systemImage: "sparkles") }
                .tag(DashboardTab.ai)
            settings
                .tabItem { Label("Settings", systemImage: "gear") }
                .tag(DashboardTab.settings)
        }
        .frame(minWidth: 800, minHeight: 580)
        .padding(12)
    }

    private var microphoneNote: String {
        var text = "A Bluetooth headset needs 1–2 seconds to switch on its microphone, and an iPhone used as the Mac's microphone (Continuity) needs about 1 second. With this on, OpenFlow keeps such a microphone open for a while after each dictation, so the next one catches your first word the moment you press the shortcut. After the chosen idle time it is released and stays closed until you dictate again or choose Warm Up Mic in the menu bar. The first dictation after a break needs that second again: wait for the ready sound and the red dot. It also closes when the screen locks or the Mac sleeps. Wired and USB microphones start almost instantly and are never kept open. While the microphone is open, macOS shows its orange indicator and a Bluetooth headset plays at call quality. Nothing is recorded or sent until you dictate."
        if let name = model.inputDeviceName {
            let kind = model.inputIsBluetooth ? "Bluetooth" : (model.inputIsContinuity ? "iPhone/iPad" : "not Bluetooth")
            text += " Dictating with: \(name) (\(kind)\(model.inputIsSlowToStart ? ", slow to start" : ", starts quickly, so it is not kept open"))."
            if model.settings.inputDeviceUID == nil {
                text += " Automatic picks the iPhone or iPad microphone when it is connected, so a Bluetooth speaker is not used."
            }
        }
        return text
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
                    HistoryRow(
                        entry: entry,
                        autoTrain: model.trainingEntryID == entry.id,
                        onFinishAutoTrain: { if model.trainingEntryID == entry.id { model.trainingEntryID = nil } },
                        copy: { model.copy($0) },
                        delete: { Task { await model.deleteHistoryEntry(entry) } }
                    ) { corrected in
                        Task { await model.trainCorrection(for: entry, corrected: corrected) }
                    }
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
                Text("Names, jargon and spellings. A correction you train from History is added here and auto-corrects the next time those words are heard.")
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
            ShortcutSettingsSection(model: model)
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
            Section("Microphone") {
                Picker("Dictate with", selection: $model.settings.inputDeviceUID) {
                    Text("Automatic (iPhone when connected)").tag(String?.none)
                    ForEach(model.inputDevices) { device in
                        Text(device.name + (device.bluetooth ? " (Bluetooth)" : (device.continuity ? " (iPhone/iPad)" : ""))).tag(String?.some(device.uid))
                    }
                    if let uid = model.settings.inputDeviceUID, !model.inputDevices.contains(where: { $0.uid == uid }) {
                        Text("Chosen microphone (not connected, using the default)").tag(String?.some(uid))
                    }
                }
                Toggle("Keep microphone ready (Bluetooth and iPhone microphones)", isOn: $model.settings.keepMicrophoneReady)
                if model.settings.keepMicrophoneReady {
                    Picker("Close it after being idle for", selection: $model.settings.keepMicrophoneReadyMinutes) {
                        ForEach(MicrophoneKeepReady.idleMinuteOptions, id: \.self) { minutes in
                            Text(minutes == 0 ? "Never while I'm using the Mac" : (minutes == 60 ? "1 hour" : "\(minutes) minutes")).tag(minutes)
                        }
                    }
                }
                HStack {
                    Text(model.microphoneStatusTitle)
                    Spacer()
                    if model.microphoneStatus.canRelease {
                        Button("Release Mic Now") { model.onReleaseMicrophone?() }
                    } else if model.microphoneStatus.canWarmUp {
                        Button("Warm Up Mic") { model.onWarmUpMicrophone?() }
                    }
                }
                Text(microphoneNote).font(.footnote).foregroundStyle(.secondary)
            }
            Section("Privacy") {
                Text("No OpenFlow account, server or analytics. With a Groq/OpenAI key, each recording and its transcript are sent to that provider under your own account, along with a little text around the cursor if that is on in AI (never from password fields or terminals); without a key everything stays on this Mac. History is stored locally in ~/Library/Application Support/OpenFlow. Recordings are not saved, except that one recording is kept on this Mac after a failed transcription so you can retry; it is deleted after a successful retry, when you discard or cancel, or when you start a new dictation.")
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
    static func trigger(_ settings: AppSettings) -> String { settings.shortcuts.pushToTalk.displayString }

    static func commandChord(_ settings: AppSettings) -> String { settings.shortcuts.command.displayString }

    static func handsFree(_ settings: AppSettings) -> String? { settings.shortcuts.handsFree?.displayString }

    static func cancel(_ settings: AppSettings) -> String { settings.shortcuts.cancel.displayString }

    static func behaviorExplanation(_ settings: AppSettings) -> String {
        let key = trigger(settings)
        let cancel = cancel(settings)
        switch settings.shortcutMode {
        case .smart: return "Hold \(key) while you speak and let go to insert. Double-tap \(key) to keep listening hands-free, then press \(key) once more to finish. \(cancel) cancels."
        case .toggle: return "Press \(key) once to start and once more to insert. \(cancel) cancels."
        case .pushToTalk: return "Hold \(key) while you speak; letting go always inserts. \(cancel) cancels."
        }
    }
}

private struct HistoryRow: View {
    let entry: TranscriptEntry
    let autoTrain: Bool
    let onFinishAutoTrain: () -> Void
    let copy: (String) -> Void
    let delete: () -> Void
    let train: (String) -> Void
    @State private var showRaw = false
    @State private var training = false
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.cleanedText).textSelection(.enabled)
            if showRaw {
                Text("Raw: \(entry.rawText)")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if training {
                TextField("Correct wording", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Save & Learn") {
                        train(draft)
                        training = false
                        onFinishAutoTrain()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel") {
                        training = false
                        onFinishAutoTrain()
                    }
                }
            }
            HStack(spacing: 10) {
                Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                if let app = entry.appName { Text("· \(app)") }
                if entry.mode == "command" { Text("· command") }
                if let engine = entry.engine { Text("· \(engine)").lineLimit(1) }
                Spacer()
                Button("Train") {
                    draft = entry.cleanedText
                    training = true
                }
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
        .onAppear {
            if autoTrain && !training {
                draft = entry.cleanedText
                training = true
            }
        }
        .onChange(of: autoTrain) { _, shouldOpen in
            if shouldOpen && !training {
                draft = entry.cleanedText
                training = true
            }
        }
    }
}
