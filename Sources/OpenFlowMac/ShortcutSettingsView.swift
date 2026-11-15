import AppKit
import SwiftUI
import OpenFlowCore

/// Captures one shortcut from the keyboard while the Settings window is focused.
@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published private(set) var recording: ShortcutAction?
    /// Modifiers currently held, for a live preview.
    @Published private(set) var live: ModifierKeys = []

    var onPauseGlobalShortcuts: ((Bool) -> Void)?
    private var monitor: Any?
    private var capture = ShortcutCapture()
    private var completion: ((KeyShortcut) -> Void)?

    func start(_ action: ShortcutAction, completion: @escaping (KeyShortcut) -> Void) {
        stop()
        recording = action
        live = []
        capture = ShortcutCapture()
        self.completion = completion
        onPauseGlobalShortcuts?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return nil   // swallow keys while recording
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording != nil { onPauseGlobalShortcuts?(false) }
        recording = nil
        live = []
        completion = nil
    }

    private func handle(_ event: NSEvent) {
        let result: ShortcutCapture.Result?
        switch event.type {
        case .flagsChanged:
            let pressed = ModifierKeys(eventFlags: UInt64(event.modifierFlags.rawValue))
            live = pressed
            result = capture.flagsChanged(pressed)
        case .keyDown:
            guard !event.isARepeat else { return }
            result = capture.keyDown(event.keyCode)
        default:
            result = nil
        }
        switch result {
        case .recorded(let shortcut):
            let completion = self.completion
            stop()
            completion?(shortcut)
        case .aborted:
            stop()
        case nil:
            break
        }
    }
}

struct KeyCapChips: View {
    let labels: [String]
    var dimmed = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(labels.enumerated()), id: \.offset) { _, label in
                Text(label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: 1)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.4)))
            }
        }
        .opacity(dimmed ? 0.6 : 1)
        .accessibilityElement(children: .combine)
    }
}

struct ShortcutRow: View {
    let action: ShortcutAction
    let detail: String
    let shortcut: KeyShortcut?
    /// Shown instead of chips when `shortcut` is nil (hands-free "double-tap").
    var placeholder: String? = nil
    let defaultValue: KeyShortcut?
    let warnings: [ShortcutWarning]
    @ObservedObject var recorder: ShortcutRecorder
    let set: (KeyShortcut?) -> Void
    var extraButton: (title: String, action: () -> Void)? = nil

    private var isRecording: Bool { recorder.recording == action }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(action.title)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                recorderField
                if let extraButton, !isRecording {
                    Button(extraButton.title, action: extraButton.action).controlSize(.small)
                }
                Button {
                    recorder.stop()
                    set(defaultValue)
                } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.borderless)
                .help("Reset to default")
                .disabled(shortcut == defaultValue)
            }
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning.message, systemImage: warning.severity == .conflict ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(warning.severity == .conflict ? Color.red : Color.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private var recorderField: some View {
        Button {
            if isRecording { recorder.stop() } else { recorder.start(action) { set($0) } }
        } label: {
            HStack(spacing: 6) {
                if isRecording {
                    if recorder.live.isEmpty {
                        Text("Press keys… (Esc to cancel)").foregroundStyle(Color.accentColor)
                    } else {
                        KeyCapChips(labels: recorder.live.chipLabels(sideSpecific: recorder.live.keyCount == 1), dimmed: true)
                    }
                } else if let shortcut {
                    KeyCapChips(labels: shortcut.chipLabels)
                } else {
                    Text(placeholder ?? "Click to record").foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 190, minHeight: 26)
            .padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isRecording ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isRecording ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isRecording ? "Press the key or combination you want. Esc cancels." : "Click, then press the key or combination you want")
        .accessibilityLabel("\(action.title): \(shortcut?.displayString ?? placeholder ?? "not set"). Click to record a new shortcut.")
    }
}

struct ShortcutSettingsSection: View {
    @ObservedObject var model: AppModel
    @StateObject private var recorder = ShortcutRecorder()

    private var bindings: ShortcutBindings { model.settings.shortcuts }
    private var warnings: [ShortcutWarning] {
        ShortcutConflicts.warnings(for: bindings, commandEnabled: model.settings.commandModeEnabled)
    }

    var body: some View {
        Section {
            ShortcutRow(action: .pushToTalk, detail: "Hold while you speak, release to insert",
                        shortcut: bindings.pushToTalk, defaultValue: ShortcutBindings.defaults.pushToTalk,
                        warnings: warnings.filter { $0.action == .pushToTalk }, recorder: recorder) { value in
                if let value { model.settings.shortcuts.pushToTalk = value }
            }
            Picker("Push-to-talk behavior", selection: $model.settings.shortcutMode) {
                Text("Hold to talk · double-tap for hands-free").tag(ShortcutMode.smart)
                Text("Press to start · press again to stop").tag(ShortcutMode.toggle)
                Text("Hold to talk only").tag(ShortcutMode.pushToTalk)
            }
            ShortcutRow(action: .handsFree,
                        detail: bindings.handsFree == nil ? "Default: double-tap push-to-talk; press it again to finish" : "Press to start listening hands-free, press again to insert",
                        shortcut: bindings.handsFree,
                        placeholder: model.settings.shortcutMode == .smart ? "Double-tap push-to-talk" : "Not set — click to record",
                        defaultValue: nil,
                        warnings: warnings.filter { $0.action == .handsFree }, recorder: recorder,
                        set: { model.settings.shortcuts.handsFree = $0 })
            Toggle("Command mode — edit selected text by voice", isOn: $model.settings.commandModeEnabled)
            if model.settings.commandModeEnabled {
                ShortcutRow(action: .command, detail: "Select text, hold, and say an edit (\u{201C}make this more formal\u{201D})",
                            shortcut: bindings.command, defaultValue: ShortcutBindings.defaults.command,
                            warnings: warnings.filter { $0.action == .command }, recorder: recorder) { value in
                    if let value { model.settings.shortcuts.command = value }
                }
            }
            ShortcutRow(action: .cancel, detail: "Discard the current recording",
                        shortcut: bindings.cancel, defaultValue: ShortcutBindings.defaults.cancel,
                        warnings: warnings.filter { $0.action == .cancel }, recorder: recorder) { value in
                if let value { model.settings.shortcuts.cancel = value }
            }
            HStack {
                Text("Click a field and press any key or combo: fn 🌐 alone, a single modifier (Right ⌥, Right ⌘, Left ⌃…), a modifier combo (⌃ ⌥), or modifiers + a key (⌥ Space). Esc cancels recording.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Reset all") {
                    recorder.stop()
                    model.settings.shortcuts = .defaults
                }
            }
            if usesFn {
                Text("Using fn 🌐: in System Settings → Keyboard set \u{201C}Press 🌐 key to\u{201D} → \u{201C}Do Nothing\u{201D} so macOS doesn’t also open emoji or Dictation.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Shortcuts")
        }
        .onAppear { recorder.onPauseGlobalShortcuts = { model.onShortcutRecording?($0) } }
        .onDisappear { recorder.stop() }
    }

    private var usesFn: Bool {
        bindings.pushToTalk.modifiers.contains(.fn) || (model.settings.commandModeEnabled && bindings.command.modifiers.contains(.fn))
            || bindings.handsFree?.modifiers.contains(.fn) == true
    }
}
