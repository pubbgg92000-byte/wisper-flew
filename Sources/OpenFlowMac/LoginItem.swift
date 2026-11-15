import ServiceManagement

enum LoginItem {
    static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    static func apply(enabled: Bool) throws {
        guard isBundledApp else { return }
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled:
            if !enabled { try service.unregister() }
        case .requiresApproval:
            if !enabled { try service.unregister() }
        case .notRegistered, .notFound:
            if enabled { try service.register() }
        @unknown default:
            if enabled { try service.register() }
        }
    }

    static var needsApproval: Bool {
        isBundledApp && SMAppService.mainApp.status == .requiresApproval
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
