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

/// Watches the keyboard globally and reports shortcut events from the user's recorded bindings.
/// Prefers a listen-only CGEventTap (needs Input Monitoring) and falls back to NSEvent monitors.
@MainActor
final class HotkeyMonitor {
    var settingsProvider: () -> AppSettings = { AppSettings() }
    var onEvent: ((ShortcutEvent) -> Void)?
    var onTapStatusChanged: ((Bool) -> Void)?
    /// While true (the Settings recorder is capturing keys) nothing is reported.
    var isPaused = false {
        didSet { if isPaused { matcher.reset() } }
    }

    private(set) var isUsingEventTap = false
    /// Paste keystrokes are posted by this process. The listener must ignore them or a
    /// synthetic Command press sticks the matcher and later shortcuts never fire.
    static var suppressSyntheticEvents = false
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fallbackMonitors: [Any] = []
    private var retryTimer: Timer?
    private var matcher = ShortcutMatcher(bindings: .defaults)

    func start() {
        syncBindings()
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

    /// Keeps a working listener. A disabled tap used to stay dead, with no keyboard way to stop hands-free.
    func ensureListening() {
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            if CGEvent.tapIsEnabled(tap: tap) {
                if !fallbackMonitors.isEmpty { removeFallbackMonitors() }
                if !isUsingEventTap { setTapActive(true) }
                return
            }
            removeTap()
        }
        installFallbackMonitors()
        if isUsingEventTap { setTapActive(false) }
        if installTap() { removeFallbackMonitors() }
    }

    func stop() {
        retryTimer?.invalidate(); retryTimer = nil
        removeFallbackMonitors()
        removeTap()
        setTapActive(false)
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
    }

    /// Reloads bindings and forgets any held shortcut (call after settings change).
    func resetTriggerState() {
        syncBindings()
        matcher.reset()
    }

    private func syncBindings() {
        let settings = settingsProvider()
        matcher.bindings = settings.shortcuts
        matcher.commandEnabled = settings.commandModeEnabled
    }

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
        guard !isPaused else { return }
        syncBindings()
        let pressed = ModifierKeys(eventFlags: flags.rawValue)
        guard !Self.suppressSyntheticEvents else { return }
        let events: [ShortcutEvent]
        switch type {
        case .keyDown where KeyCodes.isModifier(keyCode),
             .keyUp where KeyCodes.isModifier(keyCode):
            // Modifier shortcuts also arrive as key events. Feeding the same flags twice is safe:
            // the matcher only acts on the press or release edge.
            events = matcher.flagsChanged(pressed)
        case .keyDown: events = matcher.keyDown(keyCode, pressed: pressed, isRepeat: isRepeat)
        case .keyUp: events = matcher.keyUp(keyCode)
        case .flagsChanged: events = matcher.flagsChanged(pressed)
        default: events = []
        }
        events.forEach { onEvent?($0) }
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
