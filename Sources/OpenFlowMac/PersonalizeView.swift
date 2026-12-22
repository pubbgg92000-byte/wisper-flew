import SwiftUI
import OpenFlowCore

/// Personalization hub: speaker profile, learned words, and optional Voice setup.
struct PersonalizeView: View {
    enum SectionTab: String, CaseIterable {
        case profile = "Profile"
        case learned = "Learned words"
        case voiceSetup = "Voice setup"
    }

    @ObservedObject var model: AppModel
    @State private var section: SectionTab = .profile

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $section) {
                ForEach(SectionTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal)
            .padding(.top, 8)

            switch section {
            case .profile:
                PersonalProfileView(model: model)
            case .learned:
                LearnedWordsView(model: model)
            case .voiceSetup:
                VoiceSetupView(model: model)
            }
        }
    }
}

// MARK: - Profile

private struct PersonalProfileView: View {
    @ObservedObject var model: AppModel
    @State private var newTerm = ""

    var body: some View {
        Form {
            Section("About you") {
                TextField("Your name", text: $model.settings.profile.displayName)
                TextField("Work & topics", text: $model.settings.profile.roleAndDomain, prompt: Text("e.g. Software & DevOps engineer working on Keydemand"))
                TextField("Accent / English variety", text: $model.settings.profile.accentNote, prompt: Text("e.g. Indian English (en_IN)"))
                Text("OpenFlow sends your language (\(model.settings.localeIdentifier)) to the speech model and uses this profile in your transcription vocabulary hint and AI cleanup prompt.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Writing style") {
                TextField("Preferred style", text: $model.settings.profile.preferredStyle, prompt: Text("e.g. Concise and direct; keep technical terms"), axis: .vertical)
                    .lineLimit(2...4)
                Toggle("Keep numbers as digits (e.g. 3, 207, 4.5)", isOn: $model.settings.profile.keepNumbersAsDigits)
            }

            Section("Names, projects & product terms") {
                HStack {
                    TextField("Add a person, project, or product name", text: $newTerm)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addTerm)
                    Button("Add", action: addTerm)
                        .disabled(newTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if model.settings.profile.peopleAndProjects.isEmpty {
                    Text("No names or projects added yet.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(model.settings.profile.peopleAndProjects, id: \.self) { term in
                        HStack {
                            Text(term)
                            Spacer()
                            Button("Remove", role: .destructive) { removeTerm(term) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }
            }

            Section("Privacy") {
                Text("Stored locally on this Mac in ~/Library/Application Support/OpenFlow/settings.json. Only the prompt fields above are sent with your dictation requests to your configured cloud provider (\(ProviderCatalog.displayName(for: model.effectiveProvider))).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func addTerm() {
        let trimmed = newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60, !trimmed.contains("\n") else { return }
        if !model.settings.profile.peopleAndProjects.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            model.settings.profile.peopleAndProjects.append(trimmed)
        }
        newTerm = ""
    }

    private func removeTerm(_ term: String) {
        model.settings.profile.peopleAndProjects.removeAll { $0 == term }
    }
}

// MARK: - Voice Setup

private struct VoiceSetupView: View {
    @ObservedObject var model: AppModel
    @State private var sentences: [VoiceSetupSentence] = []
    @State private var activeID: UUID?
    @State private var transcribingID: UUID?
    @State private var level: Float = 0
    @State private var heardByID: [UUID: String] = [:]
    @State private var proposalsByID: [UUID: [LearnedCorrection]] = [:]
    @State private var selectedKeys: Set<String> = []
    @State private var statusMessage: String?

    private var allProposals: [LearnedCorrection] {
        var seen = Set<String>()
        var result: [LearnedCorrection] = []
        for sentence in sentences {
            for item in proposalsByID[sentence.id] ?? [] {
                let key = proposalKey(item)
                if seen.insert(key).inserted { result.append(item) }
            }
        }
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Optional Voice setup").font(.title2.bold())
                        Text("Read a few short sentences aloud containing your own names and terms. OpenFlow transcribes them with your speech model (\(model.settings.transcriptionModel(for: model.effectiveProvider))) to see what it mishears for your voice, then lets you save those fixes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Refresh sentences") { regenerate() }
                        .disabled(activeID != nil || transcribingID != nil)
                }

                GroupBox {
                    Label("Honest note: this does not retrain the cloud speech model itself. It discovers words the model mishears for your accent and saves personal spelling hints and replacement rules locally.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ForEach($sentences) { $sentence in
                    sentenceCard(sentence: $sentence)
                }

                if !allProposals.isEmpty {
                    GroupBox("Proposed corrections to save") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(allProposals, id: \.self) { item in
                                let key = proposalKey(item)
                                Toggle(isOn: Binding(
                                    get: { selectedKeys.contains(key) },
                                    set: { on in if on { selectedKeys.insert(key) } else { selectedKeys.remove(key) } }
                                )) {
                                    Text("Heard “\(item.spoken)” → Write as “\(item.written)”")
                                }
                            }
                            HStack {
                                Button("Save selected corrections") { saveSelected() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(selectedKeys.isEmpty)
                                Text("Saved corrections appear in Personalize → Learned words, where you can remove them anytime.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.top, 4)
                        }
                        .padding(4)
                    }
                }

                if let statusMessage {
                    Text(statusMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
        .onAppear {
            if sentences.isEmpty { regenerate() }
        }
        .onDisappear {
            if activeID != nil {
                model.onCancelPractice?()
                activeID = nil
            }
        }
    }

    @ViewBuilder
    private func sentenceCard(sentence: Binding<VoiceSetupSentence>) -> some View {
        let id = sentence.wrappedValue.id
        let isRecording = activeID == id
        let isTranscribing = transcribingID == id
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Sentence to read aloud", text: sentence.text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isRecording || isTranscribing)
                HStack(spacing: 10) {
                    if isRecording {
                        Button("Stop & Check") { stop(sentence: sentence.wrappedValue) }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                        ProgressView(value: Double(min(1, max(0, level))))
                            .frame(width: 90)
                        Button("Cancel") {
                            model.onCancelPractice?()
                            activeID = nil
                            level = 0
                        }
                    } else if isTranscribing {
                        ProgressView().controlSize(.small)
                        Text("Transcribing…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Record") { start(id: id) }
                            .disabled(activeID != nil || transcribingID != nil || model.stage != .idle)
                    }
                    Spacer()
                    if heardByID[id] != nil {
                        let count = proposalsByID[id]?.count ?? 0
                        Text(count == 0 ? "Matched cleanly" : "\(count) fix\(count == 1 ? "" : "es") found")
                            .font(.caption.bold())
                            .foregroundStyle(count == 0 ? .green : .orange)
                    }
                }
                if let heard = heardByID[id] {
                    Text("Heard: \(heard)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(4)
        }
    }

    private func regenerate() {
        sentences = VoiceSetupGenerator.sentences(
            profile: model.settings.profile,
            dictionary: model.settings.dictionary,
            learned: model.settings.learnedWords
        )
        heardByID = [:]
        proposalsByID = [:]
        selectedKeys = []
        statusMessage = nil
    }

    private func start(id: UUID) {
        statusMessage = nil
        level = 0
        let started = model.onStartPractice?({ newLevel in
            self.level = newLevel
        }, { errorMessage in
            self.activeID = nil
            self.statusMessage = errorMessage
        }) ?? false
        if started { activeID = id }
    }

    private func stop(sentence: VoiceSetupSentence) {
        activeID = nil
        transcribingID = sentence.id
        level = 0
        model.onStopPractice?(sentence.text) { result in
            self.transcribingID = nil
            switch result {
            case .success(let outcome):
                self.heardByID[sentence.id] = outcome.heard
                self.proposalsByID[sentence.id] = outcome.corrections
                for item in outcome.corrections {
                    self.selectedKeys.insert(self.proposalKey(item))
                }
                self.statusMessage = outcome.corrections.isEmpty
                    ? "Speech model heard that sentence cleanly — no correction needed."
                    : "Found \(outcome.corrections.count) possible fix\(outcome.corrections.count == 1 ? "" : "es"). Review and click Save selected corrections."
            case .failure(let error):
                self.statusMessage = "Could not transcribe sample: \(error.localizedDescription)"
            }
        }
    }

    private func saveSelected() {
        let chosen = allProposals.filter { selectedKeys.contains(proposalKey($0)) }
        let saved = model.saveVoiceSetupCorrections(chosen)
        statusMessage = saved > 0
            ? "Saved \(saved) correction\(saved == 1 ? "" : "s") to Learned words."
            : "No new corrections saved."
        selectedKeys.removeAll()
    }

    private func proposalKey(_ item: LearnedCorrection) -> String {
        item.spoken.lowercased() + "->" + item.written.lowercased()
    }
}
