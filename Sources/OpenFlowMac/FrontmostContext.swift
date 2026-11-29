import AppKit
import ApplicationServices
import OpenFlowCore

/// Reads where the user is typing: frontmost app, window title, and (optionally) selected text.
enum FrontmostContext {
    static func capture(includeSelection: Bool) -> AppContext {
        let app = NSWorkspace.shared.frontmostApplication
        var context = AppContext(bundleID: app?.bundleIdentifier, appName: app?.localizedName)
        guard SystemPermission.accessibilityTrusted, let pid = app?.processIdentifier else { return context }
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
        guard let text: String = copy(focused, kAXSelectedTextAttribute) else { return nil }
        return text.isEmpty ? nil : text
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
        if let subrole: String = copy(focused, kAXSubroleAttribute), subrole == kAXSecureTextFieldSubrole {
            return false
        }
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
