import Foundation

/// Physical modifier keys, distinguishing left and right sides.
public struct ModifierKeys: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let leftControl = ModifierKeys(rawValue: 1 << 0)
    public static let rightControl = ModifierKeys(rawValue: 1 << 1)
    public static let leftOption = ModifierKeys(rawValue: 1 << 2)
    public static let rightOption = ModifierKeys(rawValue: 1 << 3)
    public static let leftShift = ModifierKeys(rawValue: 1 << 4)
    public static let rightShift = ModifierKeys(rawValue: 1 << 5)
    public static let leftCommand = ModifierKeys(rawValue: 1 << 6)
    public static let rightCommand = ModifierKeys(rawValue: 1 << 7)
    public static let fn = ModifierKeys(rawValue: 1 << 8)

    public static let control: ModifierKeys = [.leftControl, .rightControl]
    public static let option: ModifierKeys = [.leftOption, .rightOption]
    public static let shift: ModifierKeys = [.leftShift, .rightShift]
    public static let command: ModifierKeys = [.leftCommand, .rightCommand]

    /// Families in display order (⌃ ⌥ ⇧ ⌘), then fn.
    public static let families: [ModifierKeys] = [.control, .option, .shift, .command, .fn]

    // CGEventFlags / NSEvent.ModifierFlags bits (device-independent and IOKit device-dependent).
    static let maskShift: UInt64 = 0x20000, maskControl: UInt64 = 0x40000, maskOption: UInt64 = 0x80000
    static let maskCommand: UInt64 = 0x100000, maskFn: UInt64 = 0x800000
    static let devLControl: UInt64 = 0x1, devLShift: UInt64 = 0x2, devRShift: UInt64 = 0x4, devLCommand: UInt64 = 0x8
    static let devRCommand: UInt64 = 0x10, devLOption: UInt64 = 0x20, devROption: UInt64 = 0x40, devRControl: UInt64 = 0x2000

    /// Decodes raw event flags. If a family flag is set without a side bit, the left key is assumed.
    public init(eventFlags raw: UInt64) {
        var keys: ModifierKeys = []
        func side(_ family: UInt64, _ left: UInt64, _ right: UInt64, _ l: ModifierKeys, _ r: ModifierKeys) {
            guard raw & family != 0 else { return }
            if raw & left != 0 { keys.insert(l) }
            if raw & right != 0 { keys.insert(r) }
            if raw & (left | right) == 0 { keys.insert(l) }
        }
        side(Self.maskControl, Self.devLControl, Self.devRControl, .leftControl, .rightControl)
        side(Self.maskOption, Self.devLOption, Self.devROption, .leftOption, .rightOption)
        side(Self.maskShift, Self.devLShift, Self.devRShift, .leftShift, .rightShift)
        side(Self.maskCommand, Self.devLCommand, Self.devRCommand, .leftCommand, .rightCommand)
        if raw & Self.maskFn != 0 { keys.insert(.fn) }
        self = keys
    }

    /// The same keys with sides collapsed to whole families (e.g. Right ⌥ → ⌥).
    public var families: ModifierKeys {
        var result: ModifierKeys = []
        for family in Self.families where !intersection(family).isEmpty { result.formUnion(family) }
        return result
    }

    /// Number of distinct physical keys.
    public var keyCount: Int { rawValue.nonzeroBitCount }

    public var familyCount: Int { Self.families.filter { !intersection($0).isEmpty }.count }

    /// Display chips, one per key, e.g. ["⌃", "⌥"] or ["Right ⌥"].
    public func chipLabels(sideSpecific: Bool) -> [String] {
        var labels: [String] = []
        let named: [(ModifierKeys, ModifierKeys, ModifierKeys, String, String)] = [
            (.control, .leftControl, .rightControl, "⌃", "Control"),
            (.option, .leftOption, .rightOption, "⌥", "Option"),
            (.shift, .leftShift, .rightShift, "⇧", "Shift"),
            (.command, .leftCommand, .rightCommand, "⌘", "Command")
        ]
        for (family, left, right, symbol, _) in named where !intersection(family).isEmpty {
            if sideSpecific {
                if contains(left) { labels.append("Left \(symbol)") }
                if contains(right) { labels.append("Right \(symbol)") }
            } else {
                labels.append(symbol)
            }
        }
        if contains(.fn) { labels.append("fn 🌐") }
        return labels
    }
}

/// A recorded shortcut: one or more modifiers, optionally plus a normal key.
public struct KeyShortcut: Codable, Hashable, Sendable {
    public var modifiers: ModifierKeys
    /// Carbon virtual key code of the non-modifier key, or nil for modifier-only shortcuts.
    public var keyCode: UInt16?

