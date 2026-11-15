import ApplicationServices

enum SystemPermission {
    /// macOS 26+ surfaces synthetic input under Device Control and Data Access.
    /// Older releases report it through the Accessibility trust API.
    static var canInsertText: Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    /// Newer macOS releases surface this permission in Device Control and Data
    /// Access but may not mirror its state through the legacy preflight APIs.
    static var isManagedBySystemSettings: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    static func requestTextInsertionAccess() {
        if #available(macOS 10.15, *) {
            _ = CGRequestPostEventAccess()
        }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
