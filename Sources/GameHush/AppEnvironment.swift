import Foundation
import GameHushCore

/// Where the app keeps its files and which engine it runs.
struct AppEnvironment {
    var paths: AppPaths
    var makeEngine: (AppPaths) -> any AutomationControlling

    static func current() -> AppEnvironment {
        #if DEBUG
        if let override = debugOverride(ProcessInfo.processInfo.environment) {
            return override
        }
        #endif
        return AppEnvironment(paths: .standard, makeEngine: Composition.makeEngine(paths:))
    }
}

#if DEBUG
extension AppEnvironment {
    /// Debug builds only. Runs the real app shell against `FakeAutomationEngine`, so that the menu
    /// and the lifecycle can be tried without touching the real support folder, settings or
    /// Spotlight shortcut:
    ///
    /// - `GAMEHUSH_DEBUG_SUPPORT_DIR`: use this folder instead of Application Support. Required.
    /// - `GAMEHUSH_DEBUG_STATE`: one of `FakeAutomationEngine.Scenario`, default `idle`.
    /// - `GAMEHUSH_DEBUG_SHUTDOWN_SECONDS`: how long the fake's `shutdown()` takes, default 0.
    ///
    /// The fake logs its calls to `fake-engine.log` in that folder.
    static func debugOverride(_ environment: [String: String]) -> AppEnvironment? {
        guard let root = environment["GAMEHUSH_DEBUG_SUPPORT_DIR"], !root.isEmpty else { return nil }
        let paths = AppPaths(root: URL(filePath: root, directoryHint: .isDirectory))
        let scenario = environment["GAMEHUSH_DEBUG_STATE"].flatMap(FakeAutomationEngine.Scenario.init) ?? .idle
        let shutdownSeconds = environment["GAMEHUSH_DEBUG_SHUTDOWN_SECONDS"].flatMap(Int.init) ?? 0
        Log.app.notice("Debug: fake engine in scenario \(scenario.rawValue, privacy: .public)")
        return AppEnvironment(paths: paths) { paths in
            FakeAutomationEngine(
                status: scenario.status,
                eventLog: paths.root.appending(path: "fake-engine.log", directoryHint: .notDirectory),
                shutdownDuration: .seconds(shutdownSeconds)
            )
        }
    }
}
#endif
