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

    public init(pasteboard: PasteboardAccess) { self.pasteboard = pasteboard }

    public func begin(text: String) {
        saved = pasteboard.snapshotItems()
        ourChangeCount = pasteboard.writeText(text)
    }

    public static func shouldRestore(ourChangeCount: Int?, currentChangeCount: Int) -> Bool {
        guard let ourChangeCount else { return false }
        return ourChangeCount == currentChangeCount
    }

    /// Returns true if the previous contents were restored.
    @discardableResult public func finish() -> Bool {
        defer { saved = nil; ourChangeCount = nil }
        guard let saved, Self.shouldRestore(ourChangeCount: ourChangeCount, currentChangeCount: pasteboard.changeCount) else { return false }
        pasteboard.restoreItems(saved)
        return true
    }
}
