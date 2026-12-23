import Foundation

/// How the text reached the target app.
public enum InsertionRoute: String, Sendable, Equatable {
    /// Written into the focused field through Accessibility and read back. The clipboard was not touched.
    case accessibility
    /// Command-V was posted with the text on the clipboard.
    case pasteShortcut
}

/// Why the text was left on the clipboard instead of being pasted.
public enum InsertionSkipReason: String, Sendable, Equatable {
    case autoPasteOff
    case missingPermission
    case secureField
    case pasteNotPosted

    public var message: String {
        switch self {
        case .autoPasteOff:
            "Auto-paste is off — copied to the clipboard."
        case .missingPermission:
            "Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V."
        case .secureField:
            "Copied, but not pasted: OpenFlow does not type into password fields. Press ⌘V yourself if you want it there."
        case .pasteNotPosted:
            "Copied, but not pasted: the paste keystroke could not be sent. Press ⌘V."
        }
    }
}

public enum InsertionOutcome: Equatable, Sendable {
    case inserted(InsertionRoute)
    /// Nothing was pasted. The text is on the clipboard.
    case copiedOnly(InsertionSkipReason)
    /// The dictation was cancelled before anything was written anywhere.
    case cancelled
}

/// The system operations an insertion needs, so the decision logic can be tested without a real app.
public protocol InsertionEnvironment: AnyObject {
    var canUseAccessibility: Bool { get }
    var canPostEvents: Bool { get }
    /// True when the keyboard focus is in a password field.
    func focusedFieldIsSecure() -> Bool
    /// Writes `text` at the caret and returns true only if the field confirms the change.
    func insertViaAccessibility(_ text: String) -> Bool
    /// Posts Command-V. Returns false when the keystroke could not be created or sent.
    func postPasteShortcut() -> Bool
}

public struct InsertionResult {
    public let outcome: InsertionOutcome
    /// Set when the user's previous clipboard should be put back once the target app has read the paste.
    public let pendingRestore: ClipboardTransaction?

    public init(outcome: InsertionOutcome, pendingRestore: ClipboardTransaction? = nil) {
        self.outcome = outcome
        self.pendingRestore = pendingRestore
    }
}

public enum InsertionFlow {
    /// Tries Accessibility, then Command-V, and reports what actually happened.
    /// The clipboard keeps the text only when it was not pasted (or when restore is off).
    public static func perform(
        text: String,
        autoPaste: Bool,
        restoreClipboard: Bool,
        pasteboard: PasteboardAccess,
        environment: InsertionEnvironment,
        isCancelled: () -> Bool = { false }
    ) -> InsertionResult {
        if isCancelled() { return InsertionResult(outcome: .cancelled) }
        func copied(_ reason: InsertionSkipReason) -> InsertionResult {
            pasteboard.writeText(text)
            return InsertionResult(outcome: .copiedOnly(reason))
        }
        guard autoPaste else { return copied(.autoPasteOff) }
        let accessibility = environment.canUseAccessibility
        guard accessibility || environment.canPostEvents else { return copied(.missingPermission) }
        if accessibility, environment.focusedFieldIsSecure() { return copied(.secureField) }
        if accessibility, environment.insertViaAccessibility(text) {
            return InsertionResult(outcome: .inserted(.accessibility))
        }
        guard environment.canPostEvents else { return copied(.missingPermission) }
        guard restoreClipboard else {
            pasteboard.writeText(text)
            return InsertionResult(outcome: environment.postPasteShortcut() ? .inserted(.pasteShortcut) : .copiedOnly(.pasteNotPosted))
        }
        let transaction = ClipboardTransaction(pasteboard: pasteboard)
        transaction.begin(text: text)
        guard environment.postPasteShortcut() else {
            // Nothing was pasted, so the text stays on the clipboard as an ordinary copy.
            return copied(.pasteNotPosted)
        }
        return InsertionResult(outcome: .inserted(.pasteShortcut), pendingRestore: transaction)
    }
}

public enum SecureFieldPolicy {
    public static let secureTextFieldSubrole = "AXSecureTextField"

    /// Password fields are never read, copied from, or typed into.
    public static func isSecure(subrole: String?) -> Bool {
        subrole == secureTextFieldSubrole
    }
}
