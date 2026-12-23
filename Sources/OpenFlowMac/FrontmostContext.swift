import AppKit
import ApplicationServices
import Carbon.HIToolbox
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
        guard let focused: AXUIElement = copy(axApp, kAXFocusedUIElementAttribute) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        guard !isSecureElement(focused) else { return nil }
        guard let text: String = copy(focused, kAXSelectedTextAttribute) else { return nil }
        return text.isEmpty ? nil : text
    }

    /// True when the focused control is a password / secure text field.
    /// Used before selection reads, ⌘C, Accessibility insert, and ⌘V.
    static func isFocusedFieldSecure(pid: pid_t? = nil) -> Bool {
        if SystemPermission.accessibilityTrusted {
            if let pid, pid > 0, pid != ProcessInfo.processInfo.processIdentifier {
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(axApp, 0.25)
                if let focused: AXUIElement = copy(axApp, kAXFocusedUIElementAttribute) {
                    AXUIElementSetMessagingTimeout(focused, 0.25)
                    return isSecureElement(focused)
                }
            }
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.25)
            if let focused: AXUIElement = copy(system, kAXFocusedUIElementAttribute) {
                AXUIElementSetMessagingTimeout(focused, 0.25)
                return isSecureElement(focused)
            }
        }
        // Fallback when Accessibility cannot inspect the focused control (e.g. SecurityAgent prompt or PostEvent-only grant).
        return IsSecureEventInputEnabled()
    }

    static func isSecureElement(_ element: AXUIElement) -> Bool {
        if let subrole: String = copy(element, kAXSubroleAttribute), subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        if let role: String = copy(element, kAXRoleAttribute), role == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    /// Inserts `text` at the caret in the focused text field, or replaces the current selection.
    /// Refuses secure fields and OpenFlow's own process.
    static func insertIntoFocusedField(_ text: String, targetPID: pid_t? = nil) -> AccessibilityInsertResult {
        guard SystemPermission.accessibilityTrusted else { return .unsupported }
        let focused: AXUIElement? = {
            if let targetPID, targetPID > 0, targetPID != ProcessInfo.processInfo.processIdentifier {
                let axApp = AXUIElementCreateApplication(targetPID)
                AXUIElementSetMessagingTimeout(axApp, 0.35)
                if let el: AXUIElement = copy(axApp, kAXFocusedUIElementAttribute) { return el }
            }
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.35)
            return copy(system, kAXFocusedUIElementAttribute)
        }()
        guard let focused else {
            return IsSecureEventInputEnabled() ? .secureField : .unsupported
        }
        var pid: pid_t = 0
        AXUIElementGetPid(focused, &pid)
        if pid == ProcessInfo.processInfo.processIdentifier { return .unsupported }
        AXUIElementSetMessagingTimeout(focused, 0.35)
        if isSecureElement(focused) { return .secureField }

        let beforeValue: String? = copy(focused, kAXValueAttribute)
        let beforeSelected: String? = copy(focused, kAXSelectedTextAttribute)
        guard AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            return .unsupported
        }
        let afterValue: String? = copy(focused, kAXValueAttribute)
        if let afterValue, afterValue != beforeValue, afterValue.contains(text) {
            return .inserted
        }
        let afterSelected: String? = copy(focused, kAXSelectedTextAttribute)
        if let afterSelected, afterSelected == text, afterSelected != beforeSelected {
            return .inserted
        }
        return .unsupported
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
