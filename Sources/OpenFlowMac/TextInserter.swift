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

/// macOS side of insertion: Accessibility, ⌘V and ⌘C. The decisions live in `InsertionFlow` (OpenFlowCore).
@MainActor
final class TextInserter: InsertionBackend {
    /// How long to wait for the target app to read the clipboard before restoring the old contents.
    static let restoreDelay: TimeInterval = 1.2

    private var targetPID: pid_t?
    /// Restore for the previous paste, if its timer has not fired yet.
    private var pendingRestore: (() -> Bool)?
    private var restoreGeneration = 0

    // MARK: InsertionBackend

    var canUseAccessibility: Bool { SystemPermission.accessibilityTrusted }
    var canPostKeys: Bool { SystemPermission.canPostEvents }

    func prepareTarget() async {
        let pid = targetPID ?? Self.targetProcessID()
        if let pid, let app = NSRunningApplication(processIdentifier: pid),
           NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            NSApp.yieldActivation(to: app)
            app.activate()
        }
        try? await Task.sleep(nanoseconds: 180_000_000)
    }

    func focusedFieldIsSecure() -> Bool { FrontmostContext.focusedFieldIsSecure() }

    func insertViaAccessibility(_ text: String) -> Bool { FrontmostContext.insertIntoFocusedField(text) }

    func postPaste() -> Bool { Self.postKeyCombo(CGKeyCode(kVK_ANSI_V)) }

    // MARK: Public API

    /// Inserts `text` and returns what really happened. Success is reported only after Accessibility or ⌘V finished.
    /// `shouldContinue` is checked right before anything is inserted so a cancelled dictation never types.
    func insert(_ text: String, autoPaste: Bool, restoreClipboard: Bool, targetPID: pid_t? = nil, shouldContinue: () -> Bool = { true }) async -> InsertionOutcome {
        // Finish an earlier paste's restore first so its temporary text is never mistaken for the user's clipboard.
        if let pendingRestore { _ = pendingRestore(); self.pendingRestore = nil }
        self.targetPID = targetPID
        let pasteboard = SystemPasteboard()
        // Ask clipboard managers to ignore the temporary paste text when it will be swapped back.
        pasteboard.markTransient = autoPaste && restoreClipboard
        let result = await InsertionFlow.perform(
            text: text, autoPaste: autoPaste, restoreClipboard: restoreClipboard,
            backend: self, pasteboard: pasteboard, shouldContinue: shouldContinue
        )
        if let restore = result.restoreClipboard {
            restoreGeneration += 1
            let generation = restoreGeneration
            pendingRestore = restore
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.restoreDelay * 1_000_000_000))
                _ = restore()   // idempotent; a user copy made in the meantime wins (ClipboardTransaction)
                if let self, self.restoreGeneration == generation { self.pendingRestore = nil }
            }
        }
        return result.outcome
    }

    /// Copies the current selection with ⌘C, returns it, and restores the previous clipboard.
    /// Refuses password fields.
    func copySelection() async -> String? {
        await SelectionCapture.read(
            pasteboard: SystemPasteboard(),
            isSecureField: { FrontmostContext.focusedFieldIsSecure() },
            canPostKeys: SystemPermission.canPostEvents,
            postCopy: { Self.postKeyCombo(CGKeyCode(kVK_ANSI_C)) },
            pause: { try? await Task.sleep(nanoseconds: 50_000_000) }
        )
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
