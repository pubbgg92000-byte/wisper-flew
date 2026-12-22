import SwiftUI
import OpenFlowCore

/// Words OpenFlow learned from how you speak and edit: review, approve or remove them, and add your own.
struct LearnedWordsView: View {
    @ObservedObject var model: AppModel
    @State private var newWord = ""

    private var words: [LearnedWord] { LearnedVocabulary.visible(model.settings.learnedWords) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Learned words").font(.title2.bold())
            Text("OpenFlow gives these to the speech model as spelling hints and to the cleanup step as preferred spellings. They are stored only on this Mac, in OpenFlow's settings.")
                .font(.caption).foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Learn as I speak", isOn: $model.settings.autoLearn)
                    Text("Notices when you edit text OpenFlow inserted (in apps that expose their text) and terms you use often. In VS Code, Warp or terminals, use Menu Bar → Fix Last Dictation… (or History → Train) to teach misheard words directly. Nothing extra is sent anywhere.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Turn a correction into an automatic replacement after", selection: $model.settings.learnThreshold) {
                        Text("1 time").tag(1)
                        Text("2 times").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .disabled(!model.settings.autoLearn)
                }
                .padding(4)
            }

            HStack {
                TextField("Add a word or name, e.g. Keydemand", text: $newWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("Add", action: add).disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                Spacer()
                Button {
                    Task { await model.improveVocabularyWithAI() }
                } label: {
                    if model.isImprovingVocabulary { ProgressView().controlSize(.small) } else { Text("Improve with AI") }
                }
                .disabled(model.isImprovingVocabulary)
                .help("Sends your recent dictated text to your cleanup model once and asks it to suggest names and terms. Suggestions stay unused until you approve them.")
            }
            if let note = model.learningNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }

            List {
                ForEach(words) { word in
                    row(word)
                }
            }
            .overlay {
                if words.isEmpty {
                    ContentUnavailableView(
                        "Nothing learned yet", systemImage: "brain",
                        description: Text("Words you correct or use often will appear here.")
                    )
                }
            }
        }
        .padding()
    }

    private func add() {
        if model.addLearnedWord(newWord) { newWord = "" }
    }

    @ViewBuilder
    private func row(_ word: LearnedWord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(word.term).font(.body.weight(.medium))
                    if !word.reviewed {
                        Text("New").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.18), in: Capsule())
                    }
                }
                Text(detail(word)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !word.reviewed || word.status == .suggested || word.status == .pending {
                Button(word.status == .suggested ? "Approve" : "Keep") { model.approveLearnedWord(word.id) }
            }
            Button("Remove", role: .destructive) { model.removeLearnedWord(word.id) }
        }
        .padding(.vertical, 2)
    }

    private func detail(_ word: LearnedWord) -> String {
        var parts = [word.source.label]
        if let spoken = word.spoken { parts.append("heard as “\(spoken)”") }
        switch word.status {
        case .suggested: parts.append("not used until approved")
        case .pending: parts.append("seen \(word.count)×, replaces automatically after \(model.settings.learnThreshold)×")
        case .active: if word.count > 1 { parts.append("seen \(word.count)×") }
        case .blocked: break
        }
        return parts.joined(separator: " · ")
    }
}