    public init(modifiers: ModifierKeys = [], keyCode: UInt16? = nil) {
        self.modifiers = modifiers
        self.keyCode = keyCode
    }

    public static let fnKey = KeyShortcut(modifiers: .fn)
    public static let escape = KeyShortcut(keyCode: KeyCodes.escape)

    public var isModifierOnly: Bool { keyCode == nil }
    public var isEmpty: Bool { modifiers.isEmpty && keyCode == nil }

    /// A lone modifier key (Right ⌥, Left ⌃, fn…) matches only that physical key.
    /// Multi-modifier combos and key shortcuts match either side (⌃⌥ = any Control + any Option).
    public var isSideSpecific: Bool { isModifierOnly && modifiers.keyCount == 1 }

    /// Modifier-only: true when exactly these modifiers are held and nothing else.
    public func matchesModifiers(_ pressed: ModifierKeys) -> Bool {
        guard isModifierOnly, !modifiers.isEmpty else { return false }
        return isSideSpecific ? pressed == modifiers : pressed.families == modifiers.families
    }

    /// Modifier-only: true while the shortcut's keys are still held (extra keys allowed).
    public func isHeld(_ pressed: ModifierKeys) -> Bool {
        guard isModifierOnly, !modifiers.isEmpty else { return false }
        return isSideSpecific ? pressed.contains(modifiers) : pressed.families.isSuperset(of: modifiers.families)
    }

    /// Key shortcut: the key plus exactly these modifier families (fn is ignored unless part of the shortcut,
    /// because macOS sets it for arrows and function keys).
    public func matchesKey(_ code: UInt16, pressed: ModifierKeys) -> Bool {
        guard let keyCode, keyCode == code else { return false }
        var held = pressed.families
        if !modifiers.contains(.fn) { held.remove(.fn) }
        return held == modifiers.families
    }

    /// Lenient key match used for Cancel: the key plus at least these modifiers (so Esc works while fn is held).
    public func matchesKeyAllowingExtraModifiers(_ code: UInt16, pressed: ModifierKeys) -> Bool {
        guard let keyCode, keyCode == code else { return false }
        return pressed.families.isSuperset(of: modifiers.families)
    }

    public var chipLabels: [String] {
        var labels = modifiers.chipLabels(sideSpecific: isSideSpecific)
        if let keyCode { labels.append(KeyCodes.name(for: keyCode)) }
        return labels
    }

    public var displayString: String { chipLabels.joined(separator: " ") }

    /// Two shortcuts that would fire on the same key press.
    public func overlaps(_ other: KeyShortcut) -> Bool {
        guard !isEmpty, !other.isEmpty, keyCode == other.keyCode else { return false }
        if isModifierOnly {
            if isSideSpecific && other.isSideSpecific { return modifiers == other.modifiers }
            return modifiers.families == other.modifiers.families
        }
        var a = modifiers.families, b = other.modifiers.families
        a.remove(.fn); b.remove(.fn)
        return a == b
    }
}

/// All configurable shortcut actions.
public struct ShortcutBindings: Codable, Hashable, Sendable {
    /// Hold to talk (and double-tap to lock in the default behaviour).
    public var pushToTalk: KeyShortcut
    /// Dedicated hands-free toggle. nil means "double-tap the push-to-talk shortcut".
    public var handsFree: KeyShortcut?
    /// Hold to speak an edit for the selected text.
    public var command: KeyShortcut
    public var cancel: KeyShortcut

    public init(pushToTalk: KeyShortcut = .fnKey, handsFree: KeyShortcut? = nil,
                command: KeyShortcut = KeyShortcut(modifiers: [.fn, .leftShift]), cancel: KeyShortcut = .escape) {
        self.pushToTalk = pushToTalk
        self.handsFree = handsFree
        self.command = command
        self.cancel = cancel
    }

    public static let defaults = ShortcutBindings()

    /// Builds bindings from the pre-0.11 single-trigger settings.
    public static func migrated(trigger: TriggerKey, chord: ShortcutModifiers, keyCode: UInt16) -> ShortcutBindings {
        let ptt: KeyShortcut
        switch trigger {
        case .fn: ptt = .fnKey
        case .rightOption: ptt = KeyShortcut(modifiers: .rightOption)
        case .rightCommand: ptt = KeyShortcut(modifiers: .rightCommand)
        case .customShortcut:
            let mods = ModifierKeys(chord: ModifierChord.required(for: chord))
            ptt = KeyShortcut(modifiers: mods, keyCode: keyCode == AppSettings.modifiersOnlyKeyCode ? nil : keyCode)
        }
        let extra = ModifierKeys(chord: CommandModifier.extra(for: trigger, chord: chord))
        var commandMods = ptt.modifiers.union(extra)
        if ptt.isSideSpecific, extra == .leftShift { commandMods = ptt.modifiers.union(.leftShift) }
        return ShortcutBindings(pushToTalk: ptt, handsFree: nil, command: KeyShortcut(modifiers: commandMods, keyCode: ptt.keyCode), cancel: .escape)
    }
}

