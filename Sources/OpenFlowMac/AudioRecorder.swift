import AppKit
import AVFoundation
import CoreAudio
import Foundation
import OpenFlowCore
import OpenFlowObjC

struct RecordedAudio {
    let wav: Data
    let duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    let peak: Float
    /// True when the recording stopped because it reached `AudioRecorder.maxDuration`.
    var hitCap = false
    /// Loudness and speech measurements of the original recording. Nil for a retried take.
    var analysis: AudioAnalysis?
    /// Seconds between starting the engine and the first microphone buffer arriving.
    var startLatency: TimeInterval?
    /// Seconds of exact digital silence the microphone delivered before real sound (a Bluetooth headset switching to
    /// its microphone). That audio is removed from the recording; it never contained anything.
    var leadingSilence: TimeInterval = 0
    /// Seconds of audio from before the shortcut was pressed that were added from the kept-open microphone.
    var preRoll: TimeInterval = 0
    /// True when the microphone was already open and delivering sound when the shortcut was pressed.
    var startedWarm = false
    /// RMS level of the whole recording, 0...1.
    var rms: Float = 0
    /// Recorded from an iPhone or iPad (Continuity).
    var isContinuity = false
}

enum RecorderError: LocalizedError {
    case microphoneDenied, noInputDevice, converterUnavailable
    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Allow Microphone access for OpenFlow in System Settings → Privacy & Security → Microphone."
        case .noInputDevice: "No microphone input is available. Check System Settings → Sound → Input."
        case .converterUnavailable: "Could not prepare audio conversion for this microphone."
        }
    }
}

/// Captures microphone audio with AVAudioEngine and keeps it in memory as 16 kHz mono 16-bit PCM.
///
/// A Bluetooth headset needs about a second to switch to its microphone: buffers arrive after ~0.25 s but contain
/// only zeros until ~1 s. "Keep microphone ready" avoids that by leaving the engine running between dictations. While
/// nobody is dictating, the audio goes into a short rolling buffer; when dictation starts, the tail of that buffer is
/// put in front of the recording, so speech that begins at the moment of the key press is complete.
final class AudioRecorder: @unchecked Sendable {
    static let sampleRate = RecordingLimits.sampleRate
    static let maxDuration = RecordingLimits.maxDuration
    /// How much audio is remembered while the microphone is kept open.
    static let ringSeconds: TimeInterval = 1.5
    /// How much of that is put in front of a recording that starts from an already-open microphone.
    static let preRollSeconds: TimeInterval = 0.7
    /// If a microphone never delivers real sound, stop waiting for it after this long and carry on.
    static let readyTimeout: TimeInterval = 2.5
    /// An iPhone microphone that sends only exact zeros for this long is paused. A cold one does so for up to ~1.8 s.
    static let phonePausedAfter: TimeInterval = 2.5

    /// Called on the main queue with a normalized level (0...1) roughly 40 times a second.
    var onLevel: ((Float) -> Void)?
    /// Called once on the main queue when the recording reaches `maxDuration`. Nothing more is captured after that;
    /// the owner should stop and transcribe what was kept.
    var onCapReached: (() -> Void)?
    /// Called once on the main queue when real microphone sound is arriving for the current recording. This is the
    /// moment it is safe to speak: for a cold Bluetooth microphone it is about a second after the key press.
    /// The value is false when no real sound ever came and the recording carries on without it.
    var onFirstAudio: ((Bool) -> Void)?
    /// Called on the main queue when the iPhone microphone in use for the current recording turns out to be paused.
    /// If it is resumed, `onFirstAudio` is called again.
    var onPhonePaused: (() -> Void)?
    /// Called on the main queue whenever the microphone's status changes.
    var onStatusChanged: ((MicrophoneStatus) -> Void)?

    /// Every engine start/stop runs here, off the main thread: starting a microphone can block for 100 ms to over a
    /// second (a Bluetooth headset switching profile), and the main thread must stay free to draw the overlay and
    /// to receive the shortcut's key-up.
    private let audioQueue = DispatchQueue(label: "dev.openflow.audio", qos: .userInitiated)

