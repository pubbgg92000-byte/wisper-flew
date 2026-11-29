import AppKit
import OpenFlowCore
import os

/// Orchestrates one dictation: shortcut → record → transcribe → clean up / command → insert → history.
@MainActor
final class DictationController {
    enum Phase: Equatable { case idle, recording, processing }

    private let model: AppModel
    private let recorder = AudioRecorder()
    private let overlay = OverlayController()
    private let inserter = TextInserter()
    private let logger = Logger(subsystem: "dev.openflow.mac", category: "dictation")
    private var machine = HotkeyStateMachine()

    private(set) var phase: Phase = .idle { didSet { onPhaseChange?(phase) } }
    private var context: AppContext?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?
    private var tailWork: DispatchWorkItem?
    /// App the user was typing in. OpenFlow itself is never the paste target.
    private var targetPID: pid_t?
    private var lastExternalPID: pid_t?
    private var activationObserver: NSObjectProtocol?

    var onPhaseChange: ((Phase) -> Void)?

    /// Keep the microphone open after the key is released so the last word is not cut off.
    static let releaseTail: TimeInterval = 0.45
    /// Recordings shorter than this are treated as accidental taps.
    static let minimumDuration: TimeInterval = 0.35
    /// Peak sample level below this is treated as silence.
    static let silencePeak: Float = 0.012

    init(model: AppModel) {
        self.model = model
        recorder.onLevel = { [weak self] level in
            MainActor.assumeIsolated { self?.overlay.push(level: level) }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
                self.lastExternalPID = app.processIdentifier
            }
        }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: Shortcut events

    func triggerDown(commandModifierHeld: Bool) {
        guard phase != .processing else { return }
        machine.mode = model.settings.shortcutMode
        perform(machine.press(at: now), commandModifierHeld: commandModifierHeld)
    }

    func triggerUp() {
        perform(machine.release(at: now))
    }

    func escape() {
        if tailWork != nil || phase == .processing {
            tailWork?.cancel()
            tailWork = nil
            processingTask?.cancel()
            processingTask = nil
            recorder.cancel()
            finishVisuals(state: .error("Cancelled"), status: "Cancelled")
            return
        }
        perform(machine.escape())
    }

    func otherKeyPressed() {
        guard phase == .recording else { return }
        perform(machine.otherKeyPressed())
    }

    func commandModifierChanged(_ held: Bool) {
        guard phase == .recording, held, model.settings.commandModeEnabled, !commandMode else { return }
        commandMode = true
        overlay.update(machine.isLocked ? .locked : .command)
        model.stateText = "Command mode — say how to change the selected text"
    }

    /// Dedicated hands-free shortcut: start locked, or finish if already recording.
    func handsFreeToggle() {
        switch phase {
        case .idle:
            machine.mode = model.settings.shortcutMode
            machine.startedExternally()
            startRecording(command: false)
            if phase == .recording {
                overlay.update(.locked)
                model.stateText = "Hands-free — press the hands-free shortcut again to finish, Esc to cancel"
            }
        case .recording:
            machine.reset()
            stopAndProcess()
        case .processing:
            break
        }
    }

    // MARK: Menu / dashboard

    func toggleFromUI() {
        switch phase {
        case .idle:
            machine.startedExternally()
            startRecording(command: false)
            if phase == .recording { overlay.update(.locked) }
        case .recording:
            machine.reset()
            stopAndProcess()
        case .processing:
            break
        }
    }

    func cancelFromUI() {
        if phase == .processing { escape(); return }
        machine.reset()
        cancelRecording(status: "Dictation cancelled")
    }

    func resetShortcutState() {
        guard phase == .idle else { return }
        machine.reset()
    }

    // MARK: State machine actions

