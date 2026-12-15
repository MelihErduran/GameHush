import Foundation
import os

public enum AppInfo {
    public static let name = "GameHush"
    /// Also the os.Logger subsystem. Must match `CFBundleIdentifier` in Support/Info.plist.
    public static let bundleIdentifier = "io.github.meliherduran.GameHush"
    public static let guardExecutableName = "gamehush-guard"
}

/// Every file GameHush reads or writes. Tests pass a temporary `root`.
public struct AppPaths: Hashable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public static var standard: AppPaths {
        AppPaths(root: URL.applicationSupportDirectory.appending(path: AppInfo.name, directoryHint: .isDirectory))
    }

    public var sessionFile: URL { root.appending(path: "session.json", directoryHint: .notDirectory) }
    public var lockFile: URL { root.appending(path: "instance.lock", directoryHint: .notDirectory) }
    public var hooksDirectory: URL { root.appending(path: "hooks", directoryHint: .isDirectory) }
    public var onHooksDirectory: URL { hooksDirectory.appending(path: "on.d", directoryHint: .isDirectory) }
    public var offHooksDirectory: URL { hooksDirectory.appending(path: "off.d", directoryHint: .isDirectory) }

    /// Creates the support folder and both hook folders if they are missing.
    public func createDirectories() throws {
        for directory in [root, onHooksDirectory, offHooksDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}

/// Shared loggers. Follow along with:
/// `/usr/bin/log stream --level info --predicate 'subsystem == "io.github.meliherduran.GameHush"'`
///
/// macOS keeps `notice` and above for days but `info` only for minutes. Use `notice` for what a bug
/// report needs, such as each change that is made or undone, and `info` for detail and script output.
public enum Log {
    public static let app = Logger(subsystem: AppInfo.bundleIdentifier, category: "app")
    public static let detector = Logger(subsystem: AppInfo.bundleIdentifier, category: "detector")
    public static let engine = Logger(subsystem: AppInfo.bundleIdentifier, category: "engine")
    public static let actions = Logger(subsystem: AppInfo.bundleIdentifier, category: "actions")
    public static let hooks = Logger(subsystem: AppInfo.bundleIdentifier, category: "hooks")
    public static let crashGuard = Logger(subsystem: AppInfo.bundleIdentifier, category: "guard")
}