    // Used only on `audioQueue`.
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var idleWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var restartsThisCapture = 0

    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(AudioRecorder.sampleRate), channels: 1, interleaved: true)!

    // Shared with the audio thread; guarded by `lock`.
    private let lock = NSLock()
    private var accumulator = SampleAccumulator(maxSamples: RecordingLimits.maxSamples)
    private var ring = SampleRing(capacity: Int(AudioRecorder.ringSeconds * Double(AudioRecorder.sampleRate)))
    private var peak: Float = 0
    private var startedAt = Date()
    private var firstBufferAt: Date?
    private var sessionValue = 0
    private var capturing = false
    private var captureID = 0
    private var engineOpen = false
    /// Real (non-zero) sound has arrived since the engine started.
    private var signalSeen = false
    /// The current recording has been told that real sound is arriving.
    private var signalNotified = false
    private var preRollSamples = 0
    private var startedWarm = false
    /// When the microphone may stay open between dictations.
    private var policy = MicrophoneKeepReady()
    /// Since when the open microphone has delivered nothing but exact zeros. Nil once real sound arrives.
    private var zerosSince: Date?
    private var openedContinuity = false
    private var phonePausedNotified = false
    /// The chosen microphone's unique ID, or nil for the system default.
    private var inputUID: String?
    /// The screen is locked or the Mac/display is asleep: the kept-open microphone is closed until the user is back.
    private var suspended = false
    /// When the engine last delivered a buffer (any buffer, zeros included). Used by the watchdog.
    private var lastBufferAt: Date?
    private var engineOpenedAt: Date?
    /// Unique ID of the device the open engine records from (audio queue only).
    private var openedDeviceUID: String?
    // Audio queue only.
    private var watchdog: DispatchSourceTimer?
    private var deviceChangeWork: DispatchWorkItem?
    /// Closed engines waiting to be freed (see `retire`).
    private var retired: [(engine: AVAudioEngine, at: Date)] = []
    private var lastDeviceChange = Date.distantPast
    private var lastStatus: MicrophoneStatus?
    private var lastOpenAttempt = Date.distantPast
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            let changed = note.object as AnyObject?
            self.audioQueue.async { self.engineConfigurationChanged(changed) }
        })
        // Away from the Mac (screen locked, display or Mac asleep): close the kept-open microphone. Back: reopen it.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.userAway(true) })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.userAway(false) })
        }
        let distributed = DistributedNotificationCenter.default()
        observers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in self?.userAway(true) })
        observers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in self?.userAway(false) })
        audioQueue.async { [self] in
            listenForDeviceChanges()
            startWatchdog()
        }
    }

    private func userAway(_ away: Bool) {
        audioQueue.async { [self] in
            lock.withLock { suspended = away }
            if away {
                if !lock.withLock({ capturing }) {
                    closeEngine()
                    Latency.note("Kept-open microphone closed: screen locked or Mac asleep")
                    publishStatus()
                }
            } else {
                // Give Bluetooth a moment to settle after wake/unlock, then reopen, if the warm window is still running.
                audioQueue.asyncAfter(deadline: .now() + 1.0) { [self] in
                    closeIfIdleExpired()
                    lock.withLock { policy.resetBackoff() }
                    armIfAllowed()
                }
            }
        }
    }

    /// The default microphone changed, or a microphone was connected or removed (a headset reconnecting): reopen the
    /// kept-open microphone on the right device once Bluetooth has settled.
    private func listenForDeviceChanges() {
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.devicesChanged() }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, audioQueue, block) == noErr {
                deviceListeners.append((address, block))
            }
        }
    }

    private func devicesChanged() {
        lastDeviceChange = Date()
        deviceChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.lock.withLock({ self.capturing }) else { return }
            // A released microphone stays released, whatever is plugged in.
            guard self.lock.withLock({ self.policy.mayOpen(now: Date()) && !self.suspended }) else { self.publishStatus(); return }
            // Opening a headset's microphone itself changes the device list; ignore changes that leave us on the
            // right, still-running device.
            let wanted = AudioInputInfo.selected(uid: self.lock.withLock { self.inputUID })
            if self.lock.withLock({ self.engineOpen }), self.engine?.isRunning == true, wanted?.uid == self.openedDeviceUID { return }
            // Trying to open a headset's microphone changes the device list too. Only a change that was not caused by
            // our own attempt means "try again now"; otherwise a dead headset would be retried in a tight loop.
            if Date().timeIntervalSince(self.lastOpenAttempt) > 4 { self.lock.withLock { self.policy.resetBackoff() } }
            guard self.lock.withLock({ self.policy.mayRetry(now: Date()) }) else { self.publishStatus(); return }
            Latency.note("Microphone devices changed: reopening the kept-open microphone")
            self.closeEngine()
            self.armIfAllowed()
        }
        deviceChangeWork = work
        audioQueue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Every few seconds, make sure a kept-open microphone really is open and delivering audio; reopen it if not
    /// (a headset that dropped its microphone link, an engine the system stopped, an open that failed earlier).
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        watchdog = timer
    }

    private func watchdogTick() {
        closeIfIdleExpired()
        let (keep, away, busy, open, last, opened) = lock.withLock { (policy.mayOpen(now: Date()), suspended, capturing, engineOpen, lastBufferAt, engineOpenedAt) }
        guard keep, !away, !busy, Self.selectedInputIsSlowToStart(uid: lock.withLock { inputUID }) else { return }
        let now = Date()
        let running = engine?.isRunning ?? false
        let stalled = open && running && (last.map { now.timeIntervalSince($0) > 3 } ?? (opened.map { now.timeIntervalSince($0) > 6 } ?? true))
        guard !open || !running || stalled else {
            if last != nil { lock.withLock { policy.resetBackoff() } }
            publishStatus()
            return
        }
        if stalled {
            // It opened but delivers nothing: that is a failed attempt too.
            let delay = lock.withLock { policy.openFailed(now: now) }
            Latency.note("Watchdog: kept-open microphone stopped delivering audio; closing it, next try in \(Int(delay)) s")
            closeEngine()
            publishStatus()
            return
        }
        guard lock.withLock({ policy.mayRetry(now: now) }) else { return }
        Latency.note("Watchdog: microphone was not open; opening it")
        closeEngine()
        armIfAllowed()
    }

    /// Releases the kept-open microphone once nothing has been dictated for the chosen time.
    private func closeIfIdleExpired() {
        guard lock.withLock({ !capturing && policy.expireIfDue(now: Date()) }) else { return }
        idleWork?.cancel(); idleWork = nil
        closeEngine()
        Latency.note("Kept-open microphone released after being idle; it stays closed until the next dictation")
        publishStatus()
    }

    /// Works out what the microphone is doing and tells the main thread when that changed (audio queue only).
    private func publishStatus() {
        let (busy, open, enabled, released, until, failures, paused) = lock.withLock {
            (capturing, engineOpen, policy.enabled, policy.closedByIdleTimeout, policy.warmUntil, policy.failures, isPhonePaused)
        }
        let status: MicrophoneStatus
        if busy { status = .recording }
        else if !enabled { status = .off }
        else if AudioInputInfo.selected(uid: lock.withLock { inputUID }).map({ !$0.slowToStart }) ?? false { status = .startsQuickly }
        else if released { status = .released }
        else if open { status = paused ? .phonePaused : .warm(until: until) }
        else { status = failures > 0 ? .unreachable : .released }
        guard status != lastStatus else { return }
        if status == .phonePaused { Latency.note("The kept-open iPhone microphone is paused: it delivers only zeros") }
        lastStatus = status
        DispatchQueue.main.async { [weak self] in self?.onStatusChanged?(status) }
    }

    /// Call with `lock` held.
    private var isPhonePaused: Bool {
        openedContinuity && engineOpen && (zerosSince.map { Date().timeIntervalSince($0) >= Self.phonePausedAfter } ?? false)
    }

    var isRunning: Bool { lock.withLock { engineOpen } }

    /// True when the microphone is already open and delivering sound, so a recording can begin at once.
    var isReadyNow: Bool { lock.withLock { engineOpen && signalSeen && !isPhonePaused } }

    /// Peak of the last `seconds` of the current recording, and of all of it. Nil until there is that much audio.
    func trailingPeak(seconds: TimeInterval) -> (recent: Float?, overall: Float) {
        lock.withLock { (accumulator.recentPeak(Int(seconds * Double(Self.sampleRate))), peak) }
    }

    /// Throws when the microphone permission is missing. Cheap; safe to call on the main thread.
    func preflight() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw RecorderError.microphoneDenied }
    }

    /// Creates the audio engine's hardware objects ahead of the first recording so the first shortcut press is as
    /// quick as later ones. Opens no microphone and shows no indicator.
    func prewarm() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        audioQueue.async { [self] in
            // When "Keep microphone ready" is on, armIfAllowed() opens the real engine right away;
            // creating a second throwaway engine can race with CoreAudio's IOThread startup.
            guard !lock.withLock({ policy.mayOpen(now: Date()) || engineOpen || capturing }) else { return }
            // Not for Bluetooth or iPhone microphones: just creating the engine makes macOS renegotiate the headset's
            // audio format, which can take seconds and interrupts what is playing.
            guard let selected = AudioInputInfo.selected(uid: lock.withLock { inputUID }), !selected.slowToStart else { return }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            if let unit = input.audioUnit {
                var id = selected.deviceID
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            }
            _ = input.outputFormat(forBus: 0)
            engine.prepare()
            retire(engine)
        }
    }

    // MARK: Keep microphone ready

    /// Applies the "Keep microphone ready" setting. Only inputs that are slow to start are kept open: Bluetooth
    /// headsets and an iPhone/iPad used as a microphone (Continuity, about 0.8–1.8 s to start). Wired and USB
    /// microphones start in about 100 ms and keeping them open would only light the macOS microphone indicator for nothing.
    func configure(keepReady: Bool, idleMinutes minutes: Int, inputUID uid: String?) {
        let deviceChanged = lock.withLock { () -> Bool in
            let changed = inputUID != uid
            policy.configure(enabled: keepReady, idleMinutes: minutes, now: Date())
            inputUID = uid
            if changed { policy.resetBackoff() }
            return changed
        }
        audioQueue.async { [self] in
            if deviceChanged, !lock.withLock({ capturing }) { closeEngine() }
            if keepReady {
                armIfAllowed()
                scheduleIdleClose()
            } else if !lock.withLock({ capturing }) {
                idleWork?.cancel(); idleWork = nil
                closeEngine()
            }
            publishStatus()
        }
    }

    /// "Release Mic Now": closes the kept-open microphone until the next dictation.
    func releaseNow() {
        audioQueue.async { [self] in
            guard !lock.withLock({ capturing }) else { return }
            lock.withLock { policy.release() }
            idleWork?.cancel(); idleWork = nil
            closeEngine()
            Latency.note("Kept-open microphone released by the user")
            publishStatus()
        }
    }

    /// "Warm Up Mic": opens the microphone and starts a new warm window.
    func warmUp() {
        audioQueue.async { [self] in
            guard !lock.withLock({ capturing }) else { return }
            lock.withLock { policy.arm(now: Date()) }
            armIfAllowed()
            scheduleIdleClose()
        }
    }

    /// Whether the microphone OpenFlow records from is slow to start and so worth keeping open: a Bluetooth headset
    /// or an iPhone/iPad used as a microphone (Continuity).
    static func selectedInputIsSlowToStart(uid: String?) -> Bool { AudioInputInfo.selected(uid: uid)?.slowToStart ?? false }

    /// Opens the microphone ahead of time, when the warm window and the retry backoff allow it (audio queue only).
    /// Never extends the warm window.
    private func armIfAllowed() {
        defer { publishStatus() }
        guard lock.withLock({ policy.mayRetry(now: Date()) && !capturing && !engineOpen && !suspended }),
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              Self.selectedInputIsSlowToStart(uid: lock.withLock { inputUID }) else { return }
        defer { lastOpenAttempt = Date() }
        do {
            try openEngine()
            let device = AudioInputInfo.selected(uid: lock.withLock { inputUID })
            Latency.note("Microphone kept open for the next dictation (Keep microphone ready): \(device?.name ?? "microphone")\(device?.continuity == true ? " (iPhone/iPad)" : (device?.bluetooth == true ? " (Bluetooth)" : ""))")
            scheduleIdleClose()
        } catch {
            engine = nil
            lock.withLock { engineOpen = false }
            let delay = lock.withLock { policy.openFailed(now: Date()) }
            Latency.note("Could not open the microphone; next try in \(Int(delay)) s")
        }
    }

    /// Sets the timer for the end of the warm window. The watchdog checks the same deadline, so a timer that was
    /// paused while the Mac slept cannot keep the microphone open.
    private func scheduleIdleClose() {
        idleWork?.cancel(); idleWork = nil
        let (until, open) = lock.withLock { (policy.warmUntil, policy.enabled && engineOpen) }
        guard open, let until else { return }
        let work = DispatchWorkItem { [weak self] in self?.closeIfIdleExpired() }
        idleWork = work
        audioQueue.asyncAfter(deadline: .now() + max(0, until.timeIntervalSinceNow) + 0.05, execute: work)
    }

    /// The engine was reconfigured by the system (headset reconnected, sample rate changed). It normally keeps
    /// running; if it stopped, start it again so a kept-open or in-progress recording carries on.
    private func engineConfigurationChanged(_ changed: AnyObject?) {
        guard let engine, changed === engine || changed == nil, !engine.isRunning else { return }
        let (wasCapturing, keep) = lock.withLock { (capturing, policy.mayOpen(now: Date())) }
        guard wasCapturing || keep else { return }
        guard restartsThisCapture < 3 else { return }
        restartsThisCapture += 1
        teardownEngine()
        do { try openEngine() } catch { lock.withLock { engineOpen = false; signalSeen = false } }
    }

    // MARK: Recording

    /// Starts recording without blocking the caller. `completion` runs on the main queue once the recording has begun
    /// (or failed); its value is true when the microphone was already delivering sound.
    func start(completion: @escaping (Result<Bool, Error>) -> Void) {
        do { try preflight() } catch { completion(.failure(error)); return }
        let token = nextSession()
        audioQueue.async { [self] in
            guard currentSession == token else { DispatchQueue.main.async { completion(.success(false)) }; return }
            idleWork?.cancel(); idleWork = nil
            restartsThisCapture = 0
            lock.withLock { policy.dictationStarted(now: Date()) }
            // A kept-open engine that has died must not be mistaken for a live microphone.
            let (open, last) = lock.withLock { (engineOpen, lastBufferAt) }
            if open, !(engine?.isRunning ?? false) || (last.map { Date().timeIntervalSince($0) > 1.5 } ?? false) { closeEngine() }
            let warm = beginCapture(token: token)
            defer { publishStatus() }
            do {
                if !lock.withLock({ engineOpen }) { try openEngine() }
            } catch {
                lock.withLock { capturing = false; engineOpen = false; _ = policy.openFailed(now: Date()) }
                lastOpenAttempt = Date()
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            DispatchQueue.main.async { [weak self] in
                completion(.success(warm))
                if warm { self?.deliverReady(token, real: true) }
            }
            if !warm {
                // A microphone that never produces real sound (muted, or a headset that failed to switch) must not
                // leave the pill waiting forever: carry on and let the silence check report it.
                audioQueue.asyncAfter(deadline: .now() + Self.readyTimeout) { [self] in
                    // A paused iPhone reports itself (see `process`): do not pretend it is listening.
                    let late = lock.withLock { () -> Bool in
                        guard captureID == token, capturing, !signalNotified, !(openedContinuity && zerosSince != nil) else { return false }
                        signalNotified = true
                        return true
                    }
                    if late {
                        Latency.mark("Microphone never delivered real sound; carrying on")
                        DispatchQueue.main.async { [weak self] in self?.deliverReady(token, real: false) }
                    }
                }
            }
        }
    }

    /// Resets the recording state and, when the microphone is already open and live, adds the pre-roll.
    private func beginCapture(token: Int) -> Bool {
        lock.withLock {
            accumulator.reset()
            accumulator.reserve(Self.sampleRate * 30)
            peak = 0
            startedAt = Date()
            captureID = token
            let warm = engineOpen && signalSeen && !isPhonePaused
            phonePausedNotified = false
            startedWarm = warm
            signalNotified = warm
            preRollSamples = 0
            firstBufferAt = warm ? Date() : nil
            if warm {
                let pre = ring.last(Int(Self.preRollSeconds * Double(Self.sampleRate)))
                pre.withUnsafeBufferPointer {
                    accumulator.append($0)
                    peak = AudioMeter.measure($0).peak
                }
                preRollSamples = pre.count
            }
            capturing = true
            return warm
        }
    }

    private func deliverReady(_ token: Int, real: Bool) {
        guard isCurrent(token) else { return }
        onFirstAudio?(real)
    }

    /// Stops recording and hands back the audio on the main queue. Nothing here blocks the main thread: the engine
    /// shutdown, the quiet-speech boost and the WAV encoding all happen on the audio queue.
    func stop(completion: @escaping (RecordedAudio) -> Void) {
        _ = nextSession()
        audioQueue.async { [self] in
            lock.withLock { policy.dictationEnded(now: Date()) }
            defer { publishStatus() }
            let stay = shouldStayOpen()
            if stay {
                // The microphone stays open: from now on its audio goes back into the rolling buffer.
                lock.withLock { capturing = false }
            } else {
                teardownEngine(flush: true)
                lock.withLock { capturing = false; engineOpen = false; signalSeen = false }
            }
            let audio = collect()
            if stay { scheduleIdleClose() }
            DispatchQueue.main.async { completion(audio) }
        }
    }

    /// Discards the recording. Returns immediately; the engine is shut down on the audio queue.
    func cancel() {
        _ = nextSession()
        audioQueue.async { [self] in
            lock.withLock { capturing = false; accumulator.reset(); peak = 0; policy.dictationEnded(now: Date()) }
            defer { publishStatus() }
            if shouldStayOpen() { scheduleIdleClose() } else { closeEngine() }
        }
    }

    private func shouldStayOpen() -> Bool {
        guard lock.withLock({ policy.enabled && engineOpen && !suspended }) else { return false }
        return Self.selectedInputIsSlowToStart(uid: lock.withLock { inputUID })
    }

    private func collect() -> RecordedAudio {
        let (captured, hitCap, peakValue, latency, warm, pre) = lock.withLock { () -> ([Int16], Bool, Float, TimeInterval?, Bool, Int) in
            let drained = accumulator.drain()
            return (drained.samples, drained.hitCap, peak, firstBufferAt.map { $0.timeIntervalSince(startedAt) }, startedWarm, preRollSamples)
        }
        // A cold Bluetooth microphone delivers exact zeros before real sound. They carry nothing, so cut them out.
        let trimmed = DigitalSilence.trimLeading(captured)
        // Quiet speech is amplified and a little silence is added on both ends, so the first and last words are
        // not cut off at the file edge. `duration` stays the length of what was actually recorded.
        let prepared = AudioPreparer.prepare(trimmed.samples)
        let rate = Double(Self.sampleRate)
        return RecordedAudio(
            wav: WAVEncoder.encode(samples: prepared.samples, sampleRate: Self.sampleRate),
            duration: WAVEncoder.duration(sampleCount: trimmed.samples.count, sampleRate: Self.sampleRate),
            peak: peakValue,
            hitCap: hitCap,
            analysis: prepared.analysis,
            startLatency: latency,
            leadingSilence: Double(trimmed.trimmed) / rate,
            preRoll: Double(pre) / rate,
            startedWarm: warm,
            rms: captured.withUnsafeBufferPointer { AudioMeter.measure($0).rms },
            isContinuity: lock.withLock { openedContinuity }
        )
    }

    // MARK: Engine (audio queue only)

    /// Opens the microphone. AVAudioEngine raises Objective-C exceptions (not Swift errors) when the input device
    /// disappears or changes format mid-setup, for example a headset switching off as you press the shortcut; those
    /// used to abort the whole app, so they are caught here and reported as an ordinary "no microphone" failure.
    private func openEngine() throws {
        var failure: Error?
        var objcError: NSError?
        let ok = OpenFlowTryObjC({
            do { try self.openEngineUnguarded() } catch { failure = error }
        }, &objcError)
        if !ok {
            lock.withLock { engineOpen = false }
            engine = nil; converter = nil
            Latency.note("Microphone setup failed (\(objcError?.localizedDescription ?? "audio exception")); treating as no microphone")
            throw RecorderError.noInputDevice
        }
        if let failure { throw failure }
    }

    private func openEngineUnguarded() throws {
        teardownEngine()
        // No microphone at all (headset off, nothing plugged in): do not touch the engine's input node, whose format
        // is meaningless without a device.
        guard let selected = AudioInputInfo.selected(uid: lock.withLock { inputUID }) else { throw RecorderError.noInputDevice }
        let engine = AVAudioEngine()
        var started = false
        defer { if !started { retire(engine) } }
        let input = engine.inputNode
        // Always bind AUHAL directly to the resolved input device (even when using the system default).
        // Leaving CurrentDevice unset makes macOS create a CADefaultDeviceAggregate combining the default
        // input with the default output (e.g. a multi-output/aggregate speaker device with offline speakers),
        // which causes CoreAudio StartIO error 35, duplicate IOThread starts, and IOWorkLoop SIGSEGV crashes.
        if let unit = input.audioUnit {
            var id = selected.deviceID
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        openedDeviceUID = selected.uid
        let output = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        // Binding CurrentDevice updates the hardware format immediately. The node output format can keep the system
        // default (JBL Flip 4 at 8 kHz) while the iPhone mic is 48 kHz; requiring them to match refused the iPhone.
        let format = CaptureFormatChoice.useHardwareFormat(
            hardwareRate: hardware.sampleRate, hardwareChannels: Int(hardware.channelCount),
            outputRate: output.sampleRate, outputChannels: Int(output.channelCount)
        ) ? hardware : output
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }
        if hardware.sampleRate != output.sampleRate || hardware.channelCount != output.channelCount {
            Latency.note("Microphone format: hardware \(Int(hardware.sampleRate)) Hz/\(hardware.channelCount) ch, engine \(Int(output.sampleRate)) Hz/\(output.channelCount) ch; capturing at \(Int(format.sampleRate)) Hz")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else { throw RecorderError.converterUnavailable }
        self.converter = converter
        lock.withLock {
            signalSeen = false
            ring.reset()
            lastBufferAt = nil
            engineOpenedAt = Date()
            zerosSince = nil
            openedContinuity = selected.continuity
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer, converter: converter)
        }
        engine.prepare()
        // Mark the engine open before it starts: buffers can arrive while `start` is still returning.
        lock.withLock { engineOpen = true }
        do {
            try engine.start()
        } catch {
            lock.withLock { engineOpen = false }
            if engine.isRunning { engine.stop() }
            input.removeTap(onBus: 0)
            engine.reset()
            throw error
        }
        started = true
        self.engine = engine
    }

    /// Stops the engine without touching the recording state.
    private func teardownEngine(flush: Bool = false) {
        guard let engine else { return }
        var ignored: NSError?
        _ = OpenFlowTryObjC({
            // Stop the engine before removing the tap so CoreAudio's IOThread halts cleanly first.
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            engine.reset()
        }, &ignored)
        self.engine = nil
        retire(engine)
        if flush { flushConverter() }
        converter = nil
    }

    /// Keeps a stopped engine alive for a while before freeing it. Stopping a Bluetooth microphone makes macOS switch
    /// the headset's profile, and AVAudioEngine handles the resulting device events later, on its own queue, without
    /// keeping itself alive: freeing it straight away crashed the app (EXC_BAD_ACCESS in AVAudioIOUnit's
    /// property listener). A stopped engine holds no microphone and shows no indicator. Audio queue only.
    private func retire(_ engine: AVAudioEngine) {
        retired.append((engine, Date()))
        audioQueue.asyncAfter(deadline: .now() + 10.5) { [weak self] in self?.freeRetiredEngines() }
    }

    private func freeRetiredEngines() {
        guard Date().timeIntervalSince(lastDeviceChange) > 3 else {
            audioQueue.asyncAfter(deadline: .now() + 3.5) { [weak self] in self?.freeRetiredEngines() }
            return
        }
        retired.removeAll { Date().timeIntervalSince($0.at) >= 10 }
    }

    private func closeEngine() {
        teardownEngine()
        lock.withLock { engineOpen = false; signalSeen = false; zerosSince = nil; ring.reset() }
    }

    /// Pull any samples the converter was still holding so the end of the utterance is not dropped.
    private func flushConverter() {
        guard let converter else { return }
        let capacity = AVAudioFrameCount(target.sampleRate * 0.25)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error, let data = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        guard count > 0 else { return }
        lock.withLock { if capturing { _ = accumulator.append(UnsafeBufferPointer(start: data, count: count)) } }
    }

    // MARK: Audio thread

    private func nextSession() -> Int { lock.withLock { sessionValue += 1; return sessionValue } }
    private var currentSession: Int { lock.withLock { sessionValue } }
    private func isCurrent(_ id: Int) -> Bool { currentSession == id }

    private func process(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        // Once the cap is reached nothing more is kept, so nothing more is metered either.
        if lock.withLock({ capturing && accumulator.isFull }) { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if provided {
                inputStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let data = output.int16ChannelData?[0] else { return }
        let count = Int(output.frameLength)
        guard count > 0 else { return }
        // Measure the converted 16-bit samples, so float, 16-bit and 32-bit microphones are all metered.
        let chunk = UnsafeBufferPointer(start: data, count: count)
        let reading = AudioMeter.measure(chunk)
        let hasSignal = DigitalSilence.hasSignal(chunk)
        let outcome = lock.withLock { () -> (capturing: Bool, id: Int, accepted: Int, becameFull: Bool, signalNow: Bool, pausedNow: Bool) in
            if hasSignal { signalSeen = true; zerosSince = nil } else if zerosSince == nil { zerosSince = Date() }
            lastBufferAt = Date()
            guard capturing else {
                ring.append(chunk)
                return (false, 0, 0, false, false, false)
            }
            if firstBufferAt == nil { firstBufferAt = Date() }
            peak = max(peak, reading.peak)
            let result = accumulator.append(chunk)
            let signalNow = hasSignal && (!signalNotified || phonePausedNotified)
            if signalNow { signalNotified = true; phonePausedNotified = false }
            let pausedNow = !phonePausedNotified && isPhonePaused
            if pausedNow { phonePausedNotified = true }
            return (true, captureID, result.accepted, result.becameFull, signalNow, pausedNow)
        }
        guard outcome.capturing else { return }
        if outcome.signalNow {
            Latency.mark("Real microphone sound arrived")
            DispatchQueue.main.async { [weak self] in self?.deliverReady(outcome.id, real: true) }
        }
        if outcome.pausedNow {
            Latency.mark("The iPhone microphone is paused: only zeros are arriving")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(outcome.id) else { return }
                self.onPhonePaused?()
            }
        }
        if outcome.accepted > 0 {
            let level = reading.level
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(outcome.id) else { return }
                self.onLevel?(level)
            }
        }
        if outcome.becameFull {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(outcome.id) else { return }
                self.onCapReached?()
            }
        }
    }
}

