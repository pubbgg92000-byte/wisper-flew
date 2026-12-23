import AppKit
import OpenFlowCore
import os

/// Orchestrates one dictation: shortcut → record → transcribe → clean up / command → insert → history.
@MainActor
final class DictationController {
    enum Phase: Equatable { case idle, recording, processing }

    /// One recording on its way to text.
    private struct Take {
        var audio: RecordedAudio
        var isCommand: Bool
        var selection: String?
        var context: AppContext?
        var targetPID: pid_t?
        var generation: Int
        /// Set when the recording stopped because it reached the length limit.
        var capNote: String?
        /// The front-app context is read in the background while the user speaks; this resolves it.
        var contextTask: Task<AppContext?, Never>?
        var basicContext: AppContext?
        var surroundingTask: Task<SurroundingText?, Never>?
    }

    /// What is needed to run a failed take again. The audio itself lives in `FailedTakeStore`.
    private struct RetryTake {
        var duration: TimeInterval
        var peak: Float
        var isCommand: Bool
        var selection: String?
        var context: AppContext?
        var targetPID: pid_t?
    }

    private let model: AppModel
    private let recorder = AudioRecorder()
    private let overlay = OverlayController()
    private let inserter = TextInserter()
    private let watcher = CorrectionWatcher()
    private let failedTakes: FailedTakeStore
    private let logger = Logger(subsystem: "dev.openflow.mac", category: "dictation")
    private var machine = HotkeyStateMachine()

    /// The single stage Home, the menu bar and the overlay agree on (also published as `model.stage`).
    private(set) var stage: DictationStage = .idle {
        didSet {
            guard stage != oldValue else { return }
            model.stage = stage
            onPhaseChange?(phase)
        }
    }
    var phase: Phase {
        switch stage {
        case .idle: .idle
        case .listening: .recording
        case .transcribing, .refining, .inserting: .processing
        }
    }

    /// The front app without anything that needs Accessibility, used when reading the rest takes too long.
    private var basicContext: AppContext?
    /// Text around the cursor, read again when the shortcut is released (the user may have typed since the press).
    private var surroundingTask: Task<SurroundingText?, Never>?
    private var timings = StageTimings()
    /// When the shortcut was released (`now` clock). Nil for retries.
    private var releasedAt: TimeInterval?
    private var lastNetworkUse: TimeInterval = -.infinity
    private var context: AppContext?
    private var commandMode = false
    private var commandSelection: String?
    private var processingTask: Task<Void, Never>?
    private var feedbackWork: DispatchWorkItem?
    private var tailWork: DispatchWorkItem?
    private var retryTake: RetryTake?
    /// Bumped whenever a dictation is cancelled or a new one starts. Late work from an older one checks it
    /// and does nothing, so a cancelled dictation can never insert text or repaint the UI.
    private var generation = 0
    /// App the user was typing in. OpenFlow itself is never the paste target.
    private var targetPID: pid_t?
    private var lastExternalPID: pid_t?
    private var activationObserver: NSObjectProtocol?

    var onPhaseChange: ((Phase) -> Void)?

    /// Longest wait for the app and cursor context once the recording is ready. It is normally there already.
    static let contextWait: TimeInterval = 0.12
    /// Recordings shorter than this are treated as accidental taps.
    static let minimumDuration: TimeInterval = 0.35
    /// Peak sample level below this is treated as silence.
    static let silencePeak: Float = 0.012

