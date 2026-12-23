import AppKit
import SwiftUI
import AVFoundation
import Speech
import Combine
import OpenFlowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var startItem: NSMenuItem?
    private var cancelItem: NSMenuItem?
    private var retryItem: NSMenuItem?
    private var pasteLastItem: NSMenuItem?
    private var fixLastItem: NSMenuItem?
    private var micStatusItem: NSMenuItem?
    private var keepReadyItem: NSMenuItem?
    private var micActionItem: NSMenuItem?
    private var stageObservers: [AnyCancellable] = []
    private var dashboardWindow: NSWindow?
    private lazy var model = AppModel(appSupportURL: Self.appSupportURL)
    private lazy var controller = DictationController(model: model)
    private let hotkeys = HotkeyMonitor()
    private var permissionTimer: Timer?
    private var permissionTick = 0
    private var lastSettings: AppSettings?

    static var appSupportURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenFlow", isDirectory: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Latency.logLaunch("Launch: didFinishLaunching entered")
        NSApp.setActivationPolicy(.accessory)
        configureMenu()
        model.onStartStop = { [weak self] in self?.controller.toggleFromUI() }
        model.onCancel = { [weak self] in self?.controller.cancelFromUI() }
        model.onRetry = { [weak self] in self?.controller.retryLastTake() }
        model.onDiscardRetry = { [weak self] in self?.controller.discardRetry() }
        model.onReleaseMicrophone = { [weak self] in self?.controller.releaseMicrophone() }
        model.onWarmUpMicrophone = { [weak self] in self?.controller.warmUpMicrophone() }
        model.requestDashboard = { [weak self] in self?.showDashboard() }
        model.onStartPractice = { [weak self] onLevel, onError in
            self?.controller.startPracticeRecording(onLevel: onLevel, onError: onError) ?? false
        }
        model.onStopPractice = { [weak self] expected, completion in
            self?.controller.stopPracticeRecording(expected: expected, completion: completion)
        }
        model.onCancelPractice = { [weak self] in self?.controller.cancelPracticeRecording() }
        model.onShortcutRecording = { [weak self] recording in self?.hotkeys.isPaused = recording }
        model.onSettingsChanged = { [weak self] in self?.settingsChanged() }
        lastSettings = model.settings
        // The menu bar reads the same published stage as Home.
        stageObservers = [
            model.$stage.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshMenu() },
            model.$retryAvailable.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshMenu() },
            model.$history.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshMenu() },
            model.$microphoneStatus.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshMenu() },
            model.$settings.receive(on: RunLoop.main).sink { [weak self] _ in self?.refreshMenu() }
        ]
        syncLaunchAtLogin()
        startHotkeys()
        // Build the overlay window and the audio objects now, so the first shortcut press is as fast as later ones.
        controller.prewarm()
        requestPermissionsIfNeeded()
        // Each refresh is four round trips to the system's privacy service, on the main thread. The dashboard is
        // the only thing that shows the result, and opening it refreshes too, so poll fast only while it is visible.
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.permissionTick += 1
                let dashboardVisible = self.dashboardWindow?.isVisible ?? false
                if dashboardVisible || self.permissionTick % 5 == 0 { self.model.refreshPermissions() }
            }
        }
        let needsSetup = !SystemPermission.accessibilityTrusted || !SystemPermission.inputMonitoringGranted || !SystemPermission.microphoneGranted
        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") || needsSetup {
            showDashboard()
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        }
        Latency.logLaunch("Launch: ready (menu bar item, shortcut listener)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys.stop()
        controller.cancelFromUI()
    }

    private func startHotkeys() {
        hotkeys.settingsProvider = { [weak self] in self?.model.settings ?? AppSettings() }
        hotkeys.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .holdDown(let command): Latency.logEventLag(self.hotkeys.lastEventLag, key: "Trigger"); self.controller.triggerDown(commandModifierHeld: command)
            case .holdUp: self.controller.triggerUp()
            case .commandUpgrade: self.controller.commandModifierChanged(true)
            case .holdAborted: self.controller.otherKeyPressed()
            case .handsFreeToggle: self.controller.handsFreeToggle()
            case .cancel: self.controller.escape()
            case .otherKey: self.controller.otherKeyPressed()
            }
        }
        hotkeys.onTapStatusChanged = { [weak self] active in self?.model.shortcutListenerActive = active }
        hotkeys.start()
        model.shortcutListenerActive = hotkeys.isUsingEventTap
    }

    private func settingsChanged() {
        let old = lastSettings
        lastSettings = model.settings
        if old?.shortcuts != model.settings.shortcuts || old?.commandModeEnabled != model.settings.commandModeEnabled
            || old?.shortcutMode != model.settings.shortcutMode {
            hotkeys.resetTriggerState()
            controller.resetShortcutState()
        }
        if old?.launchAtLogin != model.settings.launchAtLogin { syncLaunchAtLogin() }
        if old?.keepMicrophoneReady != model.settings.keepMicrophoneReady
            || old?.keepMicrophoneReadyMinutes != model.settings.keepMicrophoneReadyMinutes
            || old?.inputDeviceUID != model.settings.inputDeviceUID {
            controller.applyMicrophoneSettings()
        }
    }

    // MARK: Menu

    private func configureMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "OpenFlow ready")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open OpenFlow…", action: #selector(showDashboard), keyEquivalent: "o")
        startItem = menu.addItem(withTitle: "Start Dictation", action: #selector(toggleFromMenu), keyEquivalent: "")
        cancelItem = menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancelFromMenu), keyEquivalent: "")
        retryItem = menu.addItem(withTitle: "Retry Last Recording", action: #selector(retryFromMenu), keyEquivalent: "")
        pasteLastItem = menu.addItem(withTitle: "Paste Last Transcript", action: #selector(pasteLast), keyEquivalent: "")
        fixLastItem = menu.addItem(withTitle: "Fix Last Dictation…", action: #selector(fixLastDictation), keyEquivalent: "")
        menu.addItem(.separator())
        micStatusItem = menu.addItem(withTitle: "Mic: Off", action: nil, keyEquivalent: "")
        micStatusItem?.isEnabled = false
        keepReadyItem = menu.addItem(withTitle: "Keep Microphone Ready", action: #selector(toggleKeepReady), keyEquivalent: "")
        micActionItem = menu.addItem(withTitle: "Warm Up Mic", action: #selector(micAction), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OpenFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        let stage = model.stage
        startItem?.title = stage == .listening ? "Stop Dictation" : "Start Dictation"
        startItem?.isEnabled = !stage.isBusy
        cancelItem?.isEnabled = stage.isActive
        retryItem?.isHidden = !model.retryAvailable
        retryItem?.isEnabled = model.retryAvailable && stage == .idle
        pasteLastItem?.isEnabled = stage == .idle
        fixLastItem?.isEnabled = stage == .idle && !model.history.isEmpty
        let mic = model.microphoneStatus
        micStatusItem?.title = model.microphoneStatusTitle
        keepReadyItem?.state = model.settings.keepMicrophoneReady ? .on : .off
        micActionItem?.title = mic.canRelease ? "Release Mic Now" : "Warm Up Mic"
        micActionItem?.isHidden = !(mic.canRelease || mic.canWarmUp)
        micActionItem?.isEnabled = stage == .idle
        let symbol: String
        switch stage {
        case .idle: symbol = "waveform"
        case .listening: symbol = "waveform.circle.fill"
        case .transcribing, .refining, .inserting: symbol = "ellipsis.circle"
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "OpenFlow — \(stage.label)")
    }

    @objc func showDashboard() {
        if dashboardWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DashboardView(model: model)))
            window.title = "OpenFlow"
            window.setContentSize(NSSize(width: 860, height: 640))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.center()
            dashboardWindow = window
        }
        model.refreshPermissions()
        model.refreshKeys()
        NSApp.activate(ignoringOtherApps: true)
        dashboardWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleFromMenu() { controller.toggleFromUI() }
    @objc private func cancelFromMenu() { controller.cancelFromUI() }

    @objc private func retryFromMenu() { controller.retryLastTake() }

    @objc private func toggleKeepReady() { model.settings.keepMicrophoneReady.toggle() }
    @objc private func micAction() {
        if model.microphoneStatus.canRelease { controller.releaseMicrophone() } else { controller.warmUpMicrophone() }
    }

    @objc private func pasteLast() { controller.pasteLastTranscript() }
    @objc private func fixLastDictation() { model.openFixLastDictation() }

    // MARK: Login item & permissions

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
            }
        } catch {
            model.launchAtLoginNote = "Could not update login item: \(error.localizedDescription)"
        }
    }

    private func requestPermissionsIfNeeded() {
        if SystemPermission.microphoneUndetermined {
            SystemPermission.requestMicrophone { _ in Task { @MainActor in self.model.refreshPermissions() } }
        }
        // Speech is only needed for the on-device fallback; ask only when it will be used.
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined, model.effectiveProvider == .appleOnDevice || model.settings.appleSpeechFallback {
            SystemPermission.requestSpeech { Task { @MainActor in self.model.refreshPermissions() } }
        }
        if !SystemPermission.inputMonitoringGranted { SystemPermission.requestInputMonitoring() }
    }
}