/// What the Mac's default microphone is.
enum AudioInputInfo {
    struct Device: Identifiable, Hashable {
        var id: String { uid }; var uid: String; var deviceID: AudioDeviceID; var name: String; var bluetooth: Bool
        /// An iPhone or iPad used as the Mac's microphone (Continuity Camera), over USB or wirelessly.
        var continuity: Bool = false
        /// Bluetooth speakerphone at call quality (8–16 kHz). Slow to start and a poor dictation mic.
        var callQuality: Bool = false
        var sampleRate: Double = 0
        /// Slow to start, so "Keep microphone ready" keeps it open: Bluetooth headsets and Continuity (iPhone) mics.
        var slowToStart: Bool { bluetooth || continuity }
    }

    /// Every device that can record, for the microphone picker.
    static func inputDevices() -> [Device] {
        var size = UInt32(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in inputChannels(id) > 0 ? describe(id) : nil }
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        inputDevices().first { $0.uid == uid }?.deviceID
    }

    /// The chosen microphone when it is connected. With no choice, prefer an iPhone/iPad Continuity mic, then a
    /// full-quality input over a Bluetooth speakerphone, then the system default.
    static func selected(uid: String?) -> Device? {
        let devices = inputDevices()
        let candidates = devices.map {
            MicrophoneCandidate(uid: $0.uid, name: $0.name, bluetooth: $0.bluetooth, continuity: $0.continuity, callQuality: $0.callQuality)
        }
        let fallback = defaultInput()
        guard let picked = MicrophoneChoice.uid(chosen: uid, devices: candidates, defaultUID: fallback?.uid) else { return fallback }
        return devices.first { $0.uid == picked } ?? fallback
    }

