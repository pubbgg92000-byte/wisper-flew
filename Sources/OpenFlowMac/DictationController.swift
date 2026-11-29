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

    private(set) var phase: Phase = .idle {
        didSet {
            onPhaseChange?(phase)
            model.isRecording = phase == .recording
            model.isBusy = phase != .idle
            if phase != .idle && model.activityLabel == "OpenFlow is ready" {
                model.activityLabel = phase == .recording ? "Listening…" : "Transcribing…"
            }
        }
    }
    private var generation = 0
    private var elapsedTimer: Timer?
    private var recordingStartedAt: Date?
    private var captureNote: String?
    /// Input disappeared after recording had already started.
    private var routeLost = false
    private var context: AppContext?
    /// App that was frontmost when this take started. Paste goes back there.
    private var targetPID: pid_t?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?

    var onPhaseChange: ((Phase) -> Void)?
    /// Status text changed without a phase change (for example, no microphone).
    var onStatusChange: (() -> Void)?

    /// Recordings shorter than this are treated as accidental taps.
    static let minimumDuration: TimeInterval = 0.35
    /// Peak sample level below this is treated as silence.
    static let silencePeak: Float = 0.012

    init(model: AppModel) {
        self.model = model
        recorder.onLevel = { [weak self] level in
            MainActor.assumeIsolated { self?.overlay.push(level: level) }
        }
        recorder.onDurationLimit = { [weak self] in
            MainActor.assumeIsolated {
                self?.captureNote = "Reached the 20-minute limit. Transcribing what was captured."
                self?.stopAndProcess()
            }
        }
        recorder.onRouteLost = { [weak self] in
            MainActor.assumeIsolated {
                self?.routeLost = true
                self?.captureNote = "Microphone disconnected. Transcribing what was captured."
                self?.stopAndProcess()
            }
        }
    }

    func prepareMicrophone() {
        recorder.warm(inputDeviceUniqueID: model.settings.inputDeviceUniqueID)
    }

    func shutdownMicrophone() {
        recorder.shutdown()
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
        if phase == .processing {
            generation += 1
            processingTask?.cancel()
            processingTask = nil
            FailedTakeStore.removeFile(in: model.supportDirectory)
            model.refreshFailedTake()
            model.activityLabel = "Cancelled"
            finishVisuals(state: .error("Cancelled"), status: "Cancelled")
            return
        }
        let action = machine.escape()
        if action == .none, phase == .recording {
            machine.reset()
            cancelRecording(status: "Dictation cancelled")
            return
        }
        perform(action)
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
                model.stateText = "Hands-free — press the shortcut again to finish, or Esc to cancel"
            }
        case .recording:
            machine.reset()
            stopAndProcess()
        case .processing:
            escape()
        }
    }

    // MARK: Menu / dashboard

    func toggleFromUI() {
        switch phase {
        case .idle:
            machine.startedExternally()
            startRecording(command: false)
            if phase == .recording {
                overlay.update(.locked)
                model.stateText = "Hands-free — press the shortcut again to finish, or Esc to cancel"
            }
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
            onStatusChange?()
            return
        }
        let settings = model.settings
        commandMode = command && settings.commandModeEnabled
        targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let wantsSelection = commandMode || (settings.contextAwareness && settings.useSelectedTextAsContext)
        context = settings.contextAwareness || commandMode ? FrontmostContext.capture(includeSelection: wantsSelection) : nil
        commandSelection = commandMode ? context?.selectedText : nil
        do {
            try recorder.start(inputDeviceUniqueID: settings.inputDeviceUniqueID)
        } catch {
            machine.reset()
            if case RecorderError.noInputDevice = error {
                showMissingMicrophone()
                return
            }
            model.activityLabel = "Dictation failed"
            model.stateText = error.localizedDescription
            overlay.show(.error(shortMessage(error.localizedDescription)))
            overlay.hide(after: 2.5)
            onStatusChange?()
            if case RecorderError.microphoneDenied = error { model.requestDashboard?() }
            return
        }
        FailedTakeStore.removeFile(in: model.supportDirectory)
        model.refreshFailedTake()
        captureNote = nil
        routeLost = false
        model.isRecording = true
        model.activityLabel = "Listening…"
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        phase = .recording
        beginElapsed()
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
        freezeElapsed()
        FailedTakeStore.removeFile(in: model.supportDirectory)
        model.refreshFailedTake()
        routeLost = false
        model.isRecording = false
        model.stateText = status
        phase = .idle
        if quiet {
            model.activityLabel = "OpenFlow is ready"
            model.elapsedText = ""
            overlay.hide()
        } else {
            model.activityLabel = "Cancelled"
            overlay.update(.error("Cancelled"))
            overlay.hide(after: 1.2)
        }
    }

    private func stopAndProcess() {
        guard phase == .recording else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        freezeElapsed()
        let audio = recorder.stop()
        model.isRecording = false
        let lostMic = routeLost
        routeLost = false
        let note = captureNote ?? (audio.hitDurationLimit ? "Reached the 20-minute limit. Transcribing what was captured." : nil)
        captureNote = nil
        guard audio.duration >= Self.minimumDuration else {
            if lostMic {
                showMicrophoneDisconnected()
            } else {
                model.activityLabel = "OpenFlow is ready"
                model.elapsedText = ""
                model.stateText = "Too short — hold the shortcut while you speak"
                phase = .idle
                overlay.hide()
            }
            return
        }
        guard audio.peak >= Self.silencePeak else {
            if lostMic {
                showMicrophoneDisconnected()
            } else {
                model.activityLabel = "Dictation failed"
                finishVisuals(state: .error("No speech detected"), status: "No speech detected — check your microphone input")
            }
            return
        }
        generation += 1
        let token = generation
        let settings = model.settings
        let limitNote = note
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        let isCommand = commandMode
        let context = self.context
        var selection = commandSelection
        let transcribing = provider == .appleOnDevice ? "Transcribing on device…" : "Transcribing…"
        model.activityLabel = "Transcribing…"
        model.stateText = limitNote ?? transcribing
        phase = .processing
        overlay.update(.processing(transcribing))

        processingTask = Task { [weak self] in
            guard let self else { return }
            if isCommand, selection == nil {
                selection = await self.inserter.copySelection()
            }
            await self.process(audio: audio, settings: settings, provider: provider, apiKey: apiKey, context: context, isCommand: isCommand, selection: selection, generation: token, limitNote: limitNote)
        }
    }

    func retryFailedTake() {
        guard phase == .idle else { return }
        let directory = model.supportDirectory
        generation += 1
        let token = generation
        targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        model.activityLabel = "Transcribing…"
        model.stateText = "Retrying the last failed recording…"
        phase = .processing
        overlay.show(.processing("Transcribing…"))
        processingTask = Task { [weak self] in
            guard let self else { return }
            let wav = await FailedTakeStore(directory: directory).load()
            guard let wav, !wav.isEmpty else {
                self.finishVisuals(state: .error("Nothing to retry"), status: "No failed recording is saved")
                return
            }
            guard token == self.generation else { return }
            let audio = RecordedAudio(wav: wav, duration: 1, peak: 1)
            let settings = self.model.settings
            let provider = self.model.effectiveProvider
            let apiKey = KeychainStore.apiKey(for: provider)
            await self.process(audio: audio, settings: settings, provider: provider, apiKey: apiKey, context: nil, isCommand: false, selection: nil, generation: token, limitNote: nil)
        }
    }

    private func process(audio: RecordedAudio, settings: AppSettings, provider: AIProvider, apiKey: String?, context: AppContext?, isCommand: Bool, selection: String?, generation: Int, limitNote: String?) async {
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
                    guard generation == self.generation, !Task.isCancelled else { return }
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
            guard generation == self.generation, !Task.isCancelled else { return }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            await retainFailedAudio(audio.wav, generation: generation)
            guard generation == self.generation, !Task.isCancelled else { return }
            model.activityLabel = "Dictation failed"
            model.refreshFailedTake()
            finishVisuals(state: .error("Transcription failed"), status: "Transcription failed: \(error.localizedDescription). The recording was kept — use Retry Failed Recording.")
            return
        }
        guard generation == self.generation, !Task.isCancelled else { return }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            await retainFailedAudio(audio.wav, generation: generation)
            guard generation == self.generation, !Task.isCancelled else { return }
            model.activityLabel = "Dictation failed"
            model.refreshFailedTake()
            finishVisuals(state: .error("No speech recognized"), status: "No speech recognized. The recording was kept — use Retry Failed Recording.")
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
                await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: "No text was selected, so it was inserted as dictation.", generation: generation)
                return
            }
            guard let chat else {
                finishVisuals(state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            model.activityLabel = "Refining…"
            update(.processing("Refining…"))
            do {
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: context, chat: chat)
                guard generation == self.generation, !Task.isCancelled else { return }
                engineParts.append(settings.cleanupModel(for: provider))
                deliver(text: output, raw: raw, settings: settings, context: context, mode: "command", engine: engineParts.joined(separator: " → "), note: nil, generation: generation)
            } catch {
                guard generation == self.generation, !Task.isCancelled else { return }
                model.activityLabel = "Dictation failed"
                finishVisuals(state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        // 2b. Dictation cleanup.
        await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: limitNote, generation: generation)
    }

    private func finishDictation(raw: String, settings: AppSettings, provider: AIProvider, chat: CleanupEngine.Chat?, context: AppContext?, engineParts: [String], note: String?, generation: Int) async {
        var parts = engineParts
        if settings.cleanupLevel != .none, chat != nil {
            model.activityLabel = "Refining…"
            update(.processing("Refining…"))
        }
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: context, chat: chat, timeout: 8)
        guard generation == self.generation, !Task.isCancelled else { return }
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
        deliver(text: outcome.text, raw: raw, settings: settings, context: context, mode: "dictation", engine: parts.joined(separator: " → "), note: finalNote, generation: generation)
    }

    private func deliver(text: String, raw: String, settings: AppSettings, context: AppContext?, mode: String, engine: String, note: String?, generation: Int) {
        guard generation == self.generation, !Task.isCancelled else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.activityLabel = "Dictation failed"
            finishVisuals(state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }
        model.activityLabel = "Inserting…"
        update(.processing("Inserting…"))
        guard generation == self.generation, !Task.isCancelled else { return }
        UserDefaults.standard.set(text, forKey: SessionDefaults.lastTranscriptKey)
        let outcome = inserter.insert(text, autoPaste: settings.automaticPaste, restoreClipboard: settings.restoreClipboard, targetPID: targetPID)
        FailedTakeStore.removeFile(in: model.supportDirectory)
        model.refreshFailedTake()
        Task { await model.appendHistory(raw: raw, cleaned: text, appName: context?.appName, mode: mode, engine: engine) }
        if settings.soundEnabled { NSSound(named: "Pop")?.play() }
        switch outcome {
        case .pasted(let message):
            model.activityLabel = "Inserted"
            let status = note.map { "\(message) \($0)" } ?? message
            finishVisuals(state: .success("Inserted and copied"), status: status, delay: 2.5)
        case .copiedOnly(let message):
            model.activityLabel = "Copied"
            finishVisuals(state: .error("Copied"), status: message, delay: 2.5)
            if !SystemPermission.canPostEvents { model.permissionWarning = message }
        }
    }

    private func retainFailedAudio(_ wav: Data, generation: Int) async {
        guard generation == self.generation, !Task.isCancelled, wav.count > 44 else { return }
        try? await FailedTakeStore(directory: model.supportDirectory).save(wav)
        guard generation == self.generation, !Task.isCancelled else {
            FailedTakeStore.removeFile(in: model.supportDirectory)
            return
        }
    }

    private func beginElapsed() {
        recordingStartedAt = Date()
        model.elapsedText = "0:00"
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickElapsed() }
        }
    }

    private func tickElapsed() {
        guard phase == .recording, let recordingStartedAt else { return }
        model.elapsedText = OverlayClock.format(Date().timeIntervalSince(recordingStartedAt))
    }

    private func freezeElapsed() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        if let recordingStartedAt {
            model.elapsedText = OverlayClock.format(Date().timeIntervalSince(recordingStartedAt))
        }
        recordingStartedAt = nil
    }

    private func update(_ state: OverlayState) {
        guard phase == .processing else { return }
        overlay.update(state)
    }

    private func showMissingMicrophone() {
        let decision = DictationMicrophoneGate.evaluate(connectedInputCount: 0)
        model.activityLabel = "Dictation failed"
        model.stateText = decision.statusMessage ?? DictationMicrophoneGate.missingStatusMessage
        overlay.show(.error(decision.overlayMessage ?? DictationMicrophoneGate.missingOverlayMessage))
        overlay.hide(after: 4.5)
        onStatusChange?()
        model.refreshInputDevices()
        if decision.opensSoundInputSettings {
            SystemPermission.openSoundInputSettings()
        }
    }

    /// Route lost before there was anything worth transcribing. Keeps the reason on screen.
    private func showMicrophoneDisconnected() {
        model.activityLabel = "Dictation failed"
        model.stateText = DictationMicrophoneGate.disconnectedStatusMessage
        phase = .idle
        overlay.update(.error(DictationMicrophoneGate.disconnectedOverlayMessage))
        overlay.hide(after: 3.0)
        model.refreshInputDevices()
        onStatusChange?()
    }

    private func finishVisuals(state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        processingTask = nil
        model.isRecording = false
        model.stateText = status
        let wasIdle = phase == .idle
        phase = .idle
        overlay.update(state)
        overlay.hide(after: delay)
        if wasIdle { onStatusChange?() }
    }

    private func shortMessage(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(57)) + "…" : text
    }
}
