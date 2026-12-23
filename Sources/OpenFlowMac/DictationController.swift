import AppKit
import OpenFlowCore
import os

/// Orchestrates one dictation: shortcut → record → transcribe → clean up / command → insert → history.
@MainActor
final class DictationController {
    private let model: AppModel
    private let recorder = AudioRecorder()
    private let overlay = OverlayController()
    private let inserter = TextInserter()
    private let failedTakes: FailedTakeStore
    private let logger = Logger(subsystem: "dev.openflow.mac", category: "dictation")
    private var machine = HotkeyStateMachine()

    private(set) var phase: DictationPhase = .idle {
        didSet {
            model.dictationPhase = phase
            model.isRecording = phase == .recording
            onPhaseChange?(phase)
        }
    }
    private var context: AppContext?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?
    private var tailWork: DispatchWorkItem?
    private var generation = 0
    private var capturedGeneration: Int?
    /// App the user was typing in. OpenFlow itself is never the paste target.
    private var targetPID: pid_t?
    private var lastExternalPID: pid_t?
    private var activationObserver: NSObjectProtocol?

    var onPhaseChange: ((DictationPhase) -> Void)?

    /// Keep the microphone open after the key is released so the last word is not cut off.
    static let releaseTail: TimeInterval = 0.45
    /// Recordings shorter than this are treated as accidental taps.
    static let minimumDuration: TimeInterval = 0.35
    /// Peak sample level below this is treated as silence.
    static let silencePeak: Float = 0.012