    private static func inputChannels(_ device: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func describe(_ device: AudioDeviceID) -> Device? {
        func string(_ selector: AudioObjectPropertySelector) -> String? {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
            return value?.takeRetainedValue() as String?
        }
        guard let uid = string(kAudioDevicePropertyDeviceUID) else { return nil }
        var transport = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        let name = string(kAudioObjectPropertyName) ?? "Microphone"
        let bluetooth = MicrophoneReadiness.isBluetooth(transport: transport)
        let continuity = MicrophoneReadiness.isContinuity(transport: transport, name: name, uid: uid)
        let sampleRate = nominalSampleRate(device)
        let callQuality = MicrophoneReadiness.isCallQuality(bluetooth: bluetooth, sampleRate: sampleRate)
        return Device(uid: uid, deviceID: device, name: name, bluetooth: bluetooth, continuity: continuity, callQuality: callQuality, sampleRate: sampleRate)
    }

    private static func nominalSampleRate(_ device: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    static func defaultInput() -> Device? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else { return nil }

        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        let bluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE

        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name)
        let resolvedName = (name?.takeRetainedValue() as String?) ?? "Microphone"
        return describe(device) ?? Device(uid: "", deviceID: device, name: resolvedName, bluetooth: bluetooth, continuity: MicrophoneReadiness.looksLikePhoneMicrophone(name: resolvedName, uid: ""), callQuality: bluetooth, sampleRate: 0)
    }
}
