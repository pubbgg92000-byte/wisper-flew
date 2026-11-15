import AppKit
import Carbon.HIToolbox
import OpenFlowCore

extension ModifierChord {
    init(eventFlags: NSEvent.ModifierFlags) {
        self.init(cgFlags: CGEventFlags(rawValue: UInt64(eventFlags.rawValue)))
    }

    init(cgFlags flags: CGEventFlags) {
        var chord: ModifierChord = []
        if flags.contains(.maskCommand) { chord.insert(.command) }
        if flags.contains(.maskAlternate) { chord.insert(.option) }
        if flags.contains(.maskControl) { chord.insert(.control) }
        if flags.contains(.maskShift) { chord.insert(.shift) }
        self = chord
    }
}

/// Watches the keyboard globally and reports trigger presses/releases.
/// Prefers a listen-only CGEventTap (needs Input Monitoring) and falls back to NSEvent monitors.
@MainActor
final class HotkeyMonitor {
    var settingsProvider: () -> AppSettings = { AppSettings() }
    var onTriggerDown: ((_ commandModifierHeld: Bool) -> Void)?
    var onTriggerUp: (() -> Void)?
    var onEscape: (() -> Void)?
    var onOtherKey: (() -> Void)?
    var onCommandModifierChanged: ((Bool) -> Void)?
    var onTapStatusChanged: ((Bool) -> Void)?

    private(set) var isUsingEventTap = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fallbackMonitors: [Any] = []
    private var retryTimer: Timer?
    private var triggerDown = false

    // Device-dependent modifier bits (IOKit NX_DEVICE*KEYMASK).
    private static let rightCommandBit: UInt64 = 0x10
    private static let rightOptionBit: UInt64 = 0x40
    private static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    func start() {
        if !installTap() {
            installFallbackMonitors()
            retryTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isUsingEventTap else { return }
                    if self.installTap() { self.removeFallbackMonitors(); self.retryTimer?.invalidate(); self.retryTimer = nil }
                }
            }
        }
    }

    func stop() {
        retryTimer?.invalidate(); retryTimer = nil
        removeFallbackMonitors()
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil; runLoopSource = nil
        setTapActive(false)
    }

    /// Forget a held trigger (e.g. after settings change).
    func resetTriggerState() { triggerDown = false }

    private func installTap() -> Bool {
        guard tap == nil else { return true }
        guard CGPreflightListenEventAccess() else { return false }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask), callback: hotkeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = source
        setTapActive(true)
        return true
    }

    fileprivate func reenableTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private func setTapActive(_ active: Bool) {
        isUsingEventTap = active
        onTapStatusChanged?(active)
    }

    private func installFallbackMonitors() {
        guard fallbackMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) { fallbackMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) { fallbackMonitors.append(local) }
    }

    private func removeFallbackMonitors() {
        fallbackMonitors.forEach(NSEvent.removeMonitor)
        fallbackMonitors.removeAll()
    }

    private func handle(_ event: NSEvent) {
        let type: CGEventType
        switch event.type {
        case .keyDown: type = .keyDown
        case .keyUp: type = .keyUp
        case .flagsChanged: type = .flagsChanged
        default: return
        }
        let isRepeat = (event.type == .keyDown || event.type == .keyUp) ? event.isARepeat : false
        handle(type: type, keyCode: event.keyCode, flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), isRepeat: isRepeat)
    }

    fileprivate func handle(type: CGEventType, keyCode: UInt16, flags: CGEventFlags, isRepeat: Bool) {
        let settings = settingsProvider()
        let extra = CommandModifier.extra(for: settings.triggerKey, chord: settings.shortcutModifiers)
        let chord = ModifierChord(cgFlags: flags)
        let commandHeld = settings.commandModeEnabled && chord.contains(extra)
        let baseChord = settings.commandModeEnabled ? chord.subtracting(extra) : chord

        switch type {
        case .keyDown:
            if keyCode == UInt16(kVK_Escape) { onEscape?(); return }
            guard !isRepeat else { return }
            if settings.triggerKey == .customShortcut, settings.shortcutKeyCode != AppSettings.modifiersOnlyKeyCode,
               keyCode == settings.shortcutKeyCode, baseChord.matchesExactly(settings.shortcutModifiers) {
                if !triggerDown { triggerDown = true; onTriggerDown?(commandHeld) }
                return
            }
            if !Self.modifierKeyCodes.contains(keyCode) { onOtherKey?() }
        case .keyUp:
            if settings.triggerKey == .customShortcut, settings.shortcutKeyCode != AppSettings.modifiersOnlyKeyCode,
               keyCode == settings.shortcutKeyCode, triggerDown {
                triggerDown = false
                onTriggerUp?()
            }
        case .flagsChanged:
            if triggerDown { onCommandModifierChanged?(commandHeld) }
            let held: Bool
            let otherModifiersClear: Bool
            switch settings.triggerKey {
            case .fn:
                held = flags.contains(.maskSecondaryFn)
                otherModifiersClear = baseChord.isEmpty
            case .rightOption:
                held = flags.rawValue & Self.rightOptionBit != 0
                otherModifiersClear = baseChord.subtracting(.option).isEmpty
            case .rightCommand:
                held = flags.rawValue & Self.rightCommandBit != 0
                otherModifiersClear = baseChord.subtracting(.command).isEmpty
            case .customShortcut:
                guard settings.shortcutKeyCode == AppSettings.modifiersOnlyKeyCode else { return }
                held = baseChord.matchesExactly(settings.shortcutModifiers)
                otherModifiersClear = true
            }
            if held, !triggerDown, otherModifiersClear {
                triggerDown = true
                onTriggerDown?(commandHeld)
            } else if !held, triggerDown {
                triggerDown = false
                onTriggerUp?()
            }
        default:
            break
        }
    }
}

private func hotkeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { monitor.reenableTap() }
        return Unmanaged.passUnretained(event)
    }
    let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let flags = event.flags
    MainActor.assumeIsolated {
        monitor.handle(type: type, keyCode: keyCode, flags: flags, isRepeat: isRepeat)
    }
    return Unmanaged.passUnretained(event)
}
