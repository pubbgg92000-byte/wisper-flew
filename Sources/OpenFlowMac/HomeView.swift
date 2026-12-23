import SwiftUI
import OpenFlowCore

struct HomeView: View {
    @ObservedObject var model: AppModel
    @State private var resetMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: stageSymbol)
                    .font(.system(size: 60))
                    .foregroundStyle(model.stage == .listening ? Color.red : (model.stage.isBusy ? Color.orange : Color.accentColor))
                    .accessibilityLabel(model.stage.label)
                Text(model.stage.headline).font(.largeTitle.bold())
                Text(model.stateText).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button(buttonTitle) { model.onStartStop?() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(model.stage.isBusy)
                    if !model.history.isEmpty && model.stage == .idle {
                        Button("Fix Last Dictation…") { model.openFixLastDictation() }
                            .controlSize(.large)
                            .help("Edit your last dictation in History to teach OpenFlow any misheard words (works in VS Code, Warp and every app).")
                    }
                }
                if model.retryAvailable { retryBanner }

                howTo
                Label(model.engineSummary, systemImage: model.effectiveProvider == .appleOnDevice ? "lock.laptopcomputer" : "cloud")
                    .font(.callout).foregroundStyle(.secondary)

                if model.phoneAttachedWithoutMic { phoneMicMissingBanner }
                if model.inputIsSlowToStart && !model.settings.keepMicrophoneReady { bluetoothMicBanner }
                if needsAttention { attentionBanner }
                if model.settings.shortcuts.pushToTalk.modifiers.contains(.fn) && !globeOK { globeBanner }
                permissionGrid
                signingNote
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }

    private var phoneMicMissingBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("iPhone is plugged in, but its microphone is not available", systemImage: "iphone.slash")
                .font(.headline).foregroundStyle(.orange)
            Text("Unlock the iPhone, keep Bluetooth on, and reconnect Continuity Camera. If you previously disconnected it, unplug the cable and plug it back in. OpenFlow will then use the iPhone microphone automatically.")
                .font(.callout)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    private var bluetoothMicBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(model.inputIsBluetooth ? "Your microphone is Bluetooth (\(model.inputDeviceName ?? "headset"))" : "Your microphone is an iPhone (\(model.inputDeviceName ?? "iPhone"))", systemImage: model.inputIsBluetooth ? "headphones" : "iphone")
                .font(.headline).foregroundStyle(.orange)
            Text((model.inputIsBluetooth ? "A Bluetooth headset needs about a second to switch to its microphone, so the first words you say right after pressing the shortcut can be lost. \"Keep microphone ready\" keeps it awake between dictations. Trade-offs: the macOS orange microphone indicator stays on, and the headset's sound drops to call quality while it is open." : "An iPhone used as the Mac's microphone needs about a second to start, so the first words you say right after pressing the shortcut can be lost. \"Keep microphone ready\" keeps it open between dictations. Trade-off: the macOS orange microphone indicator stays on."))
                .font(.callout)
            HStack {
                Button("Turn on Keep microphone ready") { model.settings.keepMicrophoneReady = true }
                Text("It closes by itself after \(model.settings.keepMicrophoneReadyMinutes) idle minutes. Change this in Settings.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    private var stageSymbol: String {
        switch model.stage {
        case .idle: "waveform.circle"
        case .listening: "waveform.circle.fill"
        case .transcribing, .refining, .inserting: "ellipsis.circle"
        }
    }

    private var buttonTitle: String {
        switch model.stage {
        case .idle: "Start Dictation"
        case .listening: "Stop Dictation"
        case .transcribing, .refining, .inserting: model.stage.label
        }
    }

    private var retryBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("The last recording could not be transcribed", systemImage: "arrow.clockwise.circle.fill")
                .font(.headline).foregroundStyle(.orange)
            Text("OpenFlow kept that one recording on this Mac so you do not have to say it again. It is deleted after a successful retry, when you discard it, cancel, or start a new dictation.")
                .font(.callout)
            HStack {
                Button("Retry transcription") { model.onRetry?() }
                    .disabled(model.stage != .idle)
                Button("Discard recording", role: .destructive) { model.onDiscardRetry?() }
            }
        }
        .padding(14)
        .frame(maxWidth: 640, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private var howTo: some View {
        let s = model.settings
        let key = ShortcutText.trigger(s)
        return VStack(alignment: .leading, spacing: 6) {
            switch s.shortcutMode {
            case .smart:
                row("hand.tap", "Hold **\(key)**, speak, let go → text appears where your cursor is")
                row("lock", "Double-tap **\(key)** for hands-free, press **\(key)** again to finish")
            case .toggle:
                row("hand.tap", "Press **\(key)** to start, press **\(key)** again to insert")
            case .pushToTalk:
                row("hand.tap", "Hold **\(key)** while speaking; release to insert")
            }
            if s.commandModeEnabled {
                row("wand.and.stars", "Select text, hold **\(ShortcutText.commandChord(s))** and say an edit (“make this more formal”)")
            }
            if let handsFree = ShortcutText.handsFree(s) {
                row("lock.open", "Press **\(handsFree)** to start hands-free, press it again to insert")
            }
            row("escape", "**\(ShortcutText.cancel(s))** cancels")
        }
        .padding(14)
        .frame(maxWidth: 560, alignment: .leading)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        Label { Text(text) } icon: { Image(systemName: symbol).frame(width: 20) }
    }

    private var needsAttention: Bool {
        !model.accessibilityTrusted || !model.inputMonitoringGranted || !model.microphoneGranted || model.permissionWarning != nil
    }

    private var globeOK: Bool {
        _ = model.permissionRevision
        return SystemPermission.globeKeyDoesNothing
    }

    private var globeBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Set the 🌐 Globe key to “Do Nothing”", systemImage: "globe")
                .font(.headline).foregroundStyle(.orange)
            Text("macOS currently also uses Fn/🌐 for emoji, input sources or its own dictation. In System Settings → Keyboard, set “Press 🌐 key to” → “Do Nothing”, or pick Right Option as the dictation key in Settings.")
                .font(.callout)
            HStack {
                Button("Open Keyboard Settings") { SystemPermission.openKeyboardSettings() }
                Button("Use Right Option instead") {
                    model.settings.shortcuts.pushToTalk = KeyShortcut(modifiers: .rightOption)
                    model.settings.shortcuts.command = KeyShortcut(modifiers: [.rightOption, .rightShift])
                }
                Button("Re-check") { model.permissionRevision += 1 }
            }
        }
        .padding(14)
        .frame(maxWidth: 640, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private var attentionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("OpenFlow needs permissions to work everywhere", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.orange)
            if !model.inputMonitoringGranted {
                Text("• Input Monitoring is off, so the \(ShortcutText.trigger(model.settings)) shortcut can’t be heard outside OpenFlow.")
            }
            if !model.accessibilityTrusted {
                Text("• Accessibility is off, so OpenFlow can’t paste into other apps (text is copied to the clipboard instead) or read which app you’re in.")
            }
            if !model.microphoneGranted { Text("• Microphone access is off.") }
            Text("If a switch already looks ON in System Settings, it belongs to an older build: select OpenFlow, remove it with “–”, then add ~/Applications/OpenFlow.app again (or use “Reset stale grants” below) and relaunch.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: 640, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private var permissionGrid: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                PermissionCard(title: "Microphone", detail: "Records only while dictating", granted: model.microphoneGranted, actionTitle: "Allow") {
                    if SystemPermission.microphoneUndetermined {
                        SystemPermission.requestMicrophone { _ in Task { @MainActor in model.refreshPermissions() } }
                    } else { SystemPermission.openMicrophoneSettings() }
                }
                PermissionCard(title: "Accessibility", detail: "Paste text & read the active app", granted: model.accessibilityTrusted, actionTitle: "Open Settings") {
                    SystemPermission.requestAccessibility()
                    SystemPermission.openAccessibilitySettings()
                }
                PermissionCard(title: "Input Monitoring", detail: "Hear the shortcut in any app", granted: model.inputMonitoringGranted, actionTitle: "Open Settings") {
                    SystemPermission.requestInputMonitoring()
                    SystemPermission.openInputMonitoringSettings()
                }
                PermissionCard(title: "Speech (optional)", detail: "On-device fallback without a key", granted: model.speechGranted, actionTitle: "Allow") {
                    SystemPermission.requestSpeech { Task { @MainActor in model.refreshPermissions() } }
                    SystemPermission.openSpeechSettings()
                }
            }
            HStack {
                Text(model.shortcutListenerActive ? "Shortcut listener: active" : "Shortcut listener: limited (grant Input Monitoring)")
                    .font(.caption).foregroundStyle(model.shortcutListenerActive ? Color.secondary : Color.orange)
                Spacer()
                Button("Reset stale grants") {
                    resetMessage = SystemPermission.resetStaleGrants()
                        ? "Old grants cleared. Click “Open Settings” on each card and turn OpenFlow on again, then quit and reopen OpenFlow."
                        : "Couldn’t reset automatically. Remove OpenFlow from the lists in System Settings and add it again."
                    SystemPermission.requestAccessibility()
                    SystemPermission.requestInputMonitoring()
                }
                .help("Clears this app's Accessibility and Input Monitoring entries so macOS asks again for the current build.")
            }
            if let resetMessage { Text(resetMessage).font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: 760)
    }

    private var signingNote: some View {
        let signing = SystemPermission.signingSummary
        return Text(signing.isAdHoc
            ? "This build is ad-hoc signed, so macOS forgets its permissions after every rebuild. See README → “Stable signing”."
            : "Signed with “\(signing.description)”, so permissions survive rebuilds.")
            .font(.footnote).foregroundStyle(signing.isAdHoc ? Color.orange : Color.secondary)
    }
}

private struct PermissionCard: View {
    let title: String
    let detail: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .accessibilityLabel(granted ? "Granted" : "Not granted")
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if granted {
                Text("Granted").font(.caption.bold()).foregroundStyle(.green)
            } else {
                Button(actionTitle, action: action)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 120).padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}
