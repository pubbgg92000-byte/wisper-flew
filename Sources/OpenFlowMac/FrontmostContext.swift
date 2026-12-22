import AppKit
import ApplicationServices
import OpenFlowCore

/// Reads where the user is typing: frontmost app, window title, and (optionally) selected text.
enum FrontmostContext {
    static func capture(includeSelection: Bool) -> AppContext {
        let app = NSWorkspace.shared.frontmostApplication
        return capture(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier, appName: app?.localizedName, includeSelection: includeSelection)
    }

    /// Same, for an app that is already known. Safe to run off the main thread: it only talks to Accessibility.
    static func capture(pid: pid_t?, bundleID: String?, appName: String?, includeSelection: Bool) -> AppContext {
        var context = AppContext(bundleID: bundleID, appName: appName)
        guard SystemPermission.accessibilityTrusted, let pid else { return context }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        if let window: AXUIElement = copy(axApp, kAXFocusedWindowAttribute) {
            context.windowTitle = copy(window, kAXTitleAttribute)
        }
        if includeSelection {
            context.selectedText = selectedText(in: axApp)
        }
        return context
    }

    static func selectedText(in axApp: AXUIElement) -> String? {
        guard let focused: AXUIElement = copy(axApp, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        // Never read what is selected inside a password field.
        if isSecure(focused) { return nil }
        guard let text: String = copy(focused, kAXSelectedTextAttribute) else { return nil }
        return text.isEmpty ? nil : text
    }

    /// True when the system-wide focused control is a password / secure text field.
    /// Used before ⌘C, ⌘V and selection reads. Needs Accessibility; without it nothing can be checked.
    static func focusedFieldIsSecure() -> Bool {
        guard SystemPermission.accessibilityTrusted else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        guard let focused: AXUIElement = copy(system, kAXFocusedUIElementAttribute) else { return false }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        return isSecure(focused)
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        let subrole: String? = copy(element, kAXSubroleAttribute)
        return subrole == kAXSecureTextFieldSubrole
    }

    /// The focused text control (outside OpenFlow, never a secure field) and its full text.
    /// Attempts `AXManualAccessibility` for Electron/Chromium apps (e.g. VS Code, Cursor, Slack) if the first read
    /// finds no text, though Monaco editors and terminals still may not expose full buffer text.
    static func focusedTextSnapshot(maxLength: Int = 200_000) -> (element: AXUIElement, text: String)? {
        guard SystemPermission.accessibilityTrusted else { return nil }
        if let hit = readFocusedElement(maxLength: maxLength) { return hit }
        // Best-effort opt-in for Electron/Chromium apps whose AX tree stays off until requested.
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            let axApp = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.25)
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if let hit = readFocusedElement(maxLength: maxLength) { return hit }
        }
        return nil
    }

    private static func readFocusedElement(maxLength: Int) -> (element: AXUIElement, text: String)? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        guard let focused: AXUIElement = copy(system, kAXFocusedUIElementAttribute) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(focused, &pid)
        if pid == ProcessInfo.processInfo.processIdentifier { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        if isSecure(focused) { return nil }
        guard let text = textValue(of: focused, maxLength: maxLength), !text.isEmpty else { return nil }
        return (focused, text)
    }

    /// Current text of a control found earlier, or nil if it no longer answers.
    /// Returns "" when the control is displaying its placeholder text so placeholders are never mistaken for edits.
    static func textValue(of element: AXUIElement, maxLength: Int = 200_000) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.25)
        if isSecure(element) { return nil }
        let placeholder: String? = copy(element, kAXPlaceholderValueAttribute)
        if let text: String = copy(element, kAXValueAttribute) {
            guard text.count <= maxLength else { return nil }
            if let placeholder, !placeholder.isEmpty, text == placeholder { return "" }
            return text
        }
        // Fallback for Chromium/Electron text controls that expose text via parameterized string ranges.
        if let count: Int = copy(element, kAXNumberOfCharactersAttribute), count > 0, count <= maxLength {
            var cfRange = CFRange(location: 0, length: count)
            if let rangeValue = AXValueCreate(.cfRange, &cfRange) {
                var value: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &value) == .success,
                   let text = value as? String {
                    if let placeholder, !placeholder.isEmpty, text == placeholder { return "" }
                    return text
                }
            }
        }
        return nil
    }

    /// Inserts `text` at the caret in the focused text field, or replaces the current selection.
    /// Returns false for secure fields and for controls that do not accept selected text.
    static func insertIntoFocusedField(_ text: String) -> Bool {
        guard SystemPermission.accessibilityTrusted else { return false }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.35)
        guard let focused: AXUIElement = copy(system, kAXFocusedUIElementAttribute) else { return false }
        var pid: pid_t = 0
        AXUIElementGetPid(focused, &pid)
        if pid == ProcessInfo.processInfo.processIdentifier { return false }
        AXUIElementSetMessagingTimeout(focused, 0.35)
        if isSecure(focused) { return false }
        let beforeValue: String? = copy(focused, kAXValueAttribute)
        let beforeSelected: String? = copy(focused, kAXSelectedTextAttribute)
        guard AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else { return false }
        let afterValue: String? = copy(focused, kAXValueAttribute)
        if let afterValue, afterValue != beforeValue, afterValue.contains(text) { return true }
        let afterSelected: String? = copy(focused, kAXSelectedTextAttribute)
        if let afterSelected, afterSelected == text, afterSelected != beforeSelected { return true }
        return false
    }

    private static func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
        if T.self == AXUIElement.self {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! T)
        }
        return value as? T
    }
}
