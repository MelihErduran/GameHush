import Foundation
import ServiceManagement

/// What the "Launch at login" item shows.
enum LaunchAtLoginState: Equatable {
    /// Not running from an app bundle, as under `swift run`, so there is nothing to register.
    case unavailable
    case off
    case on
    /// Registered, but the user has to allow it in System Settings.
    case needsApproval

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .on
        case .requiresApproval: self = .needsApproval
        case .notRegistered, .notFound: self = .off
        @unknown default: self = .off
        }
    }

    var isOn: Bool { self == .on || self == .needsApproval }
}

/// The app's login item. The user can change it in System Settings at any time, so the status is
/// read from the system every time and never kept.
@MainActor
enum LaunchAtLogin {
    static var state: LaunchAtLoginState {
        guard canRegister(bundleURL: Bundle.main.bundleURL, bundleIdentifier: Bundle.main.bundleIdentifier) else {
            return .unavailable
        }
        return LaunchAtLoginState(SMAppService.mainApp.status)
    }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// `SMAppService.mainApp` describes the bundle the process runs from. A bare executable has none.
    nonisolated static func canRegister(bundleURL: URL, bundleIdentifier: String?) -> Bool {
        bundleURL.pathExtension == "app" && bundleIdentifier != nil
    }
}
