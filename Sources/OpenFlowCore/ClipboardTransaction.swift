import Foundation

/// One pasteboard item: UTI type → raw data.
public struct PasteboardItemSnapshot: Sendable, Equatable {
    public var representations: [String: Data]
    public init(representations: [String: Data]) { self.representations = representations }
}

/// Minimal pasteboard surface so clipboard restore logic can be unit-tested.
public protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    func snapshotItems() -> [PasteboardItemSnapshot]
    /// Replaces contents with `items`; returns the new change count.
    @discardableResult func restoreItems(_ items: [PasteboardItemSnapshot]) -> Int
    /// Replaces contents with `text`; returns the new change count.
    @discardableResult func writeText(_ text: String) -> Int
    func readText() -> String?
    /// Marks subsequent writes as transient for clipboard managers when supported.
    func setTransient(_ transient: Bool)
}

public extension PasteboardAccess {
    func setTransient(_ transient: Bool) {}
}

/// Puts text on the clipboard for a paste, then puts the user's previous clipboard back,
/// unless something else changed the clipboard in the meantime.
public final class ClipboardTransaction {
    private let pasteboard: PasteboardAccess
    private var saved: [PasteboardItemSnapshot]?
    private var ourChangeCount: Int?

    public init(pasteboard: PasteboardAccess) { self.pasteboard = pasteboard }

    public func begin(text: String) {
        saved = pasteboard.snapshotItems()
        ourChangeCount = pasteboard.writeText(text)
    }

    public static func shouldRestore(ourChangeCount: Int?, currentChangeCount: Int) -> Bool {
        guard let ourChangeCount else { return false }
        return ourChangeCount == currentChangeCount
    }

    /// Returns true if the previous contents were restored. Never writes the transcript back onto the pasteboard.
    @discardableResult public func finish() -> Bool {
        defer { saved = nil; ourChangeCount = nil }
        guard let saved, Self.shouldRestore(ourChangeCount: ourChangeCount, currentChangeCount: pasteboard.changeCount) else { return false }
        pasteboard.restoreItems(saved)
        return true
    }
}

// MARK: - Monotonic dictation generation tracker

/// Tracks active dictation generations so a cancelled or superseded take can never insert text.
public struct DictationGenerationTracker: Sendable {
    private var nextID: UInt64 = 0
    public private(set) var activeID: UInt64?

    public init() {}

    @discardableResult
    public mutating func begin() -> UInt64 {
        nextID &+= 1
        activeID = nextID
        return nextID
    }

    public mutating func cancelCurrent() {
        activeID = nil
    }

    public mutating func complete(_ id: UInt64) {
        if activeID == id { activeID = nil }
    }

    public func isActive(_ id: UInt64) -> Bool {
        activeID == id
    }
}

// MARK: - Provider-neutral insertion & selection coordinator

public enum AccessibilityInsertResult: Equatable, Sendable {
    case inserted
    case secureField
    case unsupported
}

public enum TextInsertionOutcome: Equatable, Sendable {
    case pasted
    case copiedOnly(String)
    case cancelled
}

public enum InsertionCoordinator {
    /// Executes text insertion honestly:
    /// - Never touches the clipboard when Accessibility insertion succeeds.
    /// - Refuses secure fields for both Accessibility and Command-V.
    /// - Reports `.copiedOnly` when auto-paste is off, permissions are missing, target is secure, or Command-V cannot be posted.
    /// - Never writes the transcript back onto the pasteboard after `ClipboardTransaction.finish()`.
    /// - Aborts without inserting if `isCancelled()` becomes true.
    public static func insert(
        _ text: String,
        autoPaste: Bool,
        restoreClipboard: Bool,
        restoreDelay: TimeInterval,
        pasteboard: PasteboardAccess,
        isolation: isolated (any Actor)? = #isolation,
        isCancelled: () -> Bool = { false },
        canUseAccessibility: () -> Bool,
        canPostEvents: () -> Bool,
        prepareTargetApp: () async -> Bool,
        isSecureField: () -> Bool,
        tryAccessibilityInsert: (String) -> AccessibilityInsertResult,
        postPasteShortcut: () -> Bool,
        settleAfterPaste: () async -> Void = {},
        scheduleRestore: (TimeInterval, @escaping () -> Void) -> Void
    ) async -> TextInsertionOutcome {
        guard !isCancelled() else { return .cancelled }

        guard autoPaste else {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Auto-paste is off — copied to the clipboard.")
        }

        let hasAX = canUseAccessibility()
        let hasPost = canPostEvents()
        guard hasAX || hasPost else {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V.")
        }

        let hasExternalTarget = await prepareTargetApp()
        guard !isCancelled() else { return .cancelled }

        guard hasExternalTarget else {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Copied to the clipboard — focus a text field and press ⌘V.")
        }

        if isSecureField() {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: OpenFlow will not paste into a password or secure field.")
        }

        if hasAX {
            switch tryAccessibilityInsert(text) {
            case .inserted:
                return .pasted
            case .secureField:
                pasteboard.setTransient(false)
                pasteboard.writeText(text)
                return .copiedOnly("Copied, but not pasted: OpenFlow will not paste into a password or secure field.")
            case .unsupported:
                break
            }
        }

        guard hasPost else {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: allow OpenFlow under Privacy & Security → Accessibility, then press ⌘V.")
        }

        if isSecureField() {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            return .copiedOnly("Copied, but not pasted: OpenFlow will not paste into a password or secure field.")
        }

        guard !isCancelled() else { return .cancelled }

        if restoreClipboard {
            pasteboard.setTransient(true)
            let transaction = ClipboardTransaction(pasteboard: pasteboard)
            transaction.begin(text: text)
            guard postPasteShortcut() else {
                _ = transaction.finish()
                pasteboard.setTransient(false)
                pasteboard.writeText(text)
                return .copiedOnly("Copied, but could not send ⌘V — press ⌘V to paste.")
            }
            await settleAfterPaste()
            scheduleRestore(restoreDelay) {
                pasteboard.setTransient(false)
                _ = transaction.finish()
            }
            return .pasted
        } else {
            pasteboard.setTransient(false)
            pasteboard.writeText(text)
            guard postPasteShortcut() else {
                return .copiedOnly("Copied, but could not send ⌘V — press ⌘V to paste.")
            }
            await settleAfterPaste()
            return .pasted
        }
    }

    /// Copies the selection via Command-C while refusing secure fields and restoring the previous clipboard.
    public static func copySelection(
        pasteboard: PasteboardAccess,
        isolation: isolated (any Actor)? = #isolation,
        canPostEvents: () -> Bool,
        isSecureField: () -> Bool,
        postCopyShortcut: () -> Bool,
        pollStep: () async -> Void
    ) async -> String? {
        guard canPostEvents(), !isSecureField() else { return nil }
        let saved = pasteboard.snapshotItems()
        let before = pasteboard.changeCount
        guard postCopyShortcut() else { return nil }
        var captured: String?
        for _ in 0..<12 {
            await pollStep()
            if pasteboard.changeCount != before {
                captured = pasteboard.readText()
                break
            }
        }
        if pasteboard.changeCount != before {
            pasteboard.restoreItems(saved)
        }
        guard let captured, !captured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return captured
    }
}
