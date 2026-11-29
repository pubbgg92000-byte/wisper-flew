import Foundation

public enum HotkeyAction: Equatable, Sendable {
    case none
    /// Begin recording.
    case start
    /// Stop recording and process the audio.
    case stop
    /// Discard the recording.
    case cancel
    /// Recording continues hands-free until the trigger is pressed again.
    case lock
    /// A quick tap happened; call `tapWindowExpired` after `doubleTapWindow` seconds.
    case scheduleTapCheck
}

/// Pure shortcut logic: hold-to-talk, double-tap lock, toggle, push-to-talk and Escape.
/// Times are seconds on any monotonic clock.
public struct HotkeyStateMachine: Sendable {
    public var mode: ShortcutMode
    /// Releases faster than this count as taps rather than holds.
    public var tapThreshold: TimeInterval
    /// Second press must arrive within this window after a tap to lock.
    public var doubleTapWindow: TimeInterval

    public private(set) var isRecording = false
    public private(set) var isLocked = false
    private var pressedAt: TimeInterval?
    private var tapReleasedAt: TimeInterval?

    public init(mode: ShortcutMode = .smart, tapThreshold: TimeInterval = 0.3, doubleTapWindow: TimeInterval = 0.35) {
        self.mode = mode
        self.tapThreshold = tapThreshold
        self.doubleTapWindow = doubleTapWindow
    }

    public mutating func press(at time: TimeInterval) -> HotkeyAction {
        switch mode {
        case .toggle:
            if isRecording { reset(); return .stop }
            isRecording = true; isLocked = true
            return .start
        case .pushToTalk:
            if isRecording {
                reset()
                return .stop
            }
            isRecording = true; pressedAt = time
            return .start
        case .smart:
            if isLocked {
                reset()
                return .stop
            }
            if let released = tapReleasedAt, isRecording, time - released <= doubleTapWindow {
                tapReleasedAt = nil
                isLocked = true
                return .lock
            }
            // A new press while already listening finishes the take. Returning `.none` here
            // left hands-free and hold-to-talk sessions with no keyboard way to stop.
            if isRecording {
                reset()
                return .stop
            }
            isRecording = true
            pressedAt = time
            tapReleasedAt = nil
            return .start
        }
    }

    public mutating func release(at time: TimeInterval) -> HotkeyAction {
        switch mode {
        case .toggle:
            return .none
        case .pushToTalk:
            guard isRecording else { return .none }
            reset()
            return .stop
        case .smart:
            guard isRecording, !isLocked, let pressedAt else { return .none }
            if time - pressedAt >= tapThreshold {
                reset()
                return .stop
            }
            tapReleasedAt = time
            self.pressedAt = nil
            return .scheduleTapCheck
        }
    }

    /// Call after `doubleTapWindow` following `.scheduleTapCheck`. A lone quick tap is discarded.
    public mutating func tapWindowExpired(at time: TimeInterval) -> HotkeyAction {
        guard mode == .smart, let released = tapReleasedAt, !isLocked, isRecording else { return .none }
        guard time - released >= doubleTapWindow - 0.01 else { return .none }
        reset()
        return .cancel
    }

    public mutating func escape() -> HotkeyAction {
        guard isRecording else { return .none }
        reset()
        return .cancel
    }

    /// Another key was pressed while the trigger was held: treat it as a keyboard shortcut, not dictation.
    public mutating func otherKeyPressed() -> HotkeyAction {
        guard isRecording, !isLocked, mode != .toggle else { return .none }
        reset()
        return .cancel
    }

    /// Recording was started from the menu or dashboard; treat it as locked so a press stops it.
    public mutating func startedExternally() {
        isRecording = true
        isLocked = true
        pressedAt = nil
        tapReleasedAt = nil
    }

    /// Recording ended for any other reason (menu, error, timeout).
    public mutating func reset() {
        isRecording = false
        isLocked = false
        pressedAt = nil
        tapReleasedAt = nil
    }
}

/// The extra modifier held together with the trigger to enter command mode.
public enum CommandModifier {
    public static func extra(for trigger: TriggerKey, chord: ShortcutModifiers) -> ModifierChord {
        switch trigger {
        case .fn, .rightOption, .rightCommand:
            return .shift
        case .customShortcut:
            let required = ModifierChord.required(for: chord)
            for candidate in [ModifierChord.shift, .command, .control, .option] where !required.contains(candidate) {
                return candidate
            }
            return .shift
        }
    }

    public static func name(_ chord: ModifierChord) -> String {
        switch chord {
        case .shift: "Shift"
        case .command: "Command"
        case .control: "Control"
        case .option: "Option"
        default: "Shift"
        }
    }
}
