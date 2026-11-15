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
