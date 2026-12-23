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

    /// The phase lives on the model, so Home, the menu bar and the overlay can never disagree.
    private(set) var phase: DictationPhase {
        get { model.phase }
        set {
            guard newValue != model.phase else { return }
            model.phase = newValue
            onPhaseChange?(newValue)
        }
    }
    /// Each take gets a token; work holding an older token belongs to a cancelled or replaced take.
    private var gate = GenerationGate()
    private var context: AppContext?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?
    private var tailWork: DispatchWorkItem?
    /// Audio that has not produced a transcript yet (kept so quitting mid-transcription does not lose it).
    private var untranscribed: (audio: RecordedAudio, mode: String, appName: String?)?
    /// True while the take being processed is the kept recording of an earlier failure.
    private var retrying = false
    /// Set when the take was cut off at the recording limit, so the result says so.
    private var limitNotice: String?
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

    init(model: AppModel) {
        self.model = model
        recorder.onLevel = { [weak self] level in
            MainActor.assumeIsolated { self?.overlay.push(level: level) }
        }
        recorder.onCapReached = { [weak self] in
            MainActor.assumeIsolated { self?.recordingReachedLimit() }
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

    /// The microphone is open and the user has not asked to stop yet.
    private var isCapturing: Bool { phase == .listening && tailWork == nil }
    /// The user asked to stop (the tail is still being recorded) or the take is being processed.
    private var isFinishing: Bool { tailWork != nil || phase.isProcessing }

    private func isLive(_ token: Int) -> Bool { gate.isCurrent(token) && !Task.isCancelled }

    // MARK: Shortcut events

    func triggerDown(commandModifierHeld: Bool) {
        guard !isFinishing else { return }
        machine.mode = model.settings.shortcutMode
        perform(machine.press(at: now), commandModifierHeld: commandModifierHeld)
    }

    func triggerUp() {
        perform(machine.release(at: now))
    }

    func escape() {
        if isFinishing {
            cancelProcessing()
            // Cancelling a retry gives up on the kept recording too.
            if retrying { model.discardFailedAudio() }
            finishVisuals(state: .error("Cancelled"), status: "Cancelled")
            return
        }
        perform(machine.escape())
    }

    /// Stops everything belonging to the current take. Nothing it was working on may insert afterwards.
    private func cancelProcessing() {
        tailWork?.cancel()
        tailWork = nil
        gate.invalidate()
        processingTask?.cancel()
        processingTask = nil
        recorder.cancel()
    }

    func otherKeyPressed() {
        guard isCapturing else { return }
        perform(machine.otherKeyPressed())
    }

    func commandModifierChanged(_ held: Bool) {
        guard isCapturing, held, model.settings.commandModeEnabled, !commandMode else { return }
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
            if phase == .listening {
                overlay.update(.locked)
                model.stateText = "Hands-free — press the hands-free shortcut again to finish, \(cancelShortcut) to cancel"
            }
        case .listening:
            guard isCapturing else { return }
            machine.reset()
            stopAndProcess()
        case .transcribing, .refining, .inserting:
            break
        }
    }

    // MARK: Menu / dashboard

    func toggleFromUI() {
        switch phase {
        case .idle:
            machine.startedExternally()
            startRecording(command: false)
            if phase == .listening { overlay.update(.locked) }
        case .listening:
            guard isCapturing else { return }
            machine.reset()
            stopAndProcess()
        case .transcribing, .refining, .inserting:
            break
        }
    }

    func cancelFromUI() {
        if isFinishing { escape(); return }
        machine.reset()
        cancelRecording(status: "Dictation cancelled")
    }

    func resetShortcutState() {
        guard phase == .idle else { return }
        machine.reset()
    }

    /// Called when the app quits. A recording that has not been transcribed yet is kept for Retry
    /// instead of being thrown away; a kept recording is left where it is.
    func shutdown() {
        if let pending = untranscribed, !retrying {
            model.keepFailedAudio(wav: pending.audio.wav, info: FailedAudioInfo(
                duration: pending.audio.duration, mode: pending.mode,
                reason: "OpenFlow quit before the transcription finished.", appName: pending.appName
            ))
        }
        cancelProcessing()
        machine.reset()
        phase = .idle
    }

    func pasteLastTranscript() {
        guard phase == .idle, tailWork == nil, let text = model.lastTranscript, !text.isEmpty else { return }
        let restore = model.settings.restoreClipboard
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.inserter.insert(text, autoPaste: true, restoreClipboard: restore)
            if case .copiedOnly(let reason) = outcome { self.model.stateText = reason.message }
        }
    }

    // MARK: State machine actions

    private var cancelShortcut: String { ShortcutText.cancel(model.settings) }

    private func perform(_ action: HotkeyAction, commandModifierHeld: Bool = false) {
        switch action {
        case .none:
            break
        case .start:
            startRecording(command: commandModifierHeld)
        case .stop:
            stopAndProcess()
        case .cancel:
            cancelRecording(status: isCapturing ? "Hold the shortcut to talk, or double-tap it for hands-free" : "Dictation cancelled", quiet: true)
        case .lock:
            overlay.update(.locked)
            model.stateText = "Hands-free — press the shortcut again to finish, \(cancelShortcut) to cancel"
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
        guard phase == .idle, tailWork == nil else { return }
        if SystemPermission.microphoneUndetermined {
            machine.reset()
            SystemPermission.requestMicrophone { _ in
                Task { @MainActor in self.model.refreshPermissions() }
            }
            model.stateText = "Allow microphone access, then try again"
            return
        }
        let settings = model.settings
        rememberTarget()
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
        _ = gate.begin()
        retrying = false
        phase = .listening
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        overlay.model.cancelShortcut = cancelShortcut
        overlay.startClock()
        overlay.show(commandMode ? .command : .listening)
        // Delay the start sound so quick accidental taps stay silent.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.playStartSoundIfNeeded() }
        }
        feedbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func rememberTarget() {
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetPID = front.processIdentifier
            lastExternalPID = front.processIdentifier
        } else {
            targetPID = lastExternalPID
        }
    }

    private func playStartSoundIfNeeded() {
        guard feedbackWork != nil, phase == .listening else { return }
        feedbackWork = nil
        if model.settings.soundEnabled { NSSound(named: "Tink")?.play() }
    }

    private func cancelRecording(status: String, quiet: Bool = false) {
        guard isCapturing else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        gate.invalidate()
        recorder.cancel()
        phase = .idle
        model.stateText = status
        overlay.hide()
    }

    /// The user asked to stop. The microphone stays open for a short tail, so the phase is still
    /// "listening" until the audio is actually captured.
    private func stopAndProcess() {
        guard isCapturing else { return }
        feedbackWork?.cancel(); feedbackWork = nil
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

    /// The recorder hit the 20-minute cap and stopped keeping audio: transcribe what was kept.
    private func recordingReachedLimit() {
        guard phase == .listening else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        tailWork?.cancel(); tailWork = nil
        machine.reset()
        if model.settings.soundEnabled { NSSound(named: "Funk")?.play() }
        captureAndTranscribe()
    }

    private func captureAndTranscribe() {
        let audio = recorder.stop()
        overlay.freezeClock(at: audio.duration)
        guard audio.duration >= Self.minimumDuration else {
            phase = .idle
            model.stateText = "Too short — hold the shortcut while you speak"
            overlay.hide()
            return
        }
        guard audio.peak >= Self.silencePeak else {
            finishVisuals(state: .error("No speech detected"), status: "No speech detected — check your microphone input")
            return
        }
        // A newer take replaces the recording kept from an earlier failure.
        model.discardFailedAudio()
        let limit = ElapsedTime.string(RecordingLimit.maxDuration)
        let note = audio.hitCap ? "Recording stopped at the \(limit) limit; everything up to that point was transcribed." : nil
        limitNotice = audio.hitCap ? "stopped at the \(limit) limit" : nil
        let isCommand = commandMode
        let context = self.context
        let selection = commandSelection
        let token = gate.current
        beginProcessing(audio: audio, isCommand: isCommand, token: token, note: note,
                        status: audio.hitCap ? "Reached the \(limit) limit — transcribing what was recorded…" : "Transcribing…",
                        detail: audio.hitCap ? "\(limit) limit reached — transcribing…" : nil) { _ in
            (context, selection)
        }
    }

    /// Transcribes the recording kept after a failure again.
    func retryFailedAudio() {
        guard phase == .idle, tailWork == nil, let kept = model.loadFailedAudio() else { return }
        let settings = model.settings
        let token = gate.begin()
        rememberTarget()
        let isCommand = kept.info.mode == "command" && settings.commandModeEnabled
        commandMode = isCommand
        retrying = true
        overlay.model.cancelShortcut = cancelShortcut
        overlay.freezeClock(at: kept.info.duration)
        let audio = RecordedAudio(wav: kept.wav, duration: kept.info.duration, peak: 1)
        let target = targetPID
        beginProcessing(audio: audio, isCommand: isCommand, token: token, note: nil, status: "Retrying the kept recording…", detail: nil) { controller in
            // Retry may be clicked inside OpenFlow, so bring the destination forward before reading it.
            if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target,
               let app = NSRunningApplication(processIdentifier: target) {
                NSApp.yieldActivation(to: app)
                app.activate()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard controller.isLive(token) else { return (nil, nil) }
            let wantsSelection = isCommand || (settings.contextAwareness && settings.useSelectedTextAsContext)
            let context = settings.contextAwareness || isCommand ? FrontmostContext.capture(includeSelection: wantsSelection) : nil
            return (context, isCommand ? context?.selectedText : nil)
        }
    }

    /// Discards the kept recording at the user's request (also stops a retry that is running).
    func discardFailedAudio() {
        if retrying, isFinishing { escape(); return }
        model.discardFailedAudio()
    }

    private func beginProcessing(
        audio: RecordedAudio, isCommand: Bool, token: Int, note: String?, status: String, detail: String?,
        destination: @escaping @MainActor (DictationController) async -> (AppContext?, String?)
    ) {
        let settings = model.settings
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        untranscribed = (audio, isCommand ? "command" : "dictation", context?.appName)
        phase = .transcribing
        overlay.show(.working(.transcribing, detail: detail ?? (provider == .appleOnDevice ? "Transcribing on device…" : nil)))
        model.stateText = status

        processingTask = Task { [weak self] in
            guard let self else { return }
            let destination = await destination(self)
            let context = destination.0
            var selection = destination.1
            guard self.isLive(token) else { return }
            if isCommand, selection == nil {
                selection = await self.inserter.copySelection()
                guard self.isLive(token) else { return }
            }
            await self.process(audio: audio, settings: settings, provider: provider, apiKey: apiKey, context: context,
                               isCommand: isCommand, selection: selection, token: token, note: note)
        }
    }

    private func process(
        audio: RecordedAudio, settings: AppSettings, provider: AIProvider, apiKey: String?, context: AppContext?,
        isCommand: Bool, selection: String?, token: Int, note: String?
    ) async {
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
                    guard isLive(token) else { return }
                    logger.error("Cloud transcription failed: \(error.localizedDescription, privacy: .public)")
                    guard settings.appleSpeechFallback, AppleSpeechTranscriber.isAuthorized else { throw error }
                    update(.working(.transcribing, detail: "Cloud failed — transcribing on device…"))
                    raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                    engineParts.append("Apple on-device (cloud failed)")
                }
            } else {
                raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                engineParts.append("Apple on-device")
            }
        } catch {
            guard isLive(token) else { return }
            if case AppleSpeechTranscriber.AppleSpeechError.noSpeech = error {
                finishVisuals(state: .error("No speech recognized"), status: "No speech recognized")
                return
            }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            transcriptionFailed(audio: audio, isCommand: isCommand, context: context, error: error)
            return
        }
        guard isLive(token) else { return }
        untranscribed = nil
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
                await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts,
                                      note: join(note, "No text was selected, so it was inserted as dictation."), token: token)
                return
            }
            guard let chat else {
                finishVisuals(state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            phase = .refining
            update(.working(.refining, detail: "Applying “\(String(raw.prefix(40)))”…"))
            do {
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: context, chat: chat)
                guard isLive(token) else { return }
                engineParts.append(settings.cleanupModel(for: provider))
                await deliver(text: output, raw: raw, settings: settings, context: context, mode: "command",
                              engine: engineParts.joined(separator: " → "), note: note, token: token)
            } catch {
                guard isLive(token) else { return }
                finishVisuals(state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        // 2b. Dictation cleanup.
        await finishDictation(raw: raw, settings: settings, provider: provider, chat: chat, context: context, engineParts: engineParts, note: note, token: token)
    }

    /// Keeps the audio of a failed transcription (one recording at most) and offers Retry.
    private func transcriptionFailed(audio: RecordedAudio, isCommand: Bool, context: AppContext?, error: Error) {
        let reason = error.localizedDescription
        // A failed retry leaves the kept recording in place; a first failure stores it.
        let kept = retrying ? model.failedAudio != nil : model.keepFailedAudio(wav: audio.wav, info: FailedAudioInfo(
            duration: audio.duration, mode: isCommand ? "command" : "dictation", reason: reason, appName: context?.appName
        ))
        if kept {
            finishVisuals(state: .error("Transcription failed — audio kept, Retry in menu"),
                          status: "Transcription failed: \(reason) Your recording is kept on this Mac — use Retry here or in the menu bar.", delay: 3.5)
        } else {
            finishVisuals(state: .error("Transcription failed"), status: "Transcription failed: \(reason) The recording could not be saved for a retry.", delay: 3.5)
        }
    }

    private func finishDictation(
        raw: String, settings: AppSettings, provider: AIProvider, chat: CleanupEngine.Chat?, context: AppContext?,
        engineParts: [String], note: String?, token: Int
    ) async {
        var parts = engineParts
        if settings.cleanupLevel != .none, chat != nil {
            phase = .refining
            update(.working(.refining))
        }
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: context, chat: chat, timeout: 8)
        guard isLive(token) else { return }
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
            finalNote = join(note, "AI cleanup skipped (\(reason)); used local cleanup.")
        }
        await deliver(text: outcome.text, raw: raw, settings: settings, context: context, mode: "dictation",
                      engine: parts.joined(separator: " → "), note: finalNote, token: token)
    }

    private func deliver(text: String, raw: String, settings: AppSettings, context: AppContext?, mode: String, engine: String, note: String?, token: Int) async {
        guard isLive(token) else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishVisuals(state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }
        phase = .inserting
        update(.working(.inserting))
        // The outcome is only known after the attempt, so nothing is shown or played before it.
        let outcome = await inserter.insert(
            text, autoPaste: settings.automaticPaste, restoreClipboard: settings.restoreClipboard, targetPID: targetPID,
            isCancelled: { [weak self] in !(self?.isLive(token) ?? false) }
        )
        if outcome == .cancelled { return }
        model.rememberLastTranscript(text)
        Task { await model.appendHistory(raw: raw, cleaned: text, appName: context?.appName, mode: mode, engine: engine) }
        // The words are safe now, so the recording kept for a retry is no longer needed.
        if retrying { model.discardFailedAudio() }
        switch outcome {
        case .inserted(let route):
            if settings.soundEnabled { NSSound(named: "Pop")?.play() }
            var base = mode == "command" ? "Replaced the selection" : (route == .accessibility ? "Inserted the text" : "Pasted the text")
            if route == .pasteShortcut, !settings.restoreClipboard { base += " (it is also on the clipboard)" }
            let headline = mode == "command" ? "Edited" : "Inserted"
            let notice = limitNotice
            finishVisuals(state: .success(notice.map { "\(headline) · \($0)" } ?? headline), status: join(base + ".", note) ?? base, delay: notice == nil ? 0.6 : 3.5)
        case .copiedOnly(.autoPasteOff):
            if settings.soundEnabled { NSSound(named: "Pop")?.play() }
            finishVisuals(state: .success("Copied — press ⌘V"), status: join(InsertionSkipReason.autoPasteOff.message, note) ?? "", delay: 1.5)
        case .copiedOnly(let reason):
            finishVisuals(state: .error("Not pasted — copied, press ⌘V"), status: join(reason.message, note) ?? reason.message, delay: 2.5)
            if reason == .missingPermission { model.permissionWarning = reason.message }
        case .cancelled:
            break
        }
    }

    private func join(_ first: String?, _ second: String?) -> String? {
        let parts = [first, second].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private func update(_ state: OverlayState) {
        guard phase.isProcessing else { return }
        overlay.update(state)
    }

    private func finishVisuals(state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        processingTask = nil
        untranscribed = nil
        retrying = false
        limitNotice = nil
        phase = .idle
        model.stateText = status
        overlay.update(state)
        overlay.hide(after: delay)
    }

    private func shortMessage(_ text: String) -> String {
        text.count > 60 ? String(text.prefix(57)) + "…" : text
    }
}
