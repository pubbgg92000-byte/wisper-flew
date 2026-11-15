import AppKit
import SwiftUI
import AVFoundation
import Speech
import ApplicationServices
import OpenFlowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var dashboardWindow: NSWindow?
    private var overlay: StatusOverlay?
    private let recorder = SpeechRecorder()
    private let cleaner = TextCleaner()
    private lazy var model = AppModel(appSupportURL: Self.appSupportURL)
    private var isRecording = false
    private var shortcutPressedAt: Date?
    private var lastQuickReleaseAt: Date?
    private var pendingSmartStop: DispatchWorkItem?
    private var pendingChordStart: DispatchWorkItem?
    private var chordDown = false
    private var handsFreeLocked = false

    static var appSupportURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenFlow", isDirectory: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureMenu()
        model.onStartStop = { [weak self] in self?.toggleDictation() }
        model.onCancel = { [weak self] in self?.cancelDictation() }
        model.onSettingsChanged = { [weak self] in self?.syncLaunchAtLogin() }
        syncLaunchAtLogin()
        installKeyboardMonitors()
        requestPermissionsIfNeeded()
        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            showDashboard()
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        recorder.cancel()
    }

    private func configureMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "OpenFlow ready")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open OpenFlow…", action: #selector(showDashboard), keyEquivalent: "o")
        menu.addItem(withTitle: "Start Dictation", action: #selector(toggleFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancelFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Paste Last Transcript", action: #selector(pasteLast), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OpenFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        statusItem.menu?.item(at: 1)?.title = isRecording ? "Stop Dictation" : "Start Dictation"
        statusItem.menu?.item(at: 2)?.isEnabled = isRecording
    }

    @objc private func showDashboard() {
        if dashboardWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DashboardView(model: model)))
            window.title = "OpenFlow"
            window.setContentSize(NSSize(width: 820, height: 600))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            dashboardWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    private func installKeyboardMonitors() {
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    private func handle(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, isRecording {
            cancelPendingChord()
            chordDown = false
            cancelDictation()
            return
        }
        if model.settings.shortcutKeyCode == AppSettings.modifiersOnlyKeyCode {
            handleModifiersOnly(event)
            return
        }
        guard event.type == .keyDown || event.type == .keyUp,
              event.keyCode == model.settings.shortcutKeyCode,
              matchesConfiguredModifiers(event.modifierFlags), !event.isARepeat else { return }
        handleShortcutEdge(isKeyDown: event.type == .keyDown)
    }

    private func handleModifiersOnly(_ event: NSEvent) {
        if event.type == .keyDown, !event.isARepeat, !Self.modifierKeyCodes.contains(event.keyCode) {
            cancelPendingChord()
            if chordDown {
                chordDown = false
                if isRecording { cancelDictation() }
            }
            return
        }
        guard event.type == .flagsChanged else { return }
        let exact = ModifierChord(eventFlags: event.modifierFlags).matchesExactly(model.settings.shortcutModifiers)
        if exact {
            guard pendingChordStart == nil, !chordDown else { return }
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.pendingChordStart = nil
                    self.chordDown = true
                    self.handleShortcutEdge(isKeyDown: true)
                }
            }
            pendingChordStart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        } else {
            cancelPendingChord()
            if chordDown {
                chordDown = false
                handleShortcutEdge(isKeyDown: false)
            }
        }
    }

    private func handleShortcutEdge(isKeyDown: Bool) {
        switch model.settings.shortcutMode {
        case .smart: handleSmartShortcut(isKeyDown: isKeyDown)
        case .toggle: if isKeyDown { toggleDictation() }
        case .pushToTalk:
            if isKeyDown, !isRecording { startDictation() }
            if !isKeyDown, isRecording { stopDictation() }
        }
    }

    private func cancelPendingChord() {
        pendingChordStart?.cancel()
        pendingChordStart = nil
    }

    private func matchesConfiguredModifiers(_ flags: NSEvent.ModifierFlags) -> Bool {
        ModifierChord(eventFlags: flags).matchesExactly(model.settings.shortcutModifiers)
    }

    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    private func handleSmartShortcut(isKeyDown: Bool) {
        let now = Date()
        if isKeyDown {
            if handsFreeLocked {
                handsFreeLocked = false
                stopDictation()
                return
            }
            if let released = lastQuickReleaseAt, now.timeIntervalSince(released) <= 0.38 {
                pendingSmartStop?.cancel()
                pendingSmartStop = nil
                lastQuickReleaseAt = nil
                handsFreeLocked = true
                model.stateText = "Continuous listening — press the shortcut again to finish"
                overlay?.update(text: "Continuous", color: .systemRed)
                return
            }
            shortcutPressedAt = now
            if !isRecording { startDictation() }
        } else if !isKeyDown, !handsFreeLocked, isRecording {
            let heldFor = shortcutPressedAt.map { now.timeIntervalSince($0) } ?? 0
            shortcutPressedAt = nil
            if heldFor >= 0.45 {
                stopDictation()
            } else {
                lastQuickReleaseAt = now
                let work = DispatchWorkItem { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.handsFreeLocked else { return }
                        self.lastQuickReleaseAt = nil
                        self.stopDictation()
                    }
                }
                pendingSmartStop?.cancel()
                pendingSmartStop = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }
        }
    }

    private func syncLaunchAtLogin() {
        guard LoginItem.isBundledApp else {
            model.launchAtLoginNote = model.settings.launchAtLogin
                ? "Open at login works from the installed OpenFlow app. Run ./scripts/install.sh, then open ~/Applications/OpenFlow.app."
                : nil
            return
        }
        do {
            try LoginItem.apply(enabled: model.settings.launchAtLogin)
            if model.settings.launchAtLogin, LoginItem.needsApproval {
                model.launchAtLoginNote = "Allow OpenFlow in System Settings → General → Login Items."
            } else {
                model.launchAtLoginNote = nil
                if model.settings.launchAtLogin {
                    if model.stateText == "Ready" { model.stateText = "Ready — opens when you log in" }
                } else if model.stateText == "Ready — opens when you log in" {
                    model.stateText = "Ready"
                }
            }
        } catch {
            model.launchAtLoginNote = "Could not update login item: \(error.localizedDescription)"
        }
    }

    private func requestPermissionsIfNeeded() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in } }
    }

    @objc private func toggleFromMenu() { toggleDictation() }
    @objc private func cancelFromMenu() { cancelDictation() }
    private func toggleDictation() { isRecording ? stopDictation() : startDictation() }

    private func startDictation() {
        guard !isRecording else { return }
        do {
            try recorder.start(localeIdentifier: model.settings.localeIdentifier)
            isRecording = true; model.isRecording = true; model.stateText = "Listening — press Escape to cancel"
            statusItem.button?.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "OpenFlow recording")
            overlay = StatusOverlay(text: "Listening…  Esc to cancel", color: .systemRed); overlay?.show(); refreshMenu()
            if model.settings.soundEnabled { NSSound(named: "Tink")?.play() }
        } catch { showError("Could not start dictation", detail: error.localizedDescription) }
    }

    private func stopDictation() {
        guard isRecording else { return }
        isRecording = false; model.isRecording = false; model.stateText = "Processing locally…"
        overlay?.update(text: "Processing…", color: .systemBlue)
        statusItem.button?.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "OpenFlow processing")
        refreshMenu()
        recorder.stop { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let raw): await self.finish(raw)
                case .failure(let error): self.model.stateText = "Transcription failed"; self.showError("Transcription failed", detail: error.localizedDescription)
                }
                self.resetVisualState()
            }
        }
    }

    private func cancelDictation() {
        guard isRecording else { return }
        pendingSmartStop?.cancel(); pendingSmartStop = nil; handsFreeLocked = false; lastQuickReleaseAt = nil
        recorder.cancel(); isRecording = false; model.isRecording = false; model.stateText = "Dictation cancelled"; resetVisualState()
    }

    private func finish(_ raw: String) async {
        let settings = model.settings
        let output = settings.cleanupEnabled ? cleaner.clean(raw, dictionary: settings.dictionary, snippets: settings.snippets) : raw
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { model.stateText = "No speech recognized"; return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(output, forType: .string)
        UserDefaults.standard.set(output, forKey: "lastTranscript")
        await model.appendHistory(raw: raw, cleaned: output)
        model.stateText = settings.automaticPaste ? "Inserted text" : "Copied transcript"
        if settings.automaticPaste { pasteClipboard() }
        if settings.soundEnabled { NSSound(named: "Pop")?.play() }
    }

    private func pasteClipboard() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand; down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
    }

    private func resetVisualState() {
        overlay?.dismiss(); overlay = nil
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "OpenFlow ready"); refreshMenu()
    }

    private func showError(_ message: String, detail: String) {
        let alert = NSAlert(); alert.messageText = message; alert.informativeText = detail; alert.alertStyle = .warning; alert.runModal()
    }

    @objc private func pasteLast() {
        guard let value = UserDefaults.standard.string(forKey: "lastTranscript"), !value.isEmpty else { return }
        model.copy(value); pasteClipboard()
    }
}

