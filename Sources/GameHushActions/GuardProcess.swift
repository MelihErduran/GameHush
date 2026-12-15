import Foundation
import GameHushCore

/// Launches and supervises the `gamehush-guard` helper.
public actor GuardProcess: CrashGuarding {
    private let executableURL: URL
    private let sessionFile: URL

    /// The helper next to the running executable, both in the .app and under `swift run`.
    public static var bundledExecutableURL: URL {
        (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
            .deletingLastPathComponent()
            .appending(path: AppInfo.guardExecutableName, directoryHint: .notDirectory)
    }

    public init(executableURL: URL = GuardProcess.bundledExecutableURL, sessionFile: URL) {
        self.executableURL = executableURL
        self.sessionFile = sessionFile
    }

    // STUB: owned by the actions branch.
    public func ensureRunning() async throws {}
}