extension ModifierKeys {
    /// Converts the legacy side-less chord (left keys assumed).
    public init(chord: ModifierChord) {
        var keys: ModifierKeys = []
        if chord.contains(.control) { keys.insert(.leftControl) }
        if chord.contains(.option) { keys.insert(.leftOption) }
        if chord.contains(.shift) { keys.insert(.leftShift) }
        if chord.contains(.command) { keys.insert(.leftCommand) }
        self = keys
    }
}

public enum ShortcutAction: String, CaseIterable, Sendable {
    case pushToTalk, handsFree, command, cancel

    public var title: String {
        switch self {
        case .pushToTalk: "Push to talk (hold)"
        case .handsFree: "Hands-free (toggle)"
        case .command: "Command mode (hold)"
        case .cancel: "Cancel"
        }
    }
}

// MARK: - Matching engine

public enum ShortcutEvent: Equatable, Sendable {
    /// A hold shortcut went down. `command` is true for the command-mode shortcut.
    case holdDown(command: Bool)
    case holdUp
    /// While holding push-to-talk the command shortcut became pressed (e.g. fn, then ⇧).
    case commandUpgrade
    /// A modifier combo superseded the held push-to-talk key (e.g. ⌃ held, then ⌥ for ⌃⌥ hands-free).
    case holdAborted
    case handsFreeToggle
    case cancel
    /// A non-shortcut key was pressed.
    case otherKey
}

/// Turns raw keyboard events into shortcut events. Pure and unit-tested; the macOS layer feeds it.
public struct ShortcutMatcher: Sendable {
    public var bindings: ShortcutBindings
    public var commandEnabled: Bool

    private enum Hold: Equatable { case pushToTalk, command }
    private var activeHold: Hold?
    private var heldKeyCode: UInt16?
    private var handsFreeModifiersDown = false
    private var upgraded = false

    public init(bindings: ShortcutBindings, commandEnabled: Bool = true) {
        self.bindings = bindings
        self.commandEnabled = commandEnabled
    }

    public mutating func reset() {
        activeHold = nil; heldKeyCode = nil; handsFreeModifiersDown = false; upgraded = false; cancelModifiersDown = false
    }

    private var commandShortcut: KeyShortcut? { commandEnabled && !bindings.command.isEmpty ? bindings.command : nil }

    private var cancelModifiersDown = false

    public mutating func flagsChanged(_ pressed: ModifierKeys) -> [ShortcutEvent] {
        var events: [ShortcutEvent] = []
        if bindings.cancel.isModifierOnly {
            let down = bindings.cancel.matchesModifiers(pressed)
            defer { cancelModifiersDown = down }
            if down && !cancelModifiersDown { return [.cancel] }
        }
        if let handsFree = bindings.handsFree, handsFree.isModifierOnly {
            let down = handsFree.matchesModifiers(pressed)
            defer { handsFreeModifiersDown = down }
            if down && !handsFreeModifiersDown {
                if activeHold != nil, heldKeyCode == nil { events.append(.holdAborted); activeHold = nil; upgraded = false }
                if activeHold == nil { events.append(.handsFreeToggle); return events }
            }
        }

        if let hold = activeHold, heldKeyCode == nil {
            let base = hold == .pushToTalk ? bindings.pushToTalk : (commandShortcut ?? bindings.pushToTalk)
            // A command combo that extends push-to-talk stays alive while push-to-talk is still held.
            let stillHeld = base.isHeld(pressed) || (hold == .command && bindings.pushToTalk.isModifierOnly
                && commandShortcut.map { bindings.pushToTalk.modifiers.families.isSubset(of: $0.modifiers.families) } == true
                && bindings.pushToTalk.isHeld(pressed))
            if !stillHeld {
                activeHold = nil; upgraded = false
                events.append(.holdUp)
                return events
            }
            if hold == .pushToTalk, !upgraded, let command = commandShortcut, command.isModifierOnly, command.matchesModifiers(pressed) {
                upgraded = true
                events.append(.commandUpgrade)
            }
            return events
        }
        guard activeHold == nil else { return events }

        if let command = commandShortcut, command.matchesModifiers(pressed) {
            activeHold = .command
            events.append(.holdDown(command: true))
        } else if bindings.pushToTalk.matchesModifiers(pressed) {
            activeHold = .pushToTalk
            events.append(.holdDown(command: false))
        }
        return events
    }

