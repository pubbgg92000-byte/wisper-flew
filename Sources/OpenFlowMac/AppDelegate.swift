import AppKit
import SwiftUI
import AVFoundation
import Speech
import OpenFlowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var toggleItem: NSMenuItem?
    private var cancelItem: NSMenuItem?
    private var retryItem: NSMenuItem?
    private var dashboardWindow: NSWindow?
    private lazy var model = AppModel(appSupportURL: Self.appSupportURL)
    private lazy var controller = DictationController(model: model)
    private let hotkeys = HotkeyMonitor()
    private var permissionTimer: Timer?
    private var lastSettings: AppSettings?

    static var appSupportURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenFlow", isDirectory: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        configureMenu()
        model.onStartStop = { [weak self] in self?.controller.toggleFromUI() }
        model.onCancel = { [weak self] in self?.controller.cancelFromUI() }
        model.onRetryFailedAudio = { [weak self] in self?.controller.retryFailedAudio() }
        model.onDiscardFailedAudio = { [weak self] in self?.controller.discardFailedAudio() }
        model.onFailedAudioChanged = { [weak self] in self?.refreshMenu() }
        model.requestDashboard = { [weak self] in self?.showDashboard() }
        model.onShortcutRecording = { [weak self] recording in self?.hotkeys.isPaused = recording }
        model.onSettingsChanged = { [weak self] in self?.settingsChanged() }
        lastSettings = model.settings
        controller.onPhaseChange = { [weak self] _ in self?.refreshMenu() }
        syncLaunchAtLogin()
        startHotkeys()
        requestPermissionsIfNeeded()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.refreshPermissions() }
        }
        let needsSetup = !SystemPermission.accessibilityTrusted || !SystemPermission.inputMonitoringGranted || !SystemPermission.microphoneGranted
        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") || needsSetup {
            showDashboard()
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys.stop()
        controller.shutdown()
    }

    private func startHotkeys() {
        hotkeys.settingsProvider = { [weak self] in self?.model.settings ?? AppSettings() }
        hotkeys.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .holdDown(let command): self.controller.triggerDown(commandModifierHeld: command)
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
    }

    // MARK: Menu

    private func configureMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: DictationPhase.idle.menuBarSymbol, accessibilityDescription: "OpenFlow: Ready")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open OpenFlow…", action: #selector(showDashboard), keyEquivalent: "o")
        toggleItem = menu.addItem(withTitle: "Start Dictation", action: #selector(toggleFromMenu), keyEquivalent: "")
        cancelItem = menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancelFromMenu), keyEquivalent: "")
        retryItem = menu.addItem(withTitle: "Retry Failed Dictation", action: #selector(retryFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Paste Last Transcript", action: #selector(pasteLast), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OpenFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        statusItem.menu = menu
        refreshMenu()
    }

    /// The menu bar shows the same phase as Home: both read `model.phase`.
    private func refreshMenu() {
        let phase = model.phase
        toggleItem?.title = phase.isListening ? "Stop Dictation" : (phase.isProcessing ? "\(phase.title)…" : "Start Dictation")
        toggleItem?.isEnabled = !phase.isProcessing
        cancelItem?.isEnabled = phase != .idle
        retryItem?.isHidden = model.failedAudio == nil
        retryItem?.isEnabled = phase == .idle
        statusItem.button?.image = NSImage(systemSymbolName: phase.menuBarSymbol, accessibilityDescription: "OpenFlow: \(phase.title)")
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
    @objc private func retryFromMenu() { controller.retryFailedAudio() }
    @objc private func pasteLast() { controller.pasteLastTranscript() }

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
