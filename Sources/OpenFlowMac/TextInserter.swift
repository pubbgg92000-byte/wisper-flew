import AppKit
import Carbon.HIToolbox
import OpenFlowCore

/// NSPasteboard adapter for `ClipboardTransaction` and `InsertionCoordinator`.
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard = NSPasteboard.general
    /// Ask clipboard managers to ignore OpenFlow's temporary paste contents.
    var markTransient = false

    var changeCount: Int { pasteboard.changeCount }

    func setTransient(_ transient: Bool) {
        markTransient = transient
    }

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
    typealias Outcome = TextInsertionOutcome

    /// How long to wait for the target app to read the clipboard before restoring the old contents.
    static let restoreDelay: TimeInterval = 0.8

    func insert(
        _ text: String,
        autoPaste: Bool,
        restoreClipboard: Bool,
        targetPID: pid_t? = nil,
        isCancelled: @escaping () -> Bool = { false }
    ) async -> Outcome {
        let pasteboard = SystemPasteboard()
        let resolvedPID = targetPID ?? Self.targetProcessID()
        return await InsertionCoordinator.insert(
            text,
            autoPaste: autoPaste,
            restoreClipboard: restoreClipboard,
            restoreDelay: Self.restoreDelay,
            pasteboard: pasteboard,
            isCancelled: { isCancelled() || Task.isCancelled },
            canUseAccessibility: { SystemPermission.accessibilityTrusted },
            canPostEvents: { SystemPermission.canPostEvents },
            prepareTargetApp: {
                let ownPID = ProcessInfo.processInfo.processIdentifier
                if let pid = resolvedPID, pid != ownPID, let app = NSRunningApplication(processIdentifier: pid) {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                        NSApp.yieldActivation(to: app)
                        app.activate()
                        try? await Task.sleep(nanoseconds: 180_000_000)
                    }
                    return NSWorkspace.shared.frontmostApplication?.processIdentifier != ownPID
                }
                guard let front = NSWorkspace.shared.frontmostApplication else { return false }
                return front.processIdentifier != ownPID
            },
            isSecureField: { FrontmostContext.isFocusedFieldSecure(pid: resolvedPID) },
            tryAccessibilityInsert: { FrontmostContext.insertIntoFocusedField($0, targetPID: resolvedPID) },
            postPasteShortcut: { Self.postKeyCombo(CGKeyCode(kVK_ANSI_V)) },
            settleAfterPaste: { try? await Task.sleep(nanoseconds: 50_000_000) },
            scheduleRestore: { delay, restore in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    restore()
                }
            }
        )
    }

    /// Copies the current selection with ⌘C (refusing secure fields), returns it, and restores the previous clipboard.
    func copySelection(targetPID: pid_t? = nil) async -> String? {
        let pasteboard = SystemPasteboard()
        let resolvedPID = targetPID ?? Self.targetProcessID()
        return await InsertionCoordinator.copySelection(
            pasteboard: pasteboard,
            canPostEvents: { SystemPermission.canPostEvents },
            isSecureField: { FrontmostContext.isFocusedFieldSecure(pid: resolvedPID) },
            postCopyShortcut: { Self.postKeyCombo(CGKeyCode(kVK_ANSI_C)) },
            pollStep: { try? await Task.sleep(nanoseconds: 50_000_000) }
        )
    }

    static func targetProcessID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier { return nil }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier { return nil }
        return app.processIdentifier
    }

    @discardableResult
    static func postKeyCombo(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) -> Bool {
        guard SystemPermission.canPostEvents else { return false }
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