    public mutating func keyDown(_ code: UInt16, pressed: ModifierKeys, isRepeat: Bool) -> [ShortcutEvent] {
        if bindings.cancel.matchesKeyAllowingExtraModifiers(code, pressed: pressed) {
            return [.cancel]
        }
        guard !isRepeat else { return [] }
        if KeyCodes.isModifier(code) { return [] }
        if activeHold == nil {
            if let command = commandShortcut, command.matchesKey(code, pressed: pressed) {
                activeHold = .command; heldKeyCode = code
                return [.holdDown(command: true)]
            }
            if bindings.pushToTalk.matchesKey(code, pressed: pressed) {
                activeHold = .pushToTalk; heldKeyCode = code
                return [.holdDown(command: false)]
            }
        }
        if let handsFree = bindings.handsFree, handsFree.matchesKey(code, pressed: pressed) {
            return [.handsFreeToggle]
        }
        if activeHold == .pushToTalk, heldKeyCode != nil, let command = commandShortcut, command.matchesKey(code, pressed: pressed) {
            return [.commandUpgrade]
        }
        return [.otherKey]
    }

    public mutating func keyUp(_ code: UInt16) -> [ShortcutEvent] {
        guard let heldKeyCode, heldKeyCode == code else { return [] }
        self.heldKeyCode = nil
        activeHold = nil
        upgraded = false
        return [.holdUp]
    }
}

// MARK: - Recording

/// Turns key presses in the recorder field into a shortcut.
/// Modifier-only shortcuts are committed when every key is released; Esc alone aborts.
public struct ShortcutCapture: Sendable {
    public enum Result: Equatable, Sendable { case recorded(KeyShortcut), aborted }

    private var current: ModifierKeys = []
    private var peak: ModifierKeys = []

    public init() {}

    public mutating func flagsChanged(_ pressed: ModifierKeys) -> Result? {
        current = pressed
        peak.formUnion(pressed)
        if pressed.isEmpty, !peak.isEmpty {
            let shortcut = KeyShortcut(modifiers: peak)
            peak = []
            return .recorded(shortcut)
        }
        return nil
    }

    public mutating func keyDown(_ code: UInt16) -> Result? {
        guard !KeyCodes.isModifier(code) else { return nil }
        if code == KeyCodes.escape, current.isEmpty { return .aborted }
        let shortcut = KeyShortcut(modifiers: current, keyCode: code)
        peak = []
        return .recorded(shortcut)
    }
}

// MARK: - Conflicts

public struct ShortcutWarning: Equatable, Sendable {
    public enum Severity: Sendable { case conflict, caution }
    public var action: ShortcutAction
    public var severity: Severity
    public var message: String
}

public enum ShortcutConflicts {
    /// Common macOS shortcuts: (modifier families, key code, description).
    static let system: [(ModifierKeys, UInt16, String)] = [
        (.command, KeyCodes.space, "Spotlight"),
        (.control, KeyCodes.space, "switching input sources"),
        ([.control, .option], KeyCodes.space, "input source menu"),
        ([.command, .option], KeyCodes.space, "Finder search"),
        (.command, KeyCodes.tab, "the app switcher"),
        (.command, KeyCodes.grave, "window switching"),
        (.command, 12, "Quit (⌘Q)"), (.command, 13, "Close window (⌘W)"),
        (.command, 8, "Copy (⌘C)"), (.command, 9, "Paste (⌘V)"), (.command, 7, "Cut (⌘X)"),
        (.command, 6, "Undo (⌘Z)"), (.command, 0, "Select All (⌘A)"), (.command, 1, "Save (⌘S)"),
        (.command, 4, "Hide (⌘H)"), (.command, 46, "Minimize (⌘M)"), (.command, 45, "New (⌘N)"),
        (.command, 35, "Print (⌘P)"), (.command, 3, "Find (⌘F)"), (.command, 17, "New tab (⌘T)"),
        ([.command, .shift], 20, "screenshots"), ([.command, .shift], 21, "screenshots"), ([.command, .shift], 23, "screenshots"),
        ([.control, .command], 12, "Lock Screen"), ([.command, .option], KeyCodes.escape, "Force Quit"),
        (.control, KeyCodes.upArrow, "Mission Control"), (.control, KeyCodes.downArrow, "App Exposé"),
        (.control, KeyCodes.leftArrow, "switching Spaces"), (.control, KeyCodes.rightArrow, "switching Spaces"),
        ([.control, .command], KeyCodes.space, "the emoji picker")
    ]

