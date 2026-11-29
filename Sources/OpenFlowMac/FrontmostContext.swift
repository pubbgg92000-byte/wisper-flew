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
        if isSecure(focused) { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        guard let text: String = copy(focused, kAXSelectedTextAttribute) else { return nil }
        return text.isEmpty ? nil : text
    }

    static func focusedElement() -> AXUIElement? {
        guard SystemPermission.accessibilityTrusted,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        return copy(axApp, kAXFocusedUIElementAttribute)
    }

    /// True when the focused control is a password or other secure field.
    static func focusedFieldIsSecure() -> Bool {
        guard let focused = focusedElement() else { return false }
        return isSecure(focused)
    }

    static func isSecure(_ element: AXUIElement) -> Bool {
        let role: String? = copy(element, kAXRoleAttribute)
        let subrole: String? = copy(element, kAXSubroleAttribute)
        let markers: Set<String> = ["AXSecureTextField", "AXPasswordField"]
        if let role, markers.contains(role) { return true }
        if let subrole, markers.contains(subrole) { return true }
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
