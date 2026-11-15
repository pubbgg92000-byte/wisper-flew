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
    enum Outcome: Equatable {
        case pasted
        case copiedOnly(String)
    }

    /// How long to wait for the target app to read the clipboard before restoring the old contents.
    static let restoreDelay: TimeInterval = 0.8

    func insert(_ text: String, autoPaste: Bool, restoreClipboard: Bool) -> Outcome {
        let pasteboard = SystemPasteboard()
        guard autoPaste else {
            pasteboard.writeText(text)
            return .copiedOnly("Auto-paste is off — copied to the clipboard.")
        }
        guard SystemPermission.canPostEvents else {
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V.")
        }
        if restoreClipboard {
            pasteboard.markTransient = true
            let transaction = ClipboardTransaction(pasteboard: pasteboard)
            transaction.begin(text: text)
            Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreDelay) {
                transaction.finish()
            }
        } else {
            pasteboard.writeText(text)
            Self.postKeyCombo(CGKeyCode(kVK_ANSI_V))
        }
        return .pasted
    }

    /// Copies the current selection with ⌘C, returns it, and restores the previous clipboard.
    func copySelection() async -> String? {
        guard SystemPermission.canPostEvents else { return nil }
        let pasteboard = SystemPasteboard()
        let saved = pasteboard.snapshotItems()
        let before = pasteboard.changeCount
        Self.postKeyCombo(CGKeyCode(kVK_ANSI_C))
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

    static func postKeyCombo(_ key: CGKeyCode, flags: CGEventFlags = .maskCommand) {
        let source = CGEventSource(stateID: .combinedSessionState)
        // Ignore physically held modifiers (e.g. Fn/Shift still down from the shortcut).
        source?.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
        let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