    public static func systemConflict(_ shortcut: KeyShortcut) -> String? {
        guard let code = shortcut.keyCode else { return nil }
        var mods = shortcut.modifiers.families
        mods.remove(.fn)
        return system.first { $0.0 == mods && $0.1 == code }?.2
    }

    public static func warnings(for bindings: ShortcutBindings, commandEnabled: Bool = true) -> [ShortcutWarning] {
        var result: [ShortcutWarning] = []
        var entries: [(ShortcutAction, KeyShortcut)] = [(.pushToTalk, bindings.pushToTalk), (.cancel, bindings.cancel)]
        if let handsFree = bindings.handsFree { entries.append((.handsFree, handsFree)) }
        if commandEnabled { entries.append((.command, bindings.command)) }

        for i in entries.indices {
            for j in entries.indices where j > i && entries[i].1.overlaps(entries[j].1) {
                result.append(ShortcutWarning(action: entries[j].0, severity: .conflict,
                    message: "Same keys as \(entries[i].0.title) — pick a different shortcut."))
                result.append(ShortcutWarning(action: entries[i].0, severity: .conflict,
                    message: "Same keys as \(entries[j].0.title) — pick a different shortcut."))
            }
        }
        for (action, shortcut) in entries {
            if shortcut.isEmpty {
                result.append(ShortcutWarning(action: action, severity: .conflict, message: "No shortcut set."))
                continue
            }
            if let system = systemConflict(shortcut) {
                result.append(ShortcutWarning(action: action, severity: .caution, message: "\(shortcut.displayString) is the macOS shortcut for \(system)."))
            }
            if action != .cancel, let code = shortcut.keyCode, shortcut.modifiers.subtracting(.fn).isEmpty, !KeyCodes.isFunctionKey(code) {
                result.append(ShortcutWarning(action: action, severity: .caution, message: "A key without modifiers triggers every time you type it."))
            }
            if action != .cancel, shortcut.isModifierOnly, shortcut.modifiers.keyCount == 1,
               [.leftCommand, .leftShift, .rightShift, .leftControl].contains(shortcut.modifiers) {
                result.append(ShortcutWarning(action: action, severity: .caution, message: "\(shortcut.displayString) is used in many shortcuts and may start dictation by accident; a right-side key or fn works better."))
            }
        }
        if commandEnabled, bindings.command.isModifierOnly, bindings.pushToTalk.isModifierOnly,
           bindings.command.modifiers.families.isSubset(of: bindings.pushToTalk.modifiers.families),
           bindings.command.modifiers.families != bindings.pushToTalk.modifiers.families {
            result.append(ShortcutWarning(action: .command, severity: .caution, message: "Command mode is part of the push-to-talk combo, so it will start before push-to-talk."))
        }
        return result
    }
}

// MARK: - Key names

public enum KeyCodes {
    public static let escape: UInt16 = 53, space: UInt16 = 49, tab: UInt16 = 48, returnKey: UInt16 = 36, delete: UInt16 = 51
    public static let grave: UInt16 = 50, leftArrow: UInt16 = 123, rightArrow: UInt16 = 124, downArrow: UInt16 = 125, upArrow: UInt16 = 126
    public static let modifierCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 179]

    public static func isModifier(_ code: UInt16) -> Bool { modifierCodes.contains(code) }

    static let functionKeys: [UInt16: String] = [
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"
    ]

    public static func isFunctionKey(_ code: UInt16) -> Bool { functionKeys[code] != nil }

    static let names: [UInt16: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M",
        45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X", 16: "Y", 6: "Z",
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 117: "⌦", 53: "Esc", 50: "`", 27: "-", 24: "=",
        33: "[", 30: "]", 42: "\\", 41: ";", 39: "'", 43: ",", 47: ".", 44: "/",
        123: "←", 124: "→", 125: "↓", 126: "↑", 115: "Home", 119: "End", 116: "Page Up", 121: "Page Down",
        76: "Enter", 71: "Clear", 65: "Keypad .", 67: "Keypad *", 69: "Keypad +", 75: "Keypad /", 78: "Keypad -",
        82: "Keypad 0", 83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3", 86: "Keypad 4", 87: "Keypad 5",
        88: "Keypad 6", 89: "Keypad 7", 91: "Keypad 8", 92: "Keypad 9", 114: "Help", 10: "§"
    ]

    public static func name(for code: UInt16) -> String {
        functionKeys[code] ?? names[code] ?? "Key \(code)"
    }
}
