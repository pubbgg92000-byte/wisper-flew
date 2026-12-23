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
    private let logger = Logger(subsystem: "dev.openflow.mac", category: "dictation")
    private var machine = HotkeyStateMachine()
    private var generations = DictationGenerationTracker()

    private(set) var phase: DictationPhase = .idle {
        didSet {
            model.phase = phase
            onPhaseChange?(phase)
        }
    }
    private var context: AppContext?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?
    private var tailWork: DispatchWorkItem?
    /// App the user was typing in. OpenFlow itself is never the paste target.
    private var targetPID: pid_t?
    private(set) var lastExternalPID: pid_t?
    private var activationObserver: NSObjectProtocol?

    var onPhaseChange: ((DictationPhase) -> Void)?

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
        recorder.onLimitReached = { [weak self] in
            MainActor.assumeIsolated { self?.handleRecordingLimitReached() }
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
        guard !phase.isProcessing, tailWork == nil else { return }
        machine.mode = model.settings.shortcutMode
        perform(machine.press(at: now), commandModifierHeld: commandModifierHeld)
    }

    func triggerUp() {
        perform(machine.release(at: now))
    }

    func escape() {
        if tailWork != nil || phase.isProcessing {
            abortActiveGeneration(status: "Cancelled", showCancelledOverlay: true)
            return
        }
        if phase.isListening {
            _ = machine.escape()
            cancelRecording(status: "Dictation cancelled")
            return
        }
        if model.hasFailedAudio {
            discardFailedAudio()
        }
    }

    func otherKeyPressed() {
        guard phase.isListening, tailWork == nil else { return }
        perform(machine.otherKeyPressed())
    }

    func commandModifierChanged(_ held: Bool) {
        guard phase.isListening, tailWork == nil, held, model.settings.commandModeEnabled, !commandMode else { return }
        commandMode = true
        let mode: ListeningMode = machine.isLocked ? .handsFree : .command
        phase = .listening(mode)
        overlay.update(.listening(mode))
        model.stateText = "Command mode — say how to change the selected text"
    }

    /// Dedicated hands-free shortcut: start locked, or finish if already recording.
    func handsFreeToggle() {
        switch phase {
        case .idle:
            guard tailWork == nil else { return }
            machine.mode = model.settings.shortcutMode
            machine.startedExternally()
            startRecording(command: false, initialMode: .handsFree)
            if phase.isListening {
                let cancel = ShortcutText.cancel(model.settings)
                model.stateText = "Hands-free — press the hands-free shortcut again to finish, \(cancel) to cancel"
            }
        case .listening:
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
            guard tailWork == nil else { return }
            machine.startedExternally()
            startRecording(command: false, initialMode: .handsFree)
        case .listening:
            machine.reset()
            stopAndProcess()
        case .processing:
            break
        }
    }

    func cancelFromUI() {
        if tailWork != nil || phase.isProcessing {
            abortActiveGeneration(status: "Dictation cancelled", showCancelledOverlay: true)
            return
        }
        if phase.isListening {
            machine.reset()
            cancelRecording(status: "Dictation cancelled")
            return
        }
        if model.hasFailedAudio {
            discardFailedAudio()
        }
    }

    func discardFailedAudio() {
        model.clearFailedAudio()
        if phase == .idle {
            model.stateText = "Discarded saved recording"
        }
    }

    /// Retries transcription of the single recoverable WAV under Application Support.
    func retryFailedAudio() {
        guard phase == .idle, tailWork == nil else { return }
        guard let wav = model.loadFailedAudio() else {
            model.clearFailedAudio()
            model.stateText = "No saved recording available to retry"
            return
        }
        let settings = model.settings
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetPID = front.processIdentifier
            lastExternalPID = front.processIdentifier
        } else {
            targetPID = lastExternalPID
        }
        let generation = generations.begin()
        let audio = RecordedAudio(
            wav: wav,
            duration: WAVEncoder.duration(wavData: wav),
            peak: 1.0,
            didReachLimit: false
        )
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        let context = settings.contextAwareness ? FrontmostContext.capture(includeSelection: settings.useSelectedTextAsContext) : nil
        let cancelLabel = ShortcutText.cancel(settings)

        phase = .processing(.transcribing)
        overlay.model.cancelShortcut = cancelLabel
        overlay.freezeTimer(at: audio.duration)
        overlay.show(.transcribing(provider == .appleOnDevice ? "Transcribing on device…" : "Transcribing…"), cancelShortcut: cancelLabel)
        model.stateText = "Retrying transcription…"

        processingTask = Task { [weak self] in
            guard let self else { return }
            await self.process(
                generation: generation,
                audio: audio,
                settings: settings,
                provider: provider,
                apiKey: apiKey,
                context: context,
                isCommand: false,
                selection: nil
            )
        }
    }

    func pasteLastTranscript() async {
        guard let value = UserDefaults.standard.string(forKey: HistoryStore.lastTranscriptKey), !value.isEmpty else { return }
        let outcome = await inserter.insert(
            value,
            autoPaste: true,
            restoreClipboard: model.settings.restoreClipboard,
            targetPID: lastExternalPID
        )
        switch outcome {
        case .pasted:
            model.stateText = "Pasted last transcript"
        case .copiedOnly(let message):
            model.stateText = message
        case .cancelled:
            break
        }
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
            cancelRecording(status: phase.isListening ? "Hold the shortcut to talk, or double-tap it for hands-free" : "Dictation cancelled", quiet: true)
        case .lock:
            phase = .listening(.handsFree)
            overlay.update(.listening(.handsFree))
            let cancel = ShortcutText.cancel(model.settings)
            model.stateText = "Hands-free — press the shortcut again to finish, \(cancel) to cancel"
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

    private func startRecording(command: Bool, initialMode: ListeningMode? = nil) {
        guard phase == .idle, tailWork == nil else { return }
        if SystemPermission.microphoneUndetermined {
            machine.reset()
            SystemPermission.requestMicrophone { _ in
                Task { @MainActor in self.model.refreshPermissions() }
            }
            model.stateText = "Allow microphone access, then try again"
            return
        }
        // A newer take replaces/deletes any previously retained failed WAV.
        model.clearFailedAudio()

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
        _ = generations.begin()
        let listeningMode: ListeningMode = commandMode ? .command : (initialMode ?? .hold)
        phase = .listening(listeningMode)
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        overlay.showListening(listeningMode, cancelShortcut: ShortcutText.cancel(settings))

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.playStartSoundIfNeeded() }
        }
        feedbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func playStartSoundIfNeeded() {
        guard feedbackWork != nil, phase.isListening else { return }
        feedbackWork = nil
        if model.settings.soundEnabled { NSSound(named: "Tink")?.play() }
    }

    private func abortActiveGeneration(status: String, showCancelledOverlay: Bool) {
        generations.cancelCurrent()
        feedbackWork?.cancel(); feedbackWork = nil
        tailWork?.cancel(); tailWork = nil
        processingTask?.cancel(); processingTask = nil
        recorder.cancel()
        model.clearFailedAudio()
        if showCancelledOverlay {
            finishVisuals(state: .error("Cancelled"), status: status)
        } else {
            phase = .idle
            model.stateText = status
            overlay.hide()
        }
    }

    private func cancelRecording(status: String, quiet: Bool = false) {
        guard phase.isListening else { return }
        generations.cancelCurrent()
        feedbackWork?.cancel(); feedbackWork = nil
        tailWork?.cancel(); tailWork = nil
        recorder.cancel()
        model.clearFailedAudio()
        phase = .idle
        model.stateText = status
        overlay.hide()
    }

    private func stopAndProcess() {
        guard phase.isListening, tailWork == nil else { return }
        guard let generation = generations.activeID else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generations.isActive(generation) else { return }
                self.tailWork = nil
                self.captureAndTranscribe(generation: generation, reachedCap: false)
            }
        }
        tailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTail, execute: work)
    }

    private func handleRecordingLimitReached() {
        guard phase.isListening, let generation = generations.activeID else { return }
        machine.reset()
        feedbackWork?.cancel(); feedbackWork = nil
        tailWork?.cancel(); tailWork = nil
        captureAndTranscribe(generation: generation, reachedCap: true)
    }

    private func captureAndTranscribe(generation: UInt64, reachedCap: Bool) {
        guard generations.isActive(generation) else {
            recorder.cancel()
            return
        }
        let audio = recorder.stop()
        let hitLimit = reachedCap || audio.didReachLimit
        overlay.freezeTimer(at: audio.duration)

        guard audio.duration >= Self.minimumDuration else {
            generations.complete(generation)
            phase = .idle
            model.stateText = "Too short — hold the shortcut while you speak"
            overlay.hide()
            return
        }
        guard audio.peak >= Self.silencePeak else {
            generations.complete(generation)
            finishVisuals(state: .error("No speech detected"), status: "No speech detected — check your microphone input")
            return
        }

        phase = .processing(.transcribing)
        let settings = model.settings
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        let isCommand = commandMode
        let context = self.context
        var selection = commandSelection
        let transcribingLabel: String = {
            if hitLimit {
                return "20m limit reached · Transcribing…"
            }
            return provider == .appleOnDevice ? "Transcribing on device…" : "Transcribing…"
        }()
        overlay.update(.transcribing(transcribingLabel))
        model.stateText = hitLimit
            ? "20-minute recording limit reached — transcribing recorded audio…"
            : "Transcribing…"

        processingTask = Task { [weak self] in
            guard let self, self.generations.isActive(generation), !Task.isCancelled else { return }
            if isCommand, selection == nil {
                selection = await self.inserter.copySelection(targetPID: self.targetPID)
            }
            guard self.generations.isActive(generation), !Task.isCancelled else { return }
            await self.process(
                generation: generation,
                audio: audio,
                settings: settings,
                provider: provider,
                apiKey: apiKey,
                context: context,
                isCommand: isCommand,
                selection: selection
            )
        }
    }

    private func process(
        generation: UInt64,
        audio: RecordedAudio,
        settings: AppSettings,
        provider: AIProvider,
        apiKey: String?,
        context: AppContext?,
        isCommand: Bool,
        selection: String?
    ) async {
        guard generations.isActive(generation), !Task.isCancelled else { return }
        let capNote = audio.didReachLimit ? "20-minute recording limit reached; transcribed the first 20 minutes." : nil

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
                    guard generations.isActive(generation), !Task.isCancelled else { return }
                    logger.error("Cloud transcription failed: \(error.localizedDescription, privacy: .public)")
                    guard settings.appleSpeechFallback, AppleSpeechTranscriber.isAuthorized else { throw error }
                    updateOverlayIfActive(generation: generation, state: .transcribing("Cloud failed · Transcribing on device…"))
                    model.stateText = "Cloud failed — transcribing on device…"
                    raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                    engineParts.append("Apple on-device (cloud failed)")
                }
            } else {
                raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                engineParts.append("Apple on-device")
            }
        } catch {
            guard generations.isActive(generation), !Task.isCancelled else { return }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            let savedForRetry = model.saveFailedAudio(audio.wav)
            let retrySuffix = savedForRetry ? " Audio saved — use Retry in OpenFlow to try again." : ""
            let capPrefix = capNote.map { "\($0) " } ?? ""
            generations.complete(generation)
            finishVisuals(
                state: .error("Transcription failed"),
                status: "\(capPrefix)Transcription failed: \(error.localizedDescription).\(retrySuffix)",
                delay: 2.5
            )
            return
        }

        guard generations.isActive(generation), !Task.isCancelled else { return }
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            let savedForRetry = model.saveFailedAudio(audio.wav)
            let retrySuffix = savedForRetry ? " Audio saved — use Retry in OpenFlow to try again." : ""
            generations.complete(generation)
            finishVisuals(state: .error("No speech recognized"), status: "No speech recognized.\(retrySuffix)")
            return
        }

        let chat: CleanupEngine.Chat? = client.map { client in
            let model = settings.cleanupModel(for: provider)
            return { messages in try await client.chat(model: model, messages: messages, timeout: 20) }
        }

        // 2a. Command mode: rewrite the selection.
        if isCommand {
            guard let selection, !selection.isEmpty else {
                let combinedNote = [capNote, "No text was selected, so it was inserted as dictation."].compactMap { $0 }.joined(separator: " ")
                await finishDictation(
                    generation: generation,
                    raw: raw,
                    settings: settings,
                    provider: provider,
                    chat: chat,
                    context: context,
                    engineParts: engineParts,
                    note: combinedNote
                )
                return
            }
            guard let chat else {
                model.clearFailedAudio()
                generations.complete(generation)
                finishVisuals(state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            phase = .processing(.refining)
            updateOverlayIfActive(generation: generation, state: .refining("Refining selection…"))
            model.stateText = "Refining selection…"
            do {
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: context, chat: chat)
                guard generations.isActive(generation), !Task.isCancelled else { return }
                engineParts.append(settings.cleanupModel(for: provider))
                await deliver(
                    generation: generation,
                    text: output,
                    raw: raw,
                    settings: settings,
                    context: context,
                    mode: "command",
                    engine: engineParts.joined(separator: " → "),
                    note: capNote
                )
            } catch {
                guard generations.isActive(generation), !Task.isCancelled else { return }
                model.clearFailedAudio()
                generations.complete(generation)
                finishVisuals(state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        // 2b. Dictation cleanup.
        await finishDictation(
            generation: generation,
            raw: raw,
            settings: settings,
            provider: provider,
            chat: chat,
            context: context,
            engineParts: engineParts,
            note: capNote
        )
    }

    private func finishDictation(
        generation: UInt64,
        raw: String,
        settings: AppSettings,
        provider: AIProvider,
        chat: CleanupEngine.Chat?,
        context: AppContext?,
        engineParts: [String],
        note: String?
    ) async {
        guard generations.isActive(generation), !Task.isCancelled else { return }
        var parts = engineParts
        if settings.cleanupLevel != .none {
            phase = .processing(.refining)
            updateOverlayIfActive(generation: generation, state: .refining("Refining…"))
            model.stateText = "Refining…"
        }
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: context, chat: chat, timeout: 8)
        guard generations.isActive(generation), !Task.isCancelled else { return }
        if outcome.usedAI {
            parts.append(settings.cleanupModel(for: provider))
        } else if settings.cleanupLevel != .none {
            parts.append("local cleanup")
            if let reason = outcome.fallbackReason, chat != nil {
                logger.notice("AI cleanup fell back: \(reason, privacy: .public)")
            }
        }
        var notes: [String] = []
        if let note, !note.isEmpty { notes.append(note) }
        if !outcome.usedAI, chat != nil, let reason = outcome.fallbackReason, settings.cleanupLevel != .none {
            notes.append("AI cleanup skipped (\(reason)); used local cleanup.")
        }
        let combinedNote = notes.isEmpty ? nil : notes.joined(separator: " ")
        await deliver(
            generation: generation,
            text: outcome.text,
            raw: raw,
            settings: settings,
            context: context,
            mode: "dictation",
            engine: parts.joined(separator: " → "),
            note: combinedNote
        )
    }

    private func deliver(
        generation: UInt64,
        text: String,
        raw: String,
        settings: AppSettings,
        context: AppContext?,
        mode: String,
        engine: String,
        note: String?
    ) async {
        guard generations.isActive(generation), !Task.isCancelled else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.clearFailedAudio()
            generations.complete(generation)
            finishVisuals(state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }

        // Transcription succeeded: never retain audio after success.
        model.clearFailedAudio()

        phase = .processing(.inserting)
        updateOverlayIfActive(generation: generation, state: .inserting)
        model.stateText = "Inserting…"

        let outcome = await inserter.insert(
            text,
            autoPaste: settings.automaticPaste,
            restoreClipboard: settings.restoreClipboard,
            targetPID: targetPID,
            isCancelled: { [weak self] in
                guard let self else { return true }
                return !self.generations.isActive(generation)
            }
        )

        guard generations.isActive(generation), !Task.isCancelled else { return }
        if case .cancelled = outcome { return }

        generations.complete(generation)
        UserDefaults.standard.set(text, forKey: HistoryStore.lastTranscriptKey)
        await model.appendHistory(raw: raw, cleaned: text, appName: context?.appName, mode: mode, engine: engine)
        if settings.soundEnabled { NSSound(named: "Pop")?.play() }

        switch outcome {
        case .pasted:
            let base = mode == "command" ? "Replaced selection" : "Inserted text"
            finishVisuals(
                state: .success(mode == "command" ? "Edited" : "Inserted"),
                status: note.map { "\(base). \($0)" } ?? base,
                delay: 0.6
            )
        case .copiedOnly(let message):
            let combined = note.map { "\(message) \($0)" } ?? message
            finishVisuals(state: .error("Copied — press ⌘V"), status: combined, delay: 2.5)
            if !SystemPermission.canPostEvents && !SystemPermission.accessibilityTrusted {
                model.permissionWarning = message
            }
        case .cancelled:
            break
        }
    }

    private func updateOverlayIfActive(generation: UInt64, state: OverlayState) {
        guard generations.isActive(generation), phase.isProcessing else { return }
        overlay.update(state)
    }

    private func finishVisuals(state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        phase = .idle
        processingTask = nil
        model.stateText = status
        overlay.update(state)
        overlay.hide(after: delay)
    }

    private func shortMessage(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(57)) + "…" : text
    }
}