    init(model: AppModel) {
        self.model = model
        failedTakes = FailedTakeStore(directory: model.appSupportURL.appendingPathComponent("FailedTake", isDirectory: true))
        // A retained take only lives for the session that produced it.
        failedTakes.discard()
        recorder.onLevel = { [weak self] level in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let handler = self.practiceLevelHandler { handler(level) } else { self.overlay.push(level: level) }
            }
        }
        // Learn from edits the user makes to text OpenFlow inserted (see CorrectionWatcher).
        watcher.onCorrections = { [weak self] corrections in self?.model.learnCorrections(corrections) }
        recorder.onFirstAudio = { [weak self] real in
            MainActor.assumeIsolated { self?.microphoneDelivered(real: real) }
        }
        recorder.onPhonePaused = { [weak self] in
            MainActor.assumeIsolated { self?.phoneMicrophonePaused() }
        }
        recorder.onStatusChanged = { [weak self] status in
            MainActor.assumeIsolated { self?.model.microphoneStatus = status }
        }
        recorder.onCapReached = { [weak self] in
            MainActor.assumeIsolated { self?.recordingReachedCap() }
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


    /// Called once at launch: creates the overlay window and the audio engine objects without showing or recording.
    func prewarm() {
        overlay.prewarm()
        applyMicrophoneSettings()
        recorder.prewarm()
    }

    /// Applies "Keep microphone ready": opens or closes the kept-open microphone to match the setting.
    func applyMicrophoneSettings() {
        let settings = model.settings
        recorder.configure(keepReady: settings.keepMicrophoneReady, idleMinutes: settings.keepMicrophoneReadyMinutes, inputUID: settings.inputDeviceUID)
    }

    func releaseMicrophone() { recorder.releaseNow() }
    func warmUpMicrophone() { recorder.warmUp() }

    // MARK: Shortcut events

    func triggerDown(commandModifierHeld: Bool) {
        guard !stage.isBusy, !isPracticeRecording else { return }
        machine.mode = model.settings.shortcutMode
        perform(machine.press(at: now), commandModifierHeld: commandModifierHeld)
    }

    func triggerUp() {
        perform(machine.release(at: now))
    }

    func escape() {
        if tailWork != nil || stage.isBusy {
            // Invalidate everything in flight first: nothing from this dictation may insert or repaint afterwards.
            generation += 1
            tailWork?.cancel()
            tailWork = nil
            processingTask?.cancel()
            processingTask = nil
            recorder.cancel()
            contextTask?.cancel(); contextTask = nil
            discardRetry()
            finishVisuals(state: .error("Cancelled"), status: "Cancelled")
            return
        }
        perform(machine.escape())
    }

    func otherKeyPressed() {
        guard stage == .listening else { return }
        perform(machine.otherKeyPressed())
    }

    func commandModifierChanged(_ held: Bool) {
        guard stage == .listening, held, model.settings.commandModeEnabled, !commandMode else { return }
        commandMode = true
        if micReady { overlay.update(machine.isLocked ? .locked : .command) }
        model.stateText = "Command mode — say how to change the selected text"
    }

    /// Dedicated hands-free shortcut: start locked, or finish if already recording.
    func handsFreeToggle() {
        switch stage {
        case .idle:
            machine.mode = model.settings.shortcutMode
            machine.startedExternally()
            startRecording(command: false)
            if stage == .listening {
                if micReady { overlay.update(.locked) }
                model.stateText = "Hands-free — press the hands-free shortcut again to finish, Esc to cancel"
            }
        case .listening:
            machine.reset()
            stopAndProcess()
        case .transcribing, .refining, .inserting:
            break
        }
    }

    // MARK: Menu / dashboard

    func toggleFromUI() {
        switch stage {
        case .idle:
            machine.startedExternally()
            startRecording(command: false)
            if stage == .listening { overlay.update(.locked) }
        case .listening:
            machine.reset()
            stopAndProcess()
        case .transcribing, .refining, .inserting:
            break
        }
    }

    func cancelFromUI() {
        if stage.isBusy { escape(); return }
        machine.reset()
        cancelRecording(status: "Dictation cancelled")
    }

    func resetShortcutState() {
        guard stage == .idle else { return }
        machine.reset()
    }

    /// Re-run transcription on the one kept recording from a failed take.
    func retryLastTake() {
        guard stage == .idle, let retry = retryTake, let wav = failedTakes.load() else {
            discardRetry()
            return
        }
        generation += 1
        let audio = RecordedAudio(wav: wav, duration: retry.duration, peak: retry.peak)
        timings = StageTimings()
        releasedAt = nil
        let take = Take(
            audio: audio, isCommand: retry.isCommand, selection: retry.selection, context: retry.context,
            targetPID: retry.targetPID, generation: generation, capNote: nil
        )
        overlay.model.hint = cancelHint
        overlay.clearClock()
        overlay.show(.processing("Transcribing…"))
        beginProcessing(take)
    }

    func discardRetry() {
        failedTakes.discard()
        retryTake = nil
        model.retryAvailable = false
    }

    /// Inserts the last transcript again, through the same honest insertion path as a dictation.
    func pasteLastTranscript() {
        guard stage == .idle, let text = model.pasteableLastTranscript else { return }
        generation += 1
        let gen = generation
        let settings = model.settings
        stage = .inserting
        model.stateText = "Inserting…"
        overlay.model.hint = cancelHint
        overlay.clearClock()
        overlay.show(.processing("Inserting…"))
        processingTask = Task { [weak self] in
            guard let self else { return }
            // Chosen from the menu bar or the OpenFlow window: let the menu close and focus return to the text field.
            try? await Task.sleep(nanoseconds: 180_000_000)
            let outcome = await self.inserter.insert(
                text, autoPaste: true, restoreClipboard: settings.restoreClipboard, targetPID: nil,
                shouldContinue: { self.alive(gen) }
            )
            guard self.alive(gen) else { return }
            self.present(outcome, mode: "dictation", note: nil, capNote: nil, gen: gen)
        }
    }

    // MARK: Voice Setup practice recording

    private var isPracticeRecording = false
    private var practiceLevelHandler: ((Float) -> Void)?

    /// Records a single Voice Setup sentence using the existing AudioRecorder (preserving Bluetooth/iPhone ready mode).
    /// Returns false if a dictation is already active.
    func startPracticeRecording(onLevel: @escaping (Float) -> Void, onError: @escaping (String) -> Void) -> Bool {
        guard stage == .idle, !isPracticeRecording else {
            onError("Finish the current dictation first.")
            return false
        }
        if SystemPermission.microphoneUndetermined {
            SystemPermission.requestMicrophone { _ in
                Task { @MainActor in self.model.refreshPermissions() }
            }
            onError("Allow microphone access, then try again.")
            return false
        }
        isPracticeRecording = true
        practiceLevelHandler = onLevel
        recorder.start { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result {
                self.isPracticeRecording = false
                self.practiceLevelHandler = nil
                onError(error.localizedDescription)
            }
        }
        return true
    }

    func cancelPracticeRecording() {
        guard isPracticeRecording else { return }
        isPracticeRecording = false
        practiceLevelHandler = nil
        recorder.cancel()
    }

    /// Stops the practice recording, transcribes it with the user's real speech model (no cleanup), and diffs against `expected`.
    func stopPracticeRecording(
        expected: String,
        completion: @escaping (Result<(heard: String, corrections: [LearnedCorrection]), Error>) -> Void
    ) {
        guard isPracticeRecording else { return }
        isPracticeRecording = false
        practiceLevelHandler = nil
        let settings = model.settings.withLearnedVocabulary()
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        recorder.stop { [weak self] audio in
            guard let self else { return }
            Task { @MainActor in
                guard audio.duration >= Self.minimumDuration, audio.peak >= Self.silencePeak,
                      !(audio.analysis?.isEffectivelySilent ?? false) else {
                    completion(.failure(ProviderError.emptyResult))
                    return
                }
                do {
                    let heard = try await self.transcribePractice(audio: audio, settings: settings, provider: provider, apiKey: apiKey)
                    let corrections = VoiceSetupAnalyzer.extractCorrections(expected: expected, heard: heard)
                    completion(.success((heard: heard, corrections: corrections)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    private func transcribePractice(audio: RecordedAudio, settings: AppSettings, provider: AIProvider, apiKey: String?) async throws -> String {
        if let apiKey, let base = ProviderCatalog.baseURL(for: provider) {
            let client = OpenAICompatibleClient(baseURL: base, apiKey: apiKey)
            let prompt = WhisperPromptBuilder.build(style: .code, terms: settings.hintTerms, profile: settings.profile)
            var sttModel = settings.transcriptionModel(for: provider)
            let language = ProviderCatalog.whisperLanguageCode(for: settings.localeIdentifier)
            let timeout = max(30, audio.duration * 1.5 + 10)
            let result: TranscriptionResult
            do {
                result = try await client.transcribeDetailed(wav: audio.wav, model: sttModel, language: language, prompt: prompt, timeout: timeout)
            } catch ProviderError.http(let status, _) where status == 429 && sttModel == "whisper-large-v3" && provider == .groq {
                sttModel = "whisper-large-v3-turbo"
                result = try await client.transcribeDetailed(wav: audio.wav, model: sttModel, language: language, prompt: prompt, timeout: timeout)
            }
            switch HallucinationFilter.evaluate(result, analysis: audio.analysis, prompt: prompt) {
            case .keep(let kept): return kept.text
            case .discard: throw ProviderError.emptyResult
            }
        }
        return try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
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
            cancelRecording(status: stage == .listening ? "Hold the shortcut to talk, or double-tap it for hands-free" : "Dictation cancelled", quiet: true)
        case .lock:
            if micReady { overlay.update(.locked) }
            model.stateText = "Hands-free — press the shortcut again to finish, Esc to cancel"
            if feedbackWork != nil { feedbackWork?.cancel(); soundDelayElapsed() }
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

    private var cancelHint: String { "\(ShortcutText.cancel(model.settings)) to cancel" }

    private func startRecording(command: Bool) {
        guard stage == .idle else { return }
        contextTask?.cancel()
        Latency.begin("Dictation start requested")
        if SystemPermission.microphoneUndetermined {
            machine.reset()
            SystemPermission.requestMicrophone { _ in
                Task { @MainActor in self.model.refreshPermissions() }
            }
            model.stateText = "Allow microphone access, then try again"
            return
        }
        let settings = model.settings
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetPID = front.processIdentifier
            lastExternalPID = front.processIdentifier
        } else {
            targetPID = lastExternalPID
        }
        commandMode = command && settings.commandModeEnabled
        do {
            try recorder.preflight()
        } catch {
            machine.reset()
            reportStartFailure(error)
            return
        }

        // 1. Show the overlay straight away. Nothing slow runs before it: the microphone, the front-app context and
        //    the check of the previous edit all happen after it, off the main thread or one turn later.
        generation += 1
        let gen = generation
        stage = .listening
        model.isRecording = true
        model.stateText = commandMode ? "Command mode — say how to change the selected text" : "Listening…"
        // Already open and delivering sound ("Keep microphone ready")? Then it really is listening now. Otherwise the
        // pill says the microphone is still getting ready; it turns to the listening look when real sound arrives.
        micReady = recorder.isReadyNow
        coldStart = !micReady
        soundDue = false
        releasedBeforeReady = false
        overlay.model.hint = cancelHint
        overlay.beginListening(micReady ? (commandMode ? .command : .listening) : .starting)
        Latency.mark(micReady ? "Overlay shown (microphone already open)" : "Overlay shown (waiting for the microphone)")

        // 2. Start the microphone on the audio queue. Starting it can block for a long time (a Bluetooth headset
        //    switching to its microphone takes a second or more) and used to freeze the whole app while it did.
        recorder.start { [weak self] result in
            guard let self, self.generation == gen else { return }
            switch result {
            case .success(let warm): Latency.mark(warm ? "Recording began from the open microphone" : "Microphone engine started")
            case .failure(let error): self.microphoneFailedToStart(error)
            }
        }

        // 3. Read where the user is typing in the background. It is only needed once they stop talking.
        context = nil
        commandSelection = nil
        surroundingTask = nil
        releasedAt = nil
        timings = StageTimings()
        basicContext = front.map { AppContext(bundleID: $0.bundleIdentifier, appName: $0.localizedName) }
        // Open the connection to the provider while the user speaks. Skipped when it was used moments ago.
        if now - lastNetworkUse > 25, let base = ProviderCatalog.baseURL(for: model.effectiveProvider) {
            lastNetworkUse = now
            OpenAICompatibleClient.preconnect(baseURL: base)
        }
        if settings.contextAwareness || commandMode {
            let wantsSelection = commandMode || settings.useSelectedTextAsContext
            let pid = front?.processIdentifier
            let bundleID = front?.bundleIdentifier
            let name = front?.localizedName
            let wantsSurrounding = settings.contextAwareness && settings.useSurroundingText && !commandMode
            contextTask = Task.detached(priority: .userInitiated) {
                let result = FrontmostContext.capture(pid: pid, bundleID: bundleID, appName: name, includeSelection: wantsSelection, includeSurrounding: wantsSurrounding)
                Latency.mark("Front app context read (background)")
                return result
            }
        } else {
            contextTask = nil
        }

        // 4. Housekeeping that used to delay the start: learn from edits to the previous dictation, and drop a kept
        //    failed recording. One runloop turn later, after the overlay has been drawn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.watcher.finalizeNow()
            if self.generation == gen { self.discardRetry() }
            Latency.mark("Previous edit checked")
        }

        // The start sound waits a moment so quick accidental taps stay silent, and for the microphone to deliver
        // audio, so it never invites the user to talk before anything is being recorded.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.soundDelayElapsed() }
        }
        feedbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private var micReady = false
    /// This recording started from a closed microphone, so the user waits for a cue before speaking.
    private var coldStart = false
    /// The shortcut was released before the microphone delivered any sound.
    private var releasedBeforeReady = false
    private var soundDue = false
    private var contextTask: Task<AppContext?, Never>?

    private func reportStartFailure(_ error: Error) {
        model.stateText = error.localizedDescription
        overlay.show(.error(shortMessage(error.localizedDescription)))
        overlay.hide(after: 2.5)
        if case RecorderError.microphoneDenied = error { model.requestDashboard?() }
    }

    /// The engine could not start (no microphone, permission revoked, device went away).
    private func microphoneFailedToStart(_ error: Error) {
        guard stage == .listening || (stage == .transcribing && tailWork != nil) else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        tailWork?.cancel(); tailWork = nil
        recorder.cancel()
        contextTask?.cancel(); contextTask = nil
        machine.reset()
        stage = .idle
        model.isRecording = false
        reportStartFailure(error)
    }

    private func soundDelayElapsed() {
        guard feedbackWork != nil, stage == .listening else { return }
        feedbackWork = nil
        soundDue = true
        if micReady { playStartSoundIfNeeded() }
    }

    /// Real microphone sound is arriving: it is now safe to speak. The pill turns to the listening look and the start
    /// sound plays (a moment after the key press, so quick accidental taps stay silent).
    /// `real` is false when the microphone never sent any and recording carries on: then there is no "go" sound.
    private func microphoneDelivered(real: Bool) {
        guard stage == .listening else { return }
        let wasWaiting = !micReady
        micReady = true
        overlay.model.hint = cancelHint
        if wasWaiting {
            Latency.mark("Pill switched to listening")
            let state: OverlayState = machine.isLocked ? .locked : (commandMode ? .command : .listening)
            overlay.becomeReady(state)
        }
        if !real { soundDue = false; feedbackWork?.cancel(); feedbackWork = nil }
        if soundDue { playStartSoundIfNeeded() }
    }

    /// The iPhone sends only zeros. Say so while the user can still fix it; if it is resumed, `microphoneDelivered`
    /// switches back to the listening look.
    private func phoneMicrophonePaused() {
        guard stage == .listening else { return }
        micReady = false
        soundDue = true
        coldStart = true
        overlay.update(.paused(SilenceDiagnosis.phonePausedText))
        model.stateText = SilenceDiagnosis.phonePaused.statusText
        logger.notice("The iPhone microphone is paused; nothing is being recorded")
    }

    private func playStartSoundIfNeeded() {
        guard soundDue, stage == .listening else { return }
        soundDue = false
        guard model.settings.soundEnabled else { return }
        // A slow microphone gets its own soft sound the moment it can really hear, so it means "speak now".
        let sound = NSSound(named: coldStart ? "Morse" : "Tink")
        if coldStart { sound?.volume = 0.5 }
        sound?.play()
    }

    private func cancelRecording(status: String, quiet: Bool = false) {
        guard stage == .listening else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        recorder.cancel()
        contextTask?.cancel(); contextTask = nil
        stage = .idle
        model.isRecording = false
        model.stateText = status
        overlay.hide()
    }

    private var transcribingText: String {
        model.effectiveProvider == .appleOnDevice ? "Transcribing on device…" : DictationStage.transcribing.label
    }

    private func stopAndProcess() {
        guard stage == .listening else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        releasedBeforeReady = !micReady
        // Recording has stopped as far as the user is concerned: freeze the clock and show the next stage.
        overlay.freezeTimer()
        stage = .transcribing
        let released = now
        releasedAt = released
        refreshSurroundingText()
        model.stateText = "Catching the last words…"
        overlay.update(.processing(transcribingText))
        scheduleTailCheck(released: released, after: ReleaseTail.minimum)
    }

    /// Keeps the microphone open a moment after the release so the last word is not cut off, and stops as soon as it
    /// has gone quiet.
    private func scheduleTailCheck(released: TimeInterval, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let level = self.recorder.trailingPeak(seconds: ReleaseTail.quietWindow)
                if ReleaseTail.isFinished(elapsed: self.now - released, recentPeak: level.recent, overallPeak: level.overall) {
                    self.tailWork = nil
                    self.captureAndTranscribe()
                } else {
                    self.scheduleTailCheck(released: released, after: ReleaseTail.step)
                }
            }
        }
        tailWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Reads the text around the cursor again, in the background, while the last word is still being recorded.
    private func refreshSurroundingText() {
        let settings = model.settings
        guard settings.contextAwareness, settings.useSurroundingText, !commandMode, let pid = targetPID else { return }
        let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        surroundingTask = Task.detached(priority: .userInitiated) { FrontmostContext.surroundingText(pid: pid, bundleID: bundleID) }
    }

    /// The recorder hit its length cap and kept what it had: stop now and transcribe that.
    private func recordingReachedCap() {
        guard stage == .listening else { return }
        feedbackWork?.cancel(); feedbackWork = nil
        machine.reset()
        overlay.freezeTimer()
        stage = .transcribing
        releasedAt = now
        refreshSurroundingText()
        model.stateText = "Reached the \(Int(AudioRecorder.maxDuration / 60))-minute limit — transcribing what was recorded…"
        overlay.update(.processing("Time limit reached — transcribing…"))
        captureAndTranscribe()
    }

    private func captureAndTranscribe() {
        let gen = generation
        let stopping = now
        timings.tailMs = releasedAt.map { (stopping - $0) * 1000 } ?? 0
        // Stopping and encoding happen on the audio queue; the result comes back here.
        recorder.stop { [weak self] audio in
            guard let self, self.generation == gen, self.stage == .transcribing else { return }
            self.timings.finalizeMs = (self.now - stopping) * 1000
            self.timings.payloadBytes = audio.wav.count
            self.timings.audioSeconds = audio.duration
            self.finishCapture(audio)
        }
    }

    private func logDropped(_ audio: RecordedAudio, why: String) {
        logger.notice("Dropped a clip (\(why, privacy: .public)): peak \(String(format: "%.5f", audio.peak), privacy: .public), RMS \(String(format: "%.5f", audio.rms), privacy: .public), \(String(format: "%.2f", audio.duration), privacy: .public) s, \(audio.isContinuity ? "iPhone" : "not iPhone", privacy: .public), \(audio.startedWarm ? "warm" : "cold", privacy: .public) start")
    }

    /// Nothing was recorded that could be speech: say why, as precisely as the audio allows.
    private func reportSilence(_ audio: RecordedAudio, why: String) {
        logDropped(audio, why: why)
        let reason = SilenceDiagnosis.diagnose(peak: audio.peak, duration: audio.duration, isContinuity: audio.isContinuity, releasedBeforeReady: releasedBeforeReady)
        finishVisuals(state: .error(reason.overlayText), status: reason.statusText, delay: reason == .phonePaused ? 4 : 2)
    }

    private func finishCapture(_ audio: RecordedAudio) {
        model.isRecording = false
        // Timing only, never audio or text.
        logger.notice("Recording began \(audio.startedWarm ? "from an already-open microphone" : "from a cold microphone", privacy: .public); first buffer after \(Int((audio.startLatency ?? 0) * 1000), privacy: .public) ms, \(Int(audio.leadingSilence * 1000), privacy: .public) ms of digital silence removed, \(Int(audio.preRoll * 1000), privacy: .public) ms of pre-roll added")
        guard audio.duration >= Self.minimumDuration else {
            if releasedBeforeReady {
                reportSilence(audio, why: "too short, microphone not ready")
                return
            }
            stage = .idle
            model.stateText = "Too short — hold the shortcut while you speak"
            overlay.hide()
            return
        }
        guard audio.peak >= Self.silencePeak else {
            reportSilence(audio, why: "silent")
            return
        }
        if let analysis = audio.analysis, analysis.isEffectivelySilent {
            logDropped(audio, why: "no speech-like audio, \(String(format: "%.2f", analysis.speechSeconds)) s of speech")
            finishVisuals(state: .error("No speech detected"), status: "No speech detected — nothing sounded like speech. Check your microphone input.")
            return
        }
        let capNote = audio.hitCap
            ? "Reached the \(Int(AudioRecorder.maxDuration / 60))-minute limit, so only the first \(Int(AudioRecorder.maxDuration / 60)) minutes were transcribed."
            : nil
        let take = Take(
            audio: audio, isCommand: commandMode, selection: nil, context: nil,
            targetPID: targetPID, generation: generation, capNote: capNote, contextTask: contextTask,
            basicContext: basicContext, surroundingTask: surroundingTask
        )
        contextTask = nil
        surroundingTask = nil
        overlay.update(.processing(audio.hitCap ? "Time limit reached — transcribing…" : transcribingText))
        beginProcessing(take)
    }

    private func beginProcessing(_ take: Take) {
        // Learned corrections act like Dictionary entries for this dictation.
        let settings = model.settings.withLearnedVocabulary()
        let provider = model.effectiveProvider
        let apiKey = KeychainStore.apiKey(for: provider)
        stage = .transcribing
        model.stateText = "Transcribing…"
        processingTask = Task { [weak self] in
            guard let self else { return }
            var take = take
            if let contextTask = take.contextTask {
                let started = self.now
                // Command mode cannot work without the selection; dictation never waits long for context.
                take.context = take.isCommand ? await contextTask.value : (await firstValue(of: contextTask, within: Self.contextWait) ?? take.basicContext)
                if let surroundingTask = take.surroundingTask, let latest = await firstValue(of: surroundingTask, within: Self.contextWait) {
                    // The newest reading wins, also when it says there is no text around the cursor any more.
                    take.context?.surrounding = latest
                }
                self.timings.contextMs = (self.now - started) * 1000
                take.contextTask = nil
                take.surroundingTask = nil
                if take.isCommand { take.selection = take.context?.selectedText }
                guard self.alive(take.generation) else { return }
            }
            if take.isCommand, take.selection == nil {
                take.selection = await self.inserter.copySelection()
                guard self.alive(take.generation) else { return }
            }
            await self.process(take: take, settings: settings, provider: provider, apiKey: apiKey)
        }
    }

    /// True while this dictation is still the current one and has not been cancelled.
    private func alive(_ gen: Int) -> Bool { gen == generation && !Task.isCancelled }

    private func process(take: Take, settings: AppSettings, provider: AIProvider, apiKey: String?) async {
        let gen = take.generation
        let audio = take.audio
        let client: OpenAICompatibleClient? = {
            guard let apiKey, let base = ProviderCatalog.baseURL(for: provider) else { return nil }
            return OpenAICompatibleClient(baseURL: base, apiKey: apiKey)
        }()

        // 1. Transcription
        var raw: String
        var engineParts: [String] = []
        let asrStarted = now
        do {
            if let client {
                do {
                    let style = settings.contextAwareness ? (take.context?.style ?? .neutral) : .neutral
                    let prompt = WhisperPromptBuilder.build(style: style, terms: settings.hintTerms, profile: settings.profile)
                    var sttModel = settings.transcriptionModel(for: provider)
                    let language = ProviderCatalog.whisperLanguageCode(for: settings.localeIdentifier)
                    let timeout = max(30, audio.duration * 1.5 + 10)
                    let result: TranscriptionResult
                    do {
                        result = try await client.transcribeDetailed(wav: audio.wav, model: sttModel, language: language, prompt: prompt, timeout: timeout)
                    } catch ProviderError.http(let status, _) where status == 429 && sttModel == "whisper-large-v3" && provider == .groq {
                        // whisper-large-v3 has a tighter per-minute limit than turbo; turbo keeps dictation working.
                        sttModel = "whisper-large-v3-turbo"
                        result = try await client.transcribeDetailed(wav: audio.wav, model: sttModel, language: language, prompt: prompt, timeout: timeout)
                    }
                    switch HallucinationFilter.evaluate(result, analysis: audio.analysis, prompt: prompt) {
                    case .keep(let kept):
                        raw = kept.text
                    case .discard(let reason):
                        guard alive(gen) else { return }
                        logger.notice("Dropped a transcript: \(reason, privacy: .public)")
                        discardRetry()
                        finishVisuals(gen: gen, state: .error("No speech detected"), status: "No speech detected (\(reason)).")
                        return
                    }
                    engineParts.append("\(ProviderCatalog.displayName(for: provider)) \(sttModel)")
                } catch {
                    guard alive(gen) else { return }
                    logger.error("Cloud transcription failed: \(error.localizedDescription, privacy: .public)")
                    guard settings.appleSpeechFallback, AppleSpeechTranscriber.isAuthorized else { throw error }
                    update("Cloud failed — transcribing on device…", gen: gen)
                    raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                    engineParts.append("Apple on-device (cloud failed)")
                }
            } else {
                raw = try await AppleSpeechTranscriber.transcribe(wav: audio.wav, localeIdentifier: settings.localeIdentifier)
                engineParts.append("Apple on-device")
            }
        } catch {
            guard alive(gen) else { return }
            logger.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            keepForRetry(take)
            finishVisuals(
                gen: gen, state: .error("Transcription failed — retry from the menu"),
                status: "Transcription failed: \(error.localizedDescription). Your recording is kept — choose Retry in the OpenFlow menu or window.",
                delay: 4
            )
            return
        }
        guard alive(gen) else { return }
        timings.asrMs = (now - asrStarted) * 1000
        lastNetworkUse = now
        // The recording did its job; it is not kept any longer than this.
        discardRetry()
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            finishVisuals(gen: gen, state: .error("No speech recognized"), status: "No speech recognized")
            return
        }

        let chat: CleanupEngine.Chat? = client.map { client in
            let model = settings.cleanupModel(for: provider)
            return { messages in try await client.chat(model: model, messages: messages, timeout: 20) }
        }

        // 2a. Command mode: rewrite the selection.
        if take.isCommand {
            guard let selection = take.selection, !selection.isEmpty else {
                // Nothing selected: fall through to normal dictation.
                await finishDictation(take: take, raw: raw, settings: settings, provider: provider, chat: chat, engineParts: engineParts, note: "No text was selected, so it was inserted as dictation.")
                return
            }
            guard let chat else {
                finishVisuals(gen: gen, state: .error("Command mode needs an API key"), status: "Command mode needs a Groq or OpenAI key (OpenFlow → AI).")
                return
            }
            setStage(.refining, text: "Applying “\(String(raw.prefix(40)))”…", gen: gen)
            do {
                let commandStarted = now
                let output = try await CleanupEngine.command(instruction: raw, selection: selection, settings: settings, context: take.context, chat: chat)
                guard alive(gen) else { return }
                timings.cleanupMs = (now - commandStarted) * 1000
                engineParts.append(settings.cleanupModel(for: provider))
                await deliver(take: take, text: output, raw: raw, settings: settings, mode: "command", engine: engineParts.joined(separator: " → "), note: nil)
            } catch {
                guard alive(gen) else { return }
                finishVisuals(gen: gen, state: .error("Command failed"), status: "Command failed: \(error.localizedDescription). The selection was not changed.")
            }
            return
        }

        // 2b. Dictation cleanup.
        await finishDictation(take: take, raw: raw, settings: settings, provider: provider, chat: chat, engineParts: engineParts, note: nil)
    }

    private func finishDictation(take: Take, raw: String, settings: AppSettings, provider: AIProvider, chat: CleanupEngine.Chat?, engineParts: [String], note: String?) async {
        let gen = take.generation
        var parts = engineParts
        if settings.cleanupLevel != .none, chat != nil { setStage(.refining, text: DictationStage.refining.label, gen: gen) }
        let cleanupStarted = now
        let outcome = await CleanupEngine.cleanup(raw: raw, settings: settings, context: take.context, chat: chat, timeout: 12)
        guard alive(gen) else { return }
        timings.cleanupMs = settings.cleanupLevel != .none && chat != nil ? (now - cleanupStarted) * 1000 : 0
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
        await deliver(take: take, text: outcome.text, raw: raw, settings: settings, mode: "dictation", engine: parts.joined(separator: " → "), note: finalNote)
    }

    /// Inserts the text, and only then reports what happened. A cancelled dictation never reaches the insert.
    private func deliver(take: Take, text: String, raw: String, settings: AppSettings, mode: String, engine: String, note: String?) async {
        let gen = take.generation
        guard alive(gen) else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            finishVisuals(gen: gen, state: .error("Nothing to insert"), status: "Nothing to insert")
            return
        }
        setStage(.inserting, text: DictationStage.inserting.label, gen: gen)
        // Add the space a person would type between the existing text and this one. A command replaces a selection as is.
        let joined = mode == "dictation" && settings.automaticPaste
            ? CursorJoin.join(text, surrounding: take.context?.surrounding, style: take.context?.style ?? .neutral) : text
        let insertStarted = now
        let outcome = await inserter.insert(
            joined, autoPaste: settings.automaticPaste, restoreClipboard: settings.restoreClipboard,
            targetPID: take.targetPID, shouldContinue: { self.alive(gen) }
        )
        // Cancelled: nothing was inserted or copied, and Esc already repainted the UI.
        guard outcome != .cancelled, generation == gen else { return }
        timings.insertMs = (now - insertStarted) * 1000
        timings.releaseToPasteMs = releasedAt.map { (now - $0) * 1000 }
        Latency.stages(timings)
        model.rememberLastTranscript(text)
        await model.appendHistory(raw: raw, cleaned: text, appName: take.context?.appName, mode: mode, engine: engine)
        if mode == "dictation", settings.autoLearn {
            model.runFrequencyLearning()
            switch outcome {
            case .inserted, .pasted: watcher.watch(inserted: text)
            case .copied, .cancelled: break
            }
        }
        if settings.soundEnabled { NSSound(named: "Pop")?.play() }
        present(outcome, mode: mode, note: note, capNote: take.capNote, gen: gen)
    }

    /// Success UI, shown only after the insertion attempt has finished.
    private func present(_ outcome: InsertionOutcome, mode: String, note: String?, capNote: String?, gen: Int) {
        let extras = [note, capNote].compactMap { $0 }
        func status(_ base: String) -> String { ([base] + extras).joined(separator: " ") }
        let isCommand = mode == "command"
        let capSuffix = capNote == nil ? "" : " · time limit"
        switch outcome {
        case .inserted:
            finishVisuals(gen: gen, state: .success((isCommand ? "Edited" : "Inserted") + capSuffix),
                          status: status(isCommand ? "Replaced the selection." : "Inserted text."), delay: capNote == nil ? 0.6 : 2.5)
        case .pasted(let restoresClipboard):
            let base = restoresClipboard
                ? "Pasted with ⌘V. Your clipboard is being restored."
                : "Pasted with ⌘V. The text is also on your clipboard (clipboard restore is off)."
            finishVisuals(gen: gen, state: .success((isCommand ? "Edited" : "Pasted") + capSuffix), status: status(base), delay: capNote == nil ? 0.6 : 2.5)
        case .copied(let reason):
            let noField = reason == .noTextField
            finishVisuals(gen: gen, state: .error(noField ? reason.message : "Copied — press ⌘V"), status: status(reason.message), delay: noField ? 4 : 2.5)
            if reason == .needsAccessibility || (reason == .pasteNotPosted && !SystemPermission.canPostEvents) {
                model.permissionWarning = reason.message
            }
        case .cancelled:
            break
        }
    }

    private func keepForRetry(_ take: Take) {
        guard !take.audio.wav.isEmpty else { return }
        // A retry can happen anywhere, much later: what was around the cursor then says nothing about it.
        var take = take
        take.context?.surrounding = nil
        do {
            try failedTakes.save(take.audio.wav)
            retryTake = RetryTake(
                duration: take.audio.duration, peak: take.audio.peak, isCommand: take.isCommand,
                selection: take.selection, context: take.context, targetPID: take.targetPID
            )
            model.retryAvailable = true
        } catch {
            logger.error("Could not keep the failed take: \(error.localizedDescription, privacy: .public)")
            discardRetry()
        }
    }

    private func setStage(_ newStage: DictationStage, text: String, gen: Int) {
        guard alive(gen), stage.isBusy else { return }
        stage = newStage
        overlay.update(.processing(text))
        model.stateText = text
    }

    private func update(_ text: String, gen: Int) {
        guard alive(gen), stage.isBusy else { return }
        overlay.update(.processing(text))
    }

    private func finishVisuals(gen: Int? = nil, state: OverlayState, status: String, delay: TimeInterval = 2.0) {
        if let gen, gen != generation { return }
        stage = .idle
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
