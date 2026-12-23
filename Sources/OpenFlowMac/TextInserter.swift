import AppKit
import Carbon.HIToolbox
import OpenFlowCore

/// NSPasteboard adapter for `ClipboardTransaction`.
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard = NSPasteboard.general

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
    func writeText(_ text: String) -> Int { write(text, transient: false) }

    /// Text that is only on the clipboard for one paste: clipboard managers are asked to ignore it.
    @discardableResult
    func writeTemporaryText(_ text: String) -> Int { write(text, transient: true) }

    private func write(_ text: String, transient: Bool) -> Int {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if transient {
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        }
        pasteboard.writeObjects([item])
        return pasteboard.changeCount
    }

    func readText() -> String? { pasteboard.string(forType: .string) }
}

/// The real Accessibility and keyboard operations behind `InsertionFlow`.
final class SystemInsertionEnvironment: InsertionEnvironment {
    var canUseAccessibility: Bool { SystemPermission.accessibilityTrusted }
    var canPostEvents: Bool { SystemPermission.canPostEvents }
    func focusedFieldIsSecure() -> Bool { FrontmostContext.focusedFieldIsSecure() }
    func insertViaAccessibility(_ text: String) -> Bool { FrontmostContext.insertIntoFocusedField(text) }
    func postPasteShortcut() -> Bool { TextInserter.postKeyCombo(CGKeyCode(kVK_ANSI_V)) }
}

@MainActor
final class TextInserter {
    /// How long to wait for the target app to read the clipboard before restoring the old contents.
    static let restoreDelay: TimeInterval = 1.2
    /// How long the target app gets to come forward before text is sent to it.
    static let activationDelay: TimeInterval = 0.18

    private var pendingRestore: ClipboardTransaction?
    private var restoreWork: DispatchWorkItem?

    /// Inserts `text` into the target app and returns what actually happened, after the attempt.
    /// `isCancelled` is asked right before anything is written, so a cancelled dictation inserts nothing.
    func insert(
        _ text: String, autoPaste: Bool, restoreClipboard: Bool, targetPID: pid_t? = nil,
        isCancelled: () -> Bool = { false }
    ) async -> InsertionOutcome {
        // A paste from a moment ago may still own the clipboard; give the user's contents back first.
        finishPendingRestore()
        let environment = SystemInsertionEnvironment()
        if autoPaste, environment.canUseAccessibility || environment.canPostEvents {
            let pid = targetPID ?? Self.targetProcessID()
            if let pid, let app = NSRunningApplication(processIdentifier: pid),
               NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                NSApp.yieldActivation(to: app)
                app.activate()
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.activationDelay * 1_000_000_000))
        }
        let result = InsertionFlow.perform(
            text: text, autoPaste: autoPaste, restoreClipboard: restoreClipboard,
            pasteboard: SystemPasteboard(), environment: environment, isCancelled: isCancelled
        )
        if let transaction = result.pendingRestore { scheduleRestore(transaction) }
        return result.outcome
    }

    /// Puts the user's previous clipboard back once the target app has had time to read the paste.
    /// The pasted text is not written to the clipboard again, and a copy the user made in the
    /// meantime is left alone (`ClipboardTransaction.shouldRestore`).
    private func scheduleRestore(_ transaction: ClipboardTransaction) {
        pendingRestore = transaction
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.finishPendingRestore() }
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay, execute: work)
    }

    private func finishPendingRestore() {
        restoreWork?.cancel()
        restoreWork = nil
        pendingRestore?.finish()
        pendingRestore = nil
    }

    /// Copies the current selection with ⌘C, returns it, and restores the previous clipboard.
    /// Never copies out of a password field.
    func copySelection() async -> String? {
        guard SystemPermission.canPostEvents, !FrontmostContext.focusedFieldIsSecure() else { return nil }
        finishPendingRestore()
        let pasteboard = SystemPasteboard()
        let saved = pasteboard.snapshotItems()
        let before = pasteboard.changeCount
        guard Self.postKeyCombo(CGKeyCode(kVK_ANSI_C)) else { return nil }
        var text: String?
        var copiedChangeCount: Int?
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if pasteboard.changeCount != before {
                text = pasteboard.readText()
                copiedChangeCount = pasteboard.changeCount
                break
            }
        }
        // Put the user's clipboard back only if nothing else changed it after our copy.
        if ClipboardTransaction.shouldRestore(ourChangeCount: copiedChangeCount, currentChangeCount: pasteboard.changeCount) {
            pasteboard.restoreItems(saved)
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    nonisolated static func targetProcessID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return nil }
        return app.processIdentifier
    }

    /// Posts a key with Command held. Returns false when the events could not be created.
    @discardableResult
    nonisolated static func postKeyCombo(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) -> Bool {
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
