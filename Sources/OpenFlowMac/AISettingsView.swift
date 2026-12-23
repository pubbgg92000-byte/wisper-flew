import SwiftUI
import OpenFlowCore

struct AISettingsView: View {
    @ObservedObject var model: AppModel
    @State private var keyDrafts: [AIProvider: String] = [:]

    var body: some View {
        Form {
            Section("Engine") {
                Picker("Provider", selection: $model.settings.provider) {
                    Text("Groq (fast, recommended)").tag(AIProvider.groq)
                    Text("OpenAI").tag(AIProvider.openAI)
                    Text("Apple on-device only (no key, no upload)").tag(AIProvider.appleOnDevice)
                }
                Label(model.engineSummary, systemImage: model.effectiveProvider == .appleOnDevice ? "lock.laptopcomputer" : "cloud")
                    .font(.callout).foregroundStyle(.secondary)
            }

            ForEach([AIProvider.groq, .openAI], id: \.self) { provider in
                providerSection(provider)
            }

            Section("Cleanup") {
                Picker("Cleanup level", selection: $model.settings.cleanupLevel) {
                    Text("None — insert exactly what was heard").tag(CleanupLevel.none)
                    Text("Light — punctuation & fillers, keep my words").tag(CleanupLevel.light)
                    Text("Full — polished: corrections, lists, grammar").tag(CleanupLevel.full)
                }
                Toggle("Adapt style to the app I’m typing in", isOn: $model.settings.contextAwareness)
                Text("Casual in Slack/Messages/WhatsApp, formal in Mail/Gmail/Outlook, code-friendly in Xcode/VS Code/Cursor/Terminal/Warp.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Also send selected text as context (Accessibility)", isOn: $model.settings.useSelectedTextAsContext)
                    .disabled(!model.settings.contextAwareness)
                Toggle("Match the text around the cursor (Accessibility)", isOn: $model.settings.useSurroundingText)
                    .disabled(!model.settings.contextAwareness)
                Text("Sends up to 200 characters before and 100 after the cursor to the cleanup model, so capitals, spacing and names fit what is already there. Never read from password fields, terminals or password managers, and skipped when the text looks like a key or password.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("If the cloud fails, transcribe on this Mac (Apple Speech)", isOn: $model.settings.appleSpeechFallback)
                Text("If AI cleanup errors or takes longer than 8 seconds, OpenFlow inserts the raw transcript with local cleanup instead. History keeps both raw and cleaned text.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { model.refreshKeys() }
    }

    @ViewBuilder
    private func providerSection(_ provider: AIProvider) -> some View {
        let name = ProviderCatalog.displayName(for: provider)
        Section(name) {
            HStack {
                SecureField(model.hasKey(provider) ? "Key saved in Keychain — paste to replace" : "Paste your \(name) API key", text: binding(for: provider))
                    .textFieldStyle(.roundedBorder)
                Button("Save") {
                    model.saveKey(keyDrafts[provider] ?? "", for: provider)
                    keyDrafts[provider] = ""
                }
                .disabled((keyDrafts[provider] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                if model.hasKey(provider) {
                    Button("Remove", role: .destructive) { model.deleteKey(for: provider) }
                }
            }
            HStack {
                Image(systemName: model.hasKey(provider) ? "key.fill" : "key")
                    .foregroundStyle(model.hasKey(provider) ? .green : .secondary)
                Text(model.hasKey(provider) ? "Stored in your macOS Keychain" : "No key stored")
                    .font(.caption).foregroundStyle(.secondary)
                if let url = ProviderCatalog.keyConsoleURL(for: provider) {
                    Link("Get a key", destination: url).font(.caption)
                }
                Spacer()
                Button(model.testingProvider == provider ? "Testing…" : "Test connection") {
                    Task { await model.testConnection(provider) }
                }
                .disabled(!model.hasKey(provider) || model.testingProvider != nil)
            }
            if let status = model.connectionStatus[provider] {
                Text(status).font(.caption).foregroundStyle(status.hasPrefix("Failed") ? .red : .secondary).textSelection(.enabled)
            }
            ModelField(title: "Speech model", value: transcriptionBinding(provider), suggestions: ProviderCatalog.suggestedTranscriptionModels(for: provider))
            ModelField(title: "Cleanup model", value: cleanupBinding(provider), suggestions: ProviderCatalog.suggestedCleanupModels(for: provider))
        }
    }

    private func binding(for provider: AIProvider) -> Binding<String> {
        Binding(get: { keyDrafts[provider] ?? "" }, set: { keyDrafts[provider] = $0 })
    }

    private func transcriptionBinding(_ provider: AIProvider) -> Binding<String> {
        provider == .groq ? $model.settings.groqTranscriptionModel : $model.settings.openAITranscriptionModel
    }

    private func cleanupBinding(_ provider: AIProvider) -> Binding<String> {
        provider == .groq ? $model.settings.groqCleanupModel : $model.settings.openAICleanupModel
    }
}

private struct ModelField: View {
    let title: String
    @Binding var value: String
    let suggestions: [String]
    @State private var draft = ""

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            TextField("model id", text: $draft, onCommit: commit)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .onAppear { draft = value }
                .onChange(of: value) { draft = value }
            Menu("Choose") {
                ForEach(suggestions, id: \.self) { id in
                    Button(id) { value = id; draft = id }
                }
            }
            .fixedSize()
            Button("Set", action: commit).disabled(draft == value || draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { value = trimmed }
    }
}
