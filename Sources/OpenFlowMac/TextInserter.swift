import AppKit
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
    /// How long to wait for the target app to read the clipboard before restoring the old contents.
    static let restoreDelay: TimeInterval = 1.2
    private static let activationDelay: UInt64 = 180_000_000
    private static let pasteUnavailable = "Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V."
    private static let pasteFailed = "Copied, but not pasted: could not send the paste shortcut. Press ⌘V."
    private static let secureField = "Copied, not pasted: OpenFlow does not insert into password fields. Press ⌘V in a normal text field."

    func insert(_ text: String, autoPaste: Bool, restoreClipboard: Bool, targetPID: pid_t? = nil) async -> InsertionResult {
        let pasteboard = SystemPasteboard()
        pasteboard.markTransient = restoreClipboard
        guard autoPaste else {
            pasteboard.writeText(text)
            return .copiedOnly("Auto-paste is off — copied to the clipboard.")
        }
        if FrontmostContext.focusedFieldIsSecure() {
            pasteboard.writeText(text)
            return .copiedOnly(Self.secureField)
        }
        guard SystemPermission.accessibilityTrusted || SystemPermission.canPostEvents else {
            pasteboard.writeText(text)
            return .copiedOnly(Self.pasteUnavailable)
        }
        let pid = targetPID ?? Self.targetProcessID()
        if let pid, let app = NSRunningApplication(processIdentifier: pid),
           NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            NSApp.yieldActivation(to: app)
            app.activate()
            try? await Task.sleep(nanoseconds: Self.activationDelay)
        }
        if Task.isCancelled { return .skipped }

        if FrontmostContext.focusedFieldIsSecure() {
            pasteboard.writeText(text)
            return .copiedOnly(Self.secureField)
        }

        let canEditField = SystemPermission.accessibilityTrusted
        if canEditField, FrontmostContext.insertIntoFocusedField(text) {
            // Accessibility wrote the text. Leave the user's clipboard alone.
            return .pasted
        }
        if Task.isCancelled { return .skipped }

        guard SystemPermission.canPostEvents else {
            pasteboard.writeText(text)
            return InsertionResult.afterAttempt(accessibilitySucceeded: false, pastePosted: false, copyMessage: Self.pasteUnavailable)
        }
        if FrontmostContext.focusedFieldIsSecure() {
            pasteboard.writeText(text)
            return .copiedOnly(Self.secureField)
        }

        if restoreClipboard {
            let transaction = ClipboardTransaction(pasteboard: pasteboard)
            transaction.begin(text: text)
            let posted = Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
            if !posted {
                _ = transaction.finish()
                pasteboard.writeText(text)
                return .copiedOnly(Self.pasteFailed)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay) {
                transaction.finish()
            }
            return .pasted
        }

        pasteboard.writeText(text)
        let posted = Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
        return InsertionResult.afterAttempt(
            accessibilitySucceeded: false,
            pastePosted: posted,
            copyMessage: Self.pasteFailed
        )
    }

    /// Copies the current selection with ⌘C, returns it, and restores the previous clipboard.
    func copySelection() async -> String? {
        if FrontmostContext.focusedFieldIsSecure() { return nil }
        guard SystemPermission.canPostEvents else { return nil }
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

    static func targetProcessID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return nil }
        return app.processIdentifier
    }

    @discardableResult
    static func postKeyCombo(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) -> Bool {
        // Post a normal Command shortcut. Sending it only to a process id is ignored by
        // browsers and Electron apps, so the text never appears even though we report success.
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}
