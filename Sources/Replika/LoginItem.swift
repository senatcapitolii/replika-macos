import ServiceManagement

enum LoginItem {
    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static func setEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        let isRegistered = service.status == .enabled || service.status == .requiresApproval
        if enabled && !isRegistered {
            try service.register()
        } else if !enabled && isRegistered {
            try service.unregister()
        }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static var statusDescription: String {
        switch status {
        case .enabled: "Login item: enabled"
        case .requiresApproval: "Login item: requires approval"
        case .notRegistered: "Login item: not registered"
        case .notFound: "Login item: application not found"
        @unknown default: "Login item: unknown status"
        }
    }
}
