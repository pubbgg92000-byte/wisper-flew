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
}

/// Puts text on the clipboard for a paste, then puts the user's previous clipboard back,
/// unless something else changed the clipboard in the meantime.
public final class ClipboardTransaction {
    private let pasteboard: PasteboardAccess
    private var saved: [PasteboardItemSnapshot]?
    private var ourChangeCount: Int?
    private var dictatedText: String?

    public init(pasteboard: PasteboardAccess) { self.pasteboard = pasteboard }

    public func begin(text: String) {
        saved = pasteboard.snapshotItems()
        dictatedText = text
        ourChangeCount = pasteboard.writeText(text)
    }

    /// Restore when the board is still ours. A change count bump that still holds the transcript
    /// is not a user copy. A different clipboard value means the user copied, and that copy wins.
    public static func shouldRestore(
        ourChangeCount: Int?,
        currentChangeCount: Int,
        currentText: String? = nil,
        dictatedText: String? = nil
    ) -> Bool {
        guard let ourChangeCount else { return false }
        if ourChangeCount == currentChangeCount { return true }
        if let dictatedText, currentText == dictatedText { return true }
        return false
    }

    /// Puts the previous clipboard back. Never writes the dictated transcript.
    @discardableResult public func finish() -> Bool {
        let snapshot = saved
        let dictated = dictatedText
        let expected = ourChangeCount
        saved = nil
        dictatedText = nil
        ourChangeCount = nil
        guard let snapshot else { return false }
        let currentText = pasteboard.readText()
        guard Self.shouldRestore(
            ourChangeCount: expected,
            currentChangeCount: pasteboard.changeCount,
            currentText: currentText,
            dictatedText: dictated
        ) else { return false }
        pasteboard.restoreItems(snapshot)
        return true
    }
}