    init(model: AppModel, appSupportURL: URL) {
        self.model = model
        self.failedTakes = FailedTakeStore(directory: appSupportURL)
        recorder.onLevel = { [weak self] level in
            MainActor.assumeIsolated { self?.overlay.push(level: level) }
        }
        recorder.onCapReached = { [weak self] in
            MainActor.assumeIsolated { self?.handleDurationCap() }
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
        Task { await refreshFailedTakeAvailability() }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var cancelHint: String { "\(ShortcutText.cancel(model.settings)) to cancel" }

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
            abortGeneration(status: "Cancelled")
            return
        }
        if phase == .idle, model.failedTakeAvailable {
            Task { await discardFailedTake() }
            model.stateText = "Retry discarded"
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
        overlay.update(.command)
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
                model.stateText = "Hands-free — press the hands-free shortcut again to finish, \(cancelHint)"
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
        if phase == .idle, model.failedTakeAvailable {
            Task { await discardFailedTake() }
            model.stateText = "Retry discarded"
            return
        }
        machine.reset()
        cancelRecording(status: "Dictation cancelled")
    }

    func resetShortcutState() {
        guard phase == .idle else { return }
        machine.reset()
    }

    func retryFailedTake() {
        guard phase == .idle else { return }
        processingTask?.cancel()
        generation += 1
        let gen = generation
        phase = .processing
        model.stateText = "Retrying last recording…"
        overlay.model.hint = cancelHint
        overlay.show(.transcribing("Retrying…"))
        processingTask = Task { [weak self] in
            guard let self else { return }
            guard let wav = await self.failedTakes.load(), !wav.isEmpty else {
                self.setFailedTakeAvailable(false)
                self.finishVisuals(generation: gen, state: .error("Nothing to retry"), status: "No saved recording to retry")
                return
            }
            let audio = RecordedAudio(
                wav: wav,
                duration: max(Self.minimumDuration, WAVEncoder.duration(sampleCount: wav.count / 2, sampleRate: AudioRecorder.sampleRate)),
                peak: 1,
                hitDurationCap: false
            )
            await self.process(
                audio: audio,
                settings: self.model.settings,
                provider: self.model.effectiveProvider,
                apiKey: KeychainStore.apiKey(for: self.model.effectiveProvider),
                context: nil,
                isCommand: false,
                selection: nil,
                generation: gen
            )
        }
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
            model.stateText = "Hands-free — press the shortcut again to finish, \(cancelHint)"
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
        generation += 1
        capturedGeneration = nil
        phase = .recording
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        overlay.model.hint = cancelHint
        overlay.show(commandMode ? .command : .listening)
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
        model.stateText = status
        overlay.hide()
    }

    private func abortGeneration(status: String) {
        tailWork?.cancel()
        tailWork = nil
        generation += 1
        processingTask?.cancel()
        processingTask = nil
        recorder.cancel()
        Task { await discardFailedTake() }
        finishVisuals(generation: generation, state: .error("Cancelled"), status: status)
    }

    private func handleDurationCap() {
        tailWork?.cancel(); tailWork = nil
        guard phase == .recording || (phase == .processing && capturedGeneration == nil) else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        machine.reset()
        if phase == .recording { phase = .processing }
        model.stateText = "Reached the 20-minute limit — transcribing what was kept"
        overlay.model.hint = cancelHint
        overlay.update(.transcribing("Hit 20 min limit — transcribing…"))
        captureAndTranscribe()
    }

    private func stopAndProcess() {
        guard phase == .recording else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        phase = .processing
        model.stateText = "Catching the last words…"
        overlay.model.hint = cancelHint
        overlay.update(.transcribing("Transcribing…"))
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
        guard capturedGeneration == nil else { return }
        let audio = recorder.stop()
        capturedGeneration = generation
        let gen = generation
        guard audio.duration >= Self.minimumDuration else {
            phase = .idle
            model.stateText = "Too short — hold the shortcut while you speak"
            overlay.hide()
            return
        }
        guard audio.peak >= Self.silencePeak else {
            phase = .idle
            finishVisuals(generation: gen, state: .error("No speech detected"), status: "No speech detected — check your microphone input")
            return
        }
        phase = .processing
        let settings = model.settings
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        let isCommand = commandMode
        let context = self.context
        var selection = commandSelection
        Task { await self.discardFailedTake() }
        let transcribeMessage: String
        if audio.hitDurationCap {
            transcribeMessage = "Hit 20 min limit — transcribing…"
            model.stateText = "Reached the 20-minute limit — transcribing what was kept"
        } else {
            transcribeMessage = provider == .appleOnDevice ? "Transcribing on device…" : "Transcribing…"
            model.stateText = transcribeMessage
        }
        overlay.model.hint = cancelHint
        overlay.update(.transcribing(transcribeMessage))

        processingTask = Task { [weak self] in
            guard let self else { return }
            if isCommand, selection == nil {
                selection = await self.inserter.copySelection()
            }
            await self.process(audio: audio, settings: settings, provider: provider, apiKey: apiKey, context: context, isCommand: isCommand, selection: selection, generation: gen)
        }
    }

    private func process(audio: RecordedAudio, settings: AppSettings, provider: AIProvider, apiKey: String?, context: AppContext?, isCommand: Bool, selection: String?, generation gen: Int) async {
        guard stillCurrent(gen) else { return }
        let client: OpenAICompatibleClient? = {
            guard let apiKey, let base = ProviderCatalog.baseURL(for: provider) else { return nil }
            return OpenAICompatibleClient(baseURL: base, apiKey: apiKey)
        }()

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
                    guard stillCurrent(gen) else { return }
                    logger.error("Cloud transcription failed: \(error.localizedDescription, privacy: .public)")
                    guard settings.appleSpeechFallback, AppleSpeechTranscriber.isAuthorized else { throw error }
                    update(.transcribing("Cloud failed — transcribing on device…"), generation: gen)
                    raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                    engineParts.append("Apple on-device (cloud failed)")
                }
            } else {
                raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                engineParts.append("Apple on-device")
            }
        } catch {
            guard stillCurrent(gen) else { return }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            await keepFailedTake(audio.wav)
            finishVisuals(generation: gen, state: .error("Transcription failed — Retry"), status: "Transcription failed: \(error.localizedDescription). Retry keeps this recording once.")
            return
        }
        guard stillCurrent(gen) else { return }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            await keepFailedTake(audio.wav)
            finishVisuals(generation: gen, state: .error("No speech recognized — Retry"), status: "No speech recognized. Retry keeps this recording once.")
            return
        }

        let chat: CleanupEngine.Chat? = client.map { client in
            let model = settings.cleanupModel(for: provider)
            return { messages in try await client.chat(model: model, messages: messages, timeout: 20) }
        }

        if isCommand {
            guard let selection, !selection.isEmpty else {
                await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: "No text was selected, so it was inserted as dictation.", generation: gen)
                return
            }
            guard let chat else {
                finishVisuals(generation: gen, state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            update(.refining, generation: gen)
            do {
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: context, chat: chat)
                guard stillCurrent(gen) else { return }
                engineParts.append(settings.cleanupModel(for: provider))
                await deliver(text: output, raw: raw, settings: settings, context: context, mode: "command", engine: engineParts.joined(separator: " → "), note: nil, generation: gen)
            } catch {
                guard stillCurrent(gen) else { return }
                finishVisuals(generation: gen, state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: audio.hitDurationCap ? "Stopped at the 20-minute limit." : nil, generation: gen)
    }

    private func finishDictation(raw: String, settings: AppSettings, provider: AIProvider, chat: CleanupEngine.Chat?, context: AppContext?, engineParts: [String], note: String?, generation gen: Int) async {
        guard stillCurrent(gen) else { return }
        var parts = engineParts
        if settings.cleanupLevel != .none, chat != nil { update(.refining, generation: gen) }
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: context, chat: chat, timeout: 8)
        guard stillCurrent(gen) else { return }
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
            let fallback = "AI cleanup skipped (\(reason)); used local cleanup."
            finalNote = finalNote.map { "\($0) \(fallback)" } ?? fallback
        }
        await deliver(text: outcome.text, raw: raw, settings: settings, context: context, mode: "dictation", engine: parts.joined(separator: " → "), note: finalNote, generation: gen)
    }

    private func deliver(text: String, raw: String, settings: AppSettings, context: AppContext?, mode: String, engine: String, note: String?, generation gen: Int) async {
        guard stillCurrent(gen) else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishVisuals(generation: gen, state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }
        update(.inserting, generation: gen)
        let outcome = await inserter.insert(text, autoPaste: settings.automaticPaste, restoreClipboard: settings.restoreClipboard, targetPID: targetPID)
        guard stillCurrent(gen) else { return }
        switch outcome {
        case .skipped:
            return
        case .pasted, .copiedOnly:
            UserDefaults.standard.set(text, forKey: SessionDefaults.lastTranscriptKey)
            Task { await model.appendHistory(raw: raw, cleaned: text, appName: context?.appName, mode: mode, engine: engine) }
            await discardFailedTake()
            if settings.soundEnabled { NSSound(named: "Pop")?.play() }
        }
        switch outcome {
        case .pasted:
            let base = mode == "command" ? "Replaced selection" : "Inserted text"
            finishVisuals(generation: gen, state: .success(mode == "command" ? "Edited" : "Inserted"), status: note.map { "\(base). \($0)" } ?? base, delay: 0.6)
        case .copiedOnly(let message):
            finishVisuals(generation: gen, state: .error("Copied — press ⌘V"), status: message, delay: 2.5)
            if !SystemPermission.canPostEvents { model.permissionWarning = message }
        case .skipped:
            break
        }
    }

    private func stillCurrent(_ gen: Int) -> Bool {
        gen == generation && !Task.isCancelled
    }

    private func update(_ state: OverlayState, generation gen: Int) {
        guard stillCurrent(gen), phase == .processing else { return }
        overlay.update(state)
    }

    private func finishVisuals(generation gen: Int, state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        guard gen == generation else { return }
        phase = .idle
        processingTask = nil
        model.stateText = status
        overlay.update(state)
        overlay.hide(after: delay)
    }

    private func keepFailedTake(_ wav: Data) async {
        guard !wav.isEmpty else { return }
        do {
            try await failedTakes.save(wav)
            setFailedTakeAvailable(true)
        } catch {
            logger.error("Could not keep failed recording: \(error.localizedDescription, privacy: .public)")
            setFailedTakeAvailable(false)
        }
    }

    private func discardFailedTake() async {
        await failedTakes.delete()
        setFailedTakeAvailable(false)
    }

    private func refreshFailedTakeAvailability() async {
        setFailedTakeAvailable(await failedTakes.exists())
    }

    private func setFailedTakeAvailable(_ value: Bool) {
        model.failedTakeAvailable = value
        onPhaseChange?(phase)
    }

    private func shortMessage(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(57)) + "…" : text
    }
}
