import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OpenFlowCore

/// NSPasteboard adapter for `ClipboardTransaction`.
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard = NSPasteboard.general
    /// Ask clipboard managers to ignore OpenFlow's temporary paste contents.
    var markTransient = false

    var changeCount: Int { pasteboard.changeCount }

    func snapshotItems() -> [PasteboardItemSnapshot] {
        (pasteboard.pasteboardItems ?? []).map { item in
            var representations: [String: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { representations[type.rawValue] = data }
            }
            return PasteboardItemSnapshot(representations: representations)
        }
    }

    @discardableResult
    func restoreItems(_ items: [PasteboardItemSnapshot]) -> Int {
        pasteboard.clearContents()
        let objects: [NSPasteboardItem] = items.map { snapshot in
            let item = NSPasteboardItem()
            for (type, data) in snapshot.representations {
                item.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
            return item
        }
        if !objects.isEmpty { pasteboard.writeObjects(objects) }
        return pasteboard.changeCount
    }

    @discardableResult
    func writeText(_ text: String) -> Int {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if markTransient {
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        pasteboard.writeObjects([item])
        return pasteboard.changeCount
    }

    func readText() -> String? { pasteboard.string(forType: .string) }
}

@MainActor
final class TextInserter {
    enum Outcome: Equatable {
        case pasted(String)
        case copiedOnly(String)
    }

    /// How long the transcript stays on the clipboard before an optional restore.
    /// Electron apps such as Cursor read the pasteboard when they handle the keystroke, so this
    /// has to outlast that read. The transcript is never marked transient: clipboard managers
    /// drop transient items before the target app can paste them.
    static let restoreDelay: TimeInterval = 4

    func insert(_ text: String, autoPaste: Bool, restoreClipboard: Bool, targetPID: pid_t? = nil) -> Outcome {
        let pasteboard = SystemPasteboard()
        guard autoPaste else {
            pasteboard.writeText(text)
            return .copiedOnly("Auto-paste is off — copied to the clipboard.")
        }
        guard SystemPermission.canPostEvents else {
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V.")
        }
        // Accessibility selected-text writes return success in Cursor and other Electron apps
        // without changing the field. A real paste keystroke is what those fields accept.
        focusTargetIfNeeded(targetPID)
        if FrontmostContext.focusedFieldIsSecure() {
            pasteboard.writeText(text)
            return .copiedOnly("Copied. OpenFlow will not paste into a secure field. Press ⌘V somewhere else.")
        }
        let posted: Bool
        if restoreClipboard {
            let transaction = ClipboardTransaction(pasteboard: pasteboard)
            transaction.begin(text: text)
            posted = Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
            if posted {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay) {
                    transaction.finish()
                }
            }
        } else {
            pasteboard.writeText(text)
            posted = Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
        }
        return InsertionResult.afterKeystroke(posted: posted, restoreClipboard: restoreClipboard).asOutcome
    }

    /// Brings back the app that was focused when recording started, if the user has since left it.
    private func focusTargetIfNeeded(_ pid: pid_t?) {
        guard let pid, pid > 0 else { return }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard front != pid, !app.isActive else { return }
        _ = app.activate()
        let deadline = Date().addingTimeInterval(0.18)
        while Date() < deadline {
            RunLoop.current.run(mode: .common, before: deadline)
        }
    }

    /// Copies the current selection with ⌘C, returns it, and restores the previous clipboard.
    func copySelection() async -> String? {
        guard SystemPermission.canPostEvents, !FrontmostContext.focusedFieldIsSecure() else { return nil }
        let pasteboard = SystemPasteboard()
        let saved = pasteboard.snapshotItems()
        let before = pasteboard.changeCount
        guard Self.postKeyCombo(CGKeyCode(kVK_ANSI_C)) else { return nil }
        var text: String?
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if pasteboard.changeCount != before {
                text = pasteboard.readText()
                break
            }
        }
        if pasteboard.changeCount != before { pasteboard.restoreItems(saved) }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    @discardableResult
    static func postKeyCombo(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        // A shortcut key can still be physically down. Don't let that swallow the paste.
        source?.localEventsSuppressionInterval = 0
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        func make(_ virtualKey: CGKeyCode, down: Bool, eventFlags: CGEventFlags) -> CGEvent? {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: down) else { return nil }
            event.flags = eventFlags
            return event
        }
        guard let keyDown = make(key, down: true, eventFlags: flags),
              let keyUp = make(key, down: false, eventFlags: flags) else { return false }
        let modifier: CGKeyCode? = flags.contains(.maskCommand) ? CGKeyCode(kVK_Command) : nil
        HotkeyMonitor.suppressSyntheticEvents = true
        defer { HotkeyMonitor.suppressSyntheticEvents = false }
        if let modifier {
            guard let modifierDown = make(modifier, down: true, eventFlags: []),
                  let modifierUp = make(modifier, down: false, eventFlags: []) else { return false }
            modifierDown.post(tap: .cghidEventTap)
            pauseForKeystroke()
            keyDown.post(tap: .cghidEventTap)
            pauseForKeystroke()
            keyUp.post(tap: .cghidEventTap)
            pauseForKeystroke()
            modifierUp.post(tap: .cghidEventTap)
        } else {
            keyDown.post(tap: .cghidEventTap)
            pauseForKeystroke()
            keyUp.post(tap: .cghidEventTap)
        }
        return true
    }

    /// Lets the shortcut tap return while the key is briefly held. Sleeping the main thread disables that tap.
    private static func pauseForKeystroke() {
        let until = Date().addingTimeInterval(0.02)
        RunLoop.current.run(mode: .common, before: until)
    }
}

private extension InsertionResult {
    var asOutcome: TextInserter.Outcome {
        switch self {
        case .pasted(let message): .pasted(message)
        case .copiedOnly(let message): .copiedOnly(message)
        }
    }
}