final class SpeechRecorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var completion: ((Result<String, Error>) -> Void)?
    private var bestText = ""
    private let lock = NSLock()

    func start(localeIdentifier: String) throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw OpenFlowError.permission("Enable Speech Recognition in System Settings → Privacy & Security.") }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw OpenFlowError.permission("Enable Microphone access in System Settings → Privacy & Security.") }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)), recognizer.isAvailable else { throw OpenFlowError.unavailable("The selected language is not currently available.") }
        guard recognizer.supportsOnDeviceRecognition else { throw OpenFlowError.unavailable("Install the macOS dictation language pack for this language. OpenFlow refuses cloud recognition.") }
        let request = SFSpeechAudioBufferRecognitionRequest(); request.shouldReportPartialResults = true; request.requiresOnDeviceRecognition = true
        self.request = request; lock.withLock { bestText = "" }
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result { self.lock.withLock { self.bestText = result.bestTranscription.formattedString } }
            if let error { self.complete(.failure(error)) }
            else if result?.isFinal == true { self.complete(.success(self.lock.withLock { self.bestText })) }
        }
        let input = engine.inputNode; let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.request?.append(buffer)
        }
        engine.prepare(); try engine.start()
    }

    func stop(completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion; stopAudio(); request?.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.completion != nil else { return }
            let text = self.lock.withLock { self.bestText }
            self.complete(text.isEmpty ? .failure(OpenFlowError.noSpeech) : .success(text))
        }
    }

    func cancel() { completion = nil; stopAudio(); task?.cancel(); task = nil; request = nil; lock.withLock { bestText = "" } }
    private func stopAudio() { if engine.isRunning { engine.stop() }; engine.inputNode.removeTap(onBus: 0) }
    private func complete(_ result: Result<String, Error>) {
        guard let completion else { return }; self.completion = nil; task?.cancel(); task = nil; request = nil
        DispatchQueue.main.async { completion(result) }
    }
}

