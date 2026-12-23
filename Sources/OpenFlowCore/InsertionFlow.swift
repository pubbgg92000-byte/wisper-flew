import Foundation

/// Why text was only copied to the clipboard instead of being inserted.
public enum CopyReason: Equatable, Sendable {
    case autoPasteOff
    case needsAccessibility
    case secureField
    case pasteNotPosted
    case noTextField

    public var message: String {
        switch self {
        case .autoPasteOff:
            "Auto-paste is off — copied to the clipboard."
        case .needsAccessibility:
            "Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V."
        case .secureField:
            "A password field has focus, so OpenFlow did not paste. The text is on the clipboard — press ⌘V where you want it."
        case .pasteNotPosted:
            "Copied, but macOS did not let OpenFlow press ⌘V. Press ⌘V yourself."
        case .noTextField:
            "Copied to clipboard — click a text field and press ⌘V"
        }
    }
}

/// What really happened to the text, decided only after the insertion attempt finished.
public enum InsertionOutcome: Equatable, Sendable {
    /// Accessibility changed the focused field and the change was verified. The clipboard was not touched.
    case inserted
    /// The ⌘V keystroke was posted. `clipboardRestored` says whether the user's old clipboard will be put back.
    case pasted(restoresClipboard: Bool)
    /// Nothing was pasted; the text is on the clipboard.
    case copied(CopyReason)
    /// The dictation was cancelled before anything was inserted or copied.
    case cancelled
}

public struct InsertionResult {
    public var outcome: InsertionOutcome
    /// Call once after the target app has had time to read the clipboard. Puts the user's previous clipboard back
    /// unless they copied something new in the meantime. It never writes the transcript to the clipboard.
    public var restoreClipboard: (() -> Bool)?
}

/// The macOS side of insertion, so the decision logic can be tested without a real app.
@MainActor
public protocol InsertionBackend: AnyObject {
    var canUseAccessibility: Bool { get }
    var canPostKeys: Bool { get }
    /// Brings the target app forward and waits briefly for focus to settle.
    func prepareTarget() async
    /// True when the focused control is a password / secure text field.
    func focusedFieldIsSecure() -> Bool
    /// Whether the focused control can take text.
    func focusedTarget() -> FocusedTarget
    /// Replaces the selection through Accessibility; true only when the change was verified.
    func insertViaAccessibility(_ text: String) -> Bool
    /// Posts ⌘V; false if the key events could not be created.
    func postPaste() -> Bool
}

@MainActor
public enum InsertionFlow {
    public static func perform(
        text: String,
        autoPaste: Bool,
        restoreClipboard: Bool,
        backend: InsertionBackend,
        pasteboard: PasteboardAccess,
        shouldContinue: () -> Bool = { true }
    ) async -> InsertionResult {
        func copied(_ reason: CopyReason) -> InsertionResult {
            pasteboard.writeText(text)
            return InsertionResult(outcome: .copied(reason), restoreClipboard: nil)
        }

        guard shouldContinue() else { return InsertionResult(outcome: .cancelled, restoreClipboard: nil) }
        guard autoPaste else { return copied(.autoPasteOff) }
        guard backend.canUseAccessibility || backend.canPostKeys else { return copied(.needsAccessibility) }

        await backend.prepareTarget()
        // The user may have pressed Esc while the target app was coming forward.
        guard shouldContinue() else { return InsertionResult(outcome: .cancelled, restoreClipboard: nil) }

        if backend.focusedFieldIsSecure() { return copied(.secureField) }
        // Focus is certainly not on a text field: pasting would lose the words, so leave them ready to paste.
        if backend.focusedTarget() == .notEditable { return copied(.noTextField) }

        if backend.canUseAccessibility, backend.insertViaAccessibility(text) {
            return InsertionResult(outcome: .inserted, restoreClipboard: nil)
        }
        guard backend.canPostKeys else { return copied(.pasteNotPosted) }

        if restoreClipboard {
            let transaction = ClipboardTransaction(pasteboard: pasteboard)
            transaction.begin(text: text)
            guard backend.postPaste() else {
                // Paste never happened: leave the transcript on the clipboard so ⌘V works.
                return copied(.pasteNotPosted)
            }
            return InsertionResult(outcome: .pasted(restoresClipboard: true), restoreClipboard: { transaction.finish() })
        }

        pasteboard.writeTemporaryText(text)
        guard backend.postPaste() else { return copied(.pasteNotPosted) }
        return InsertionResult(outcome: .pasted(restoresClipboard: false), restoreClipboard: nil)
    }
}

/// Reads the current selection with ⌘C and puts the previous clipboard back, without touching secure fields.
@MainActor
public enum SelectionCapture {
    public static func read(
        pasteboard: PasteboardAccess,
        isSecureField: () -> Bool,
        canPostKeys: Bool,
        postCopy: () -> Bool,
        attempts: Int = 12,
        pause: () async -> Void
    ) async -> String? {
        guard canPostKeys, !isSecureField() else { return nil }
        let saved = pasteboard.snapshotItems()
        let before = pasteboard.changeCount
        guard postCopy() else { return nil }
        var text: String?
        var afterCopy: Int?
        for _ in 0..<attempts {
            await pause()
            if pasteboard.changeCount != before {
                afterCopy = pasteboard.changeCount
                text = pasteboard.readText()
                break
            }
        }
        // Only undo our own ⌘C; if the user copied something meanwhile, their copy wins.
        if let afterCopy,
           ClipboardTransaction.shouldRestore(ourChangeCount: afterCopy, currentChangeCount: pasteboard.changeCount) {
            pasteboard.restoreItems(saved)
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
