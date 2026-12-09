import Foundation

/// Decides whether an Accessibility "replace selected text" really changed the field, from what the field
/// reported before and after. A wrong "no" makes OpenFlow fall back to ⌘V and type the text twice, so any
/// change to the field's value counts as inserted, even when the app normalised the text (line endings,
/// smart quotes, autocorrect) and the value no longer contains it verbatim.
public enum AccessibilityInsertCheck {
    public enum Verdict: Equatable, Sendable {
        /// The field changed: do not paste again.
        case inserted
        /// The field reports the same value as before: the app ignored the write, so ⌘V is safe.
        case unchanged
        /// The field exposes no readable value or selection, so there is no way to tell.
        case unknown
    }

    public static func verdict(text: String, beforeValue: String?, afterValue: String?,
                               beforeSelected: String?, afterSelected: String?) -> Verdict {
        if let afterValue {
            if afterValue != beforeValue { return .inserted }
            // Same value. Only a no-op replacement (selection already equal to the text) can look like this.
            if let beforeSelected, beforeSelected == text, !text.isEmpty { return .inserted }
            return .unchanged
        }
        if let afterSelected, afterSelected == text, afterSelected != beforeSelected { return .inserted }
        if afterSelected != nil || beforeSelected != nil || beforeValue != nil { return .unchanged }
        return .unknown
    }
}