extension ModifierChord {
    init(eventFlags: NSEvent.ModifierFlags) {
        var chord: ModifierChord = []
        if eventFlags.contains(.command) { chord.insert(.command) }
        if eventFlags.contains(.option) { chord.insert(.option) }
        if eventFlags.contains(.control) { chord.insert(.control) }
        if eventFlags.contains(.shift) { chord.insert(.shift) }
        self = chord
    }
}

enum OpenFlowError: LocalizedError {
    case permission(String), unavailable(String), noSpeech
    var errorDescription: String? {
        switch self { case .permission(let text), .unavailable(let text): text; case .noSpeech: "No speech was recognized. Check your microphone and try again." }
    }
}

@MainActor
final class StatusOverlay {
    private let window: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    private var timer: Timer?
    private let startedAt = Date()
    private var baseText = "Listening"
    init(text: String, color: NSColor) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 64), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = .floating; window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 320, height: 64)); visual.material = .hudWindow; visual.state = .active; visual.wantsLayer = true; visual.layer?.cornerRadius = 22
        dot.frame = NSRect(x: 20, y: 25, width: 14, height: 14); dot.wantsLayer = true; dot.layer?.cornerRadius = 7; visual.addSubview(dot)
        label.alignment = .left; label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold); label.frame = NSRect(x: 48, y: 17, width: 250, height: 30); visual.addSubview(label); window.contentView = visual
        update(text: text, color: color)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTimer() }
        }
    }
    func show() { if let screen = NSScreen.main { let frame = screen.visibleFrame; window.setFrameOrigin(NSPoint(x: frame.midX - 160, y: frame.minY + 44)) }; window.orderFrontRegardless() }
    func update(text: String, color: NSColor) {
        baseText = text.hasPrefix("Processing") ? "Processing" : (text.hasPrefix("Continuous") ? "Continuous" : "Listening")
        label.textColor = .labelColor; dot.layer?.backgroundColor = color.cgColor
        if baseText == "Processing" { timer?.invalidate(); timer = nil; label.stringValue = "Processing locally…" }
        else { refreshTimer() }
    }
    private func refreshTimer() {
        let seconds = max(0, Int(Date().timeIntervalSince(startedAt)))
        label.stringValue = String(format: "%@   %02d:%02d     Esc to cancel", baseText, seconds / 60, seconds % 60)
        dot.alphaValue = 0.55 + 0.45 * CGFloat((sin(Date().timeIntervalSince1970 * 5) + 1) / 2)
    }
    func dismiss() { timer?.invalidate(); timer = nil; window.orderOut(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