    private func perform(_ action: HotkeyAction, commandModifierHeld: Bool = false) {
        switch action {
        case .none:
            break
        case .start:
            startRecording(command: commandModifierHeld)
        case .stop:
            stopAndProcess()
        case .cancel:
            cancelRecording(status: phase == .recording ? "Hold the shortcut to talk, or double-tap it for hands-free" : "Dictation cancelled", quiet: true)
        case .lock:
            overlay.update(.locked)
            model.stateText = "Hands-free — press the shortcut again to finish, Esc to cancel"
            playStartSoundIfNeeded()
        case .scheduleTapCheck:
            let window = machine.doubleTapWindow
            DispatchQueue.main.asyncAfter(deadline: .now() + window + 0.01) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.perform(self.machine.tapWindowExpired(at: self.now))
                }
            }
        }
    }

    private func startRecording(command: Bool) {
        guard phase == .idle else { return }
        if SystemPermission.microphoneUndetermined {
            machine.reset()
            SystemPermission.requestMicrophone { _ in
                Task { @MainActor in self.model.refreshPermissions() }
            }
            model.stateText = "Allow microphone access, then try again"
            return
        }
        let settings = model.settings
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetPID = front.processIdentifier
            lastExternalPID = front.processIdentifier
        } else {
            targetPID = lastExternalPID
        }
        commandMode = command && settings.commandModeEnabled
        let wantsSelection = commandMode || (settings.contextAwareness && settings.useSelectedTextAsContext)
        context = settings.contextAwareness || commandMode ? FrontmostContext.capture(includeSelection: wantsSelection) : nil
        commandSelection = commandMode ? context?.selectedText : nil
        do {
            try recorder.start()
        } catch {
            machine.reset()
            model.stateText = error.localizedDescription
            overlay.show(.error(shortMessage(error.localizedDescription)))
            overlay.hide(after: 2.5)
            if case RecorderError.microphoneDenied = error { model.requestDashboard?() }
            return
        }
        phase = .recording
        model.isRecording = true
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        overlay.model.hint = "Esc to cancel"
        overlay.show(commandMode ? .command : .listening)
        // Delay the start sound so quick accidental taps stay silent.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.playStartSoundIfNeeded() }
        }
        feedbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func playStartSoundIfNeeded() {
        guard feedbackWork != nil, phase == .recording else { return }
        feedbackWork = nil
        if model.settings.soundEnabled { NSSound(named: "Tink")?.play() }
    }

    private func cancelRecording(status: String, quiet: Bool = false) {
        guard phase == .recording else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        recorder.cancel()
        phase = .idle
        model.isRecording = false
        model.stateText = status
        overlay.hide()
    }

    private func stopAndProcess() {
        guard phase == .recording else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        phase = .processing
        model.stateText = "Catching the last words…"
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tailWork = nil
                self.captureAndTranscribe()
            }
        }
        tailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTail, execute: work)
    }

    private func captureAndTranscribe() {
        let audio = recorder.stop()
        model.isRecording = false
        guard audio.duration >= Self.minimumDuration else {
            phase = .idle
            model.stateText = "Too short — hold the shortcut while you speak"
            overlay.hide()
            return
        }
        guard audio.peak >= Self.silencePeak else {
            phase = .idle
            finishVisuals(state: .error("No speech detected"), status: "No speech detected — check your microphone input")
            return
        }
        phase = .processing
        let settings = model.settings
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        let isCommand = commandMode
        let context = self.context
        var selection = commandSelection
        overlay.update(.processing(provider == .appleOnDevice ? "Transcribing on device…" : "Transcribing…"))
        model.stateText = "Processing…"

        processingTask = Task { [weak self] in
            guard let self else { return }
            if isCommand, selection == nil {
                selection = await self.inserter.copySelection()
            }
            await self.process(audio: audio, settings: settings, provider: provider, apiKey: apiKey, context: context, isCommand: isCommand, selection: selection)
        }
    }

    private func process(audio: RecordedAudio, settings: AppSettings, provider: AIProvider, apiKey: String?, context: AppContext?, isCommand: Bool, selection: String?) async {
        let client: OpenAICompatibleClient? = {
            guard let apiKey, let base = ProviderCatalog.baseURL(for: provider) else { return nil }
            return OpenAICompatibleClient(baseURL: base, apiKey: apiKey)
        }()

        // 1. Transcription
        var raw: String
        var engineParts: [String] = []
        do {
            if let client {
                do {
                    raw = try await client.transcribe(
                        wav: audio.wav,
                        model: settings.transcriptionModel(for: provider),
                        language: ProviderCatalog.whisperLanguageCode(for: settings.localeIdentifier),
                        prompt: PromptBuilder.transcriptionHint(dictionary: settings.dictionary, snippets: settings.snippets),
                        timeout: max(20, audio.duration * 1.5)
                    )
                    engineParts.append("\(ProviderCatalog.displayName(for: provider)) \(settings.transcriptionModel(for: provider))")
                } catch {
                    guard !Task.isCancelled else { return }
                    logger.error("Cloud transcription failed: \(error.localizedDescription, privacy: .public)")
                    guard settings.appleSpeechFallback, AppleSpeechTranscriber.isAuthorized else { throw error }
                    update(.processing("Cloud failed — transcribing on device…"))
                    raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                    engineParts.append("Apple on-device (cloud failed)")
                }
            } else {
                raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                engineParts.append("Apple on-device")
            }
        } catch {
            guard !Task.isCancelled else { return }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            finishVisuals(state: .error("Transcription failed"), status: "Transcription failed: \(error.localizedDescription)")
            return
        }
        guard !Task.isCancelled else { return }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            finishVisuals(state: .error("No speech recognized"), status: "No speech recognized")
            return
        }

        let chat: CleanupEngine.Chat? = client.map { client in
            let model = settings.cleanupModel(for: provider)
            return { messages in try await client.chat(model: model, messages: messages, timeout: 20) }
        }

        // 2a. Command mode: rewrite the selection.
        if isCommand {
            guard let selection, !selection.isEmpty else {
                // Nothing selected: fall through to normal dictation.
                await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: "No text was selected, so it was inserted as dictation.")
                return
            }
            guard let chat else {
                finishVisuals(state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            update(.processing("Applying “\(String(raw.prefix(40)))”…"))
            do {
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: context, chat: chat)
                guard !Task.isCancelled else { return }
                engineParts.append(settings.cleanupModel(for: provider))
                deliver(text: output, raw: raw, settings: settings, context: context, mode: "command", engine: engineParts.joined(separator: " → "), note: nil)
            } catch {
                guard !Task.isCancelled else { return }
                finishVisuals(state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        // 2b. Dictation cleanup.
        await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: nil)
    }

    private func finishDictation(raw: String, settings: AppSettings, provider: AIProvider, chat: CleanupEngine.Chat?, context: AppContext?, engineParts: [String], note: String?) async {
        var parts = engineParts
        if settings.cleanupLevel != .none, chat != nil { update(.processing("Polishing…")) }
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: context, chat: chat, timeout: 8)
        guard !Task.isCancelled else { return }
        if outcome.usedAI {
            parts.append(settings.cleanupModel(for: provider))
        } else if settings.cleanupLevel != .none {
            parts.append("local cleanup")
            if let reason = outcome.fallbackReason, chat != nil {
                logger.notice("AI cleanup fell back: \(reason, privacy: .public)")
            }
        }
        var finalNote = note
        if !outcome.usedAI, chat != nil, let reason = outcome.fallbackReason, settings.cleanupLevel != .none {
            finalNote = "AI cleanup skipped (\(reason)); used local cleanup."
        }
        deliver(text: outcome.text, raw: raw, settings: settings, context: context, mode: "dictation", engine: parts.joined(separator: " → "), note: finalNote)
    }

    private func deliver(text: String, raw: String, settings: AppSettings, context: AppContext?, mode: String, engine: String, note: String?) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishVisuals(state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }
        UserDefaults.standard.set(text, forKey: "lastTranscript")
        let outcome = inserter.insert(text, autoPaste: settings.automaticPaste, restoreClipboard: settings.restoreClipboard, targetPID: targetPID)
        Task { await model.appendHistory(raw: raw, cleaned: text, appName: context?.appName, mode: mode, engine: engine) }
        if settings.soundEnabled { NSSound(named: "Pop")?.play() }
        switch outcome {
        case .pasted:
            let base = mode == "command" ? "Replaced selection and copied it" : "Inserted text and copied it"
            finishVisuals(state: .success(mode == "command" ? "Edited" : "Inserted"), status: note.map { "\(base). \($0)" } ?? base, delay: 0.6)
        case .copiedOnly(let message):
            finishVisuals(state: .error("Copied — press ⌘V"), status: message, delay: 2.5)
            if !SystemPermission.canPostEvents { model.permissionWarning = message }
        }
    }

    private func update(_ state: OverlayState) {
        guard phase == .processing else { return }
        overlay.update(state)
    }

    private func finishVisuals(state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        phase = .idle
        processingTask = nil
        model.isRecording = false
        model.stateText = status
        overlay.update(state)
        overlay.hide(after: delay)
    }

    private func shortMessage(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(57)) + "…" : text
    }
}
