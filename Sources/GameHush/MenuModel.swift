import AppKit
import GameHushCore
import Observation
import os

/// State behind the menu. Follows the engine from launch, so the icon is right before the menu
/// is ever opened, and passes the user's choices back to it.
@MainActor
@Observable
final class MenuModel {
    private(set) var status = EngineStatus()
    private(set) var launchAtLoginError: String?
    private(set) var hooksFolderError: String?

    /// Changing it makes SwiftUI read `launchAtLogin` again. It holds no state of its own.
    private var launchAtLoginReads = 0

    @ObservationIgnored private let engine: any AutomationControlling
    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var menuObserver: (any NSObjectProtocol)?

    init(engine: any AutomationControlling, paths: AppPaths) {
        self.engine = engine
        self.paths = paths
        statusTask = Task { [weak self, engine] in
            for await status in await engine.statusUpdates() {
                guard let self else { return }
                self.status = status
            }
        }
        // MenuBarExtra gives no "menu will open" callback, but its menu is an NSMenu, and this
        // app shows no other menus.
        menuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.launchAtLoginReads += 1 }
        }
    }

    var presentation: MenuPresentation { MenuPresentation(status) }

    /// Read from the system on every access.
    var launchAtLogin: LaunchAtLoginState {
        _ = launchAtLoginReads
        return LaunchAtLogin.state
    }

    func setAction(_ id: ActionID, enabled: Bool) {
        Task { await engine.setAction(id, enabled: enabled) }
    }

    func setAutomationPaused(_ paused: Bool) {
        Task { await engine.setAutomationPaused(paused) }
    }

    func restoreEverything() {
        Task { await engine.restoreEverything() }
    }

    func openHooksFolder() {
        do {
            try paths.createDirectories()
        } catch {
            Log.app.error("Could not create the hooks folders: \(error.localizedDescription)")
            hooksFolderError = "Couldn't create the hooks folder: \(error.localizedDescription)"
            return
        }
        if NSWorkspace.shared.open(paths.hooksDirectory) {
            hooksFolderError = nil
        } else {
            Log.app.error("Finder did not open the hooks folder")
            hooksFolderError = "Couldn't open the hooks folder"
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchAtLoginError = nil
        } catch {
            let nsError = error as NSError
            Log.app.error(
                "Launch at login could not be turned \(enabled ? "on" : "off", privacy: .public): \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public) \(nsError.localizedDescription, privacy: .public)"
            )
            launchAtLoginError = "Launch at login failed: \(nsError.localizedDescription)"
        }
        launchAtLoginReads += 1
    }

    func openLoginItemsSettings() {
        LaunchAtLogin.openSettings()
    }
}
