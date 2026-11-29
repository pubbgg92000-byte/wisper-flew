import AppKit
import SwiftUI
import AVFoundation
import Speech
import OpenFlowCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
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
        model.onRetry = { [weak self] in self?.controller.retryFailedTake() }
        model.refreshInputDevices()
        model.refreshFailedTake()
        model.requestDashboard = { [weak self] in self?.showDashboard() }
        model.onShortcutRecording = { [weak self] recording in self?.hotkeys.isPaused = recording }
        model.onSettingsChanged = { [weak self] in self?.settingsChanged() }
        lastSettings = model.settings
        controller.onPhaseChange = { [weak self] _ in self?.refreshMenu() }
        controller.onStatusChange = { [weak self] in self?.refreshMenu() }
        syncLaunchAtLogin()
        startHotkeys()
        requestPermissionsIfNeeded()
        controller.prepareMicrophone()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.refreshPermissions()
                self?.model.refreshInputDevices()
                self?.hotkeys.ensureListening()
                self?.controller.prepareMicrophone()
            }
        }
        let needsSetup = !SystemPermission.accessibilityTrusted || !SystemPermission.inputMonitoringGranted || !SystemPermission.microphoneGranted
        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") || needsSetup {
            showDashboard()
            UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeys.stop()
        controller.cancelFromUI()
        controller.shutdownMicrophone()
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
        if old?.inputDeviceUniqueID != model.settings.inputDeviceUniqueID { controller.prepareMicrophone() }
    }

    // MARK: Menu

    private func configureMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "OpenFlow ready")
        let menu = NSMenu()
        let status = menu.addItem(withTitle: model.stateText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open OpenFlow…", action: #selector(showDashboard), keyEquivalent: "o")
        menu.addItem(withTitle: "Start Dictation", action: #selector(toggleFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancelFromMenu), keyEquivalent: "")
        menu.addItem(withTitle: "Paste Last Transcript", action: #selector(pasteLast), keyEquivalent: "")
        menu.addItem(withTitle: "Retry Failed Recording", action: #selector(retryFailed), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit OpenFlow", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.autoenablesItems = false
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        let phase = controller.phase
        let missingMicrophone = phase == .idle && (
            model.stateText == DictationMicrophoneGate.missingStatusMessage
                || model.stateText == DictationMicrophoneGate.disconnectedStatusMessage
        )
        statusItem.menu?.item(at: 0)?.title = model.stateText
        statusItem.button?.toolTip = model.stateText
        // 0 status, 1 separator, 2 Open, 3 Start, 4 Cancel, 5 Paste, 6 Retry
        statusItem.menu?.item(at: 3)?.title = phase == .recording ? "Stop Dictation" : "Start Dictation"
        statusItem.menu?.item(at: 3)?.isEnabled = phase != .processing
        statusItem.menu?.item(at: 4)?.isEnabled = phase != .idle
        statusItem.menu?.item(at: 6)?.isEnabled = phase == .idle && FailedTakeStore.fileExists(in: model.supportDirectory)
        let symbol: String
        if missingMicrophone {
            symbol = "mic.slash"
        } else {
            switch phase {
            case .idle: symbol = "waveform"
            case .recording: symbol = "waveform.circle.fill"
            case .processing: symbol = "ellipsis.circle"
            }
        }
        let description: String
        if model.stateText == DictationMicrophoneGate.disconnectedStatusMessage {
            description = "OpenFlow microphone disconnected"
        } else if missingMicrophone {
            description = "OpenFlow microphone not connected"
        } else {
            description = "OpenFlow"
        }
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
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

    @objc private func retryFailed() { controller.retryFailedTake() }

    @objc private func pasteLast() {
        guard let value = UserDefaults.standard.string(forKey: SessionDefaults.lastTranscriptKey), !value.isEmpty else { return }
        _ = TextInserter().insert(value, autoPaste: true, restoreClipboard: model.settings.restoreClipboard)
    }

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
