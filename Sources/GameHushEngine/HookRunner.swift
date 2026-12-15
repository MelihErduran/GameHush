import Darwin
import Foundation
import GameHushCore

public enum HookEvent: String, Hashable, Sendable {
    case on, off
}

public enum HookOutcome: Hashable, Sendable {
    case exited(status: Int32)
    case killedBySignal(Int32)
    /// Still running at the timeout, so it was stopped along with any children in its process group.
    case timedOut
    case failedToLaunch(reason: String)

    public var isSuccess: Bool { self == .exited(status: 0) }
}

public struct HookResult: Hashable, Sendable {
    /// File name inside the hook folder.
    public var script: String
    public var outcome: HookOutcome

    public init(script: String, outcome: HookOutcome) {
        self.script = script
        self.outcome = outcome
    }
}

/// Runs the user's scripts, one at a time.
///
/// Runs every visible, executable regular file in the folder (symlinks are followed), ordered by
/// the bytes of its name, so `10-a` runs before `9-b`. A failure or timeout never stops the rest.
///
/// Scripts inherit the app's environment plus:
/// - `GAMEHUSH_EVENT`: `on` or `off`
/// - `GAMEHUSH_GAME_NAME` and `GAMEHUSH_GAME_BUNDLE_ID`: always set, empty when unknown
public struct HookRunner: Sendable {
    public static let defaultTimeout: Duration = .seconds(10)
    /// Between SIGTERM and SIGKILL when a script is stopped.
    static let defaultKillGracePeriod: Duration = .seconds(2)
    /// Output kept per script for the log. The rest is read and thrown away.
    static let defaultOutputLimit = 8 * 1024

    private let timeout: Duration
    private let killGracePeriod: Duration
    private let outputLimit: Int

    /// - Parameter timeout: Per script.
    public init(timeout: Duration = HookRunner.defaultTimeout) {
        self.init(timeout: timeout, killGracePeriod: Self.defaultKillGracePeriod)
    }

    init(timeout: Duration, killGracePeriod: Duration, outputLimit: Int = HookRunner.defaultOutputLimit) {
        self.timeout = timeout
        self.killGracePeriod = killGracePeriod
        self.outputLimit = outputLimit
    }

    /// Returns one result per script that was tried, in order. A missing folder gives no results.
    ///
    /// Cancelling the calling task stops the running script the same way as a timeout (its result
    /// is how it ended) and skips the rest.
    public func run(_ event: HookEvent, in directory: URL, game: GameIdentity?) async -> [HookResult] {
        let scripts = Self.scripts(in: directory)
        guard !scripts.isEmpty else { return [] }
        let environment = Self.environment(event: event, game: game)
        var results: [HookResult] = []
        for name in scripts {
            guard !Task.isCancelled else {
                Log.hooks.notice("Skipping the remaining \(event.rawValue, privacy: .public) hooks: cancelled")
                break
            }
            let path = directory.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
            let outcome = await runScript(at: path, name: name, event: event, environment: environment)
            results.append(HookResult(script: name, outcome: outcome))
        }
        return results
    }

    private func runScript(at path: String, name: String, event: HookEvent, environment: [String]) async -> HookOutcome {
        let process: HookProcess
        do {
            process = try HookProcess.launch(path: path, environment: environment, outputLimit: outputLimit)
        } catch {
            Log.hooks.error(
                "\(event.rawValue, privacy: .public) hook \(name, privacy: .public) could not start: \(error.reason, privacy: .public)"
            )
            return .failedToLaunch(reason: error.reason)
        }
        Log.hooks.info("Running \(event.rawValue, privacy: .public) hook \(name, privacy: .public), pid \(process.pid, privacy: .public)")

        var timedOut = false
        switch await process.waitForExit(timeout: timeout) {
        case .exited:
            break
        case .timedOut:
            timedOut = true
            Log.hooks.error("\(event.rawValue, privacy: .public) hook \(name, privacy: .public) timed out; stopping it")
            await process.stop(gracePeriod: killGracePeriod)
        case .interrupted:
            Log.hooks.notice("\(event.rawValue, privacy: .public) hook \(name, privacy: .public) cancelled; stopping it")
            await process.stop(gracePeriod: killGracePeriod)
        }

        let (waitStatus, output) = process.finish()
        let outcome = timedOut ? .timedOut : HookOutcome(waitStatus: waitStatus)
        Self.log(output, of: name, event: event)
        if outcome.isSuccess {
            Log.hooks.info("\(event.rawValue, privacy: .public) hook \(name, privacy: .public) finished")
        } else {
            Log.hooks.error("\(event.rawValue, privacy: .public) hook \(name, privacy: .public) failed: \(outcome.logDescription, privacy: .public)")
        }
        return outcome
    }

    // MARK: - Choosing scripts

    static func scripts(in directory: URL) -> [String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            Log.hooks.error("Cannot list a hook folder: \(error.localizedDescription, privacy: .public)")
            return []
        }
        return names
            .filter { isRunnable(name: $0, in: directory) }
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private static func isRunnable(name: String, in directory: URL) -> Bool {
        guard !name.hasPrefix(".") else { return false }
        let url = directory.appending(path: name, directoryHint: .notDirectory)
        // Also hidden from Finder with `chflags hidden`.
        if (try? url.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true { return false }
        let path = url.path(percentEncoded: false)
        var info = stat()
        // stat, not lstat: symlinks are followed.
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Log.hooks.info("Skipping hook \(name, privacy: .public): not a regular file")
            return false
        }
        guard access(path, X_OK) == 0 else {
            Log.hooks.notice("Skipping hook \(name, privacy: .public): not executable (chmod +x it to run it)")
            return false
        }
        return true
    }

    static func environment(event: HookEvent, game: GameIdentity?) -> [String] {
        var environment = ProcessInfo.processInfo.environment
        environment["GAMEHUSH_EVENT"] = event.rawValue
        environment["GAMEHUSH_GAME_NAME"] = game?.name ?? ""
        environment["GAMEHUSH_GAME_BUNDLE_ID"] = game?.bundleIdentifier ?? ""
        return environment.map { "\($0.key)=\($0.value)" }
    }

    // MARK: - Logging

    /// Unified logging cuts messages off at about 1 KB, so long output goes out in pieces.
    private static let logChunkSize = 900

    /// Output is logged readable, not private: it is there so that users can debug their own scripts.
    private static func log(_ output: OutputCollector.Captured, of name: String, event: HookEvent) {
        let bytes = output.data
        var start = bytes.startIndex
        while start < bytes.endIndex {
            var end = min(start + logChunkSize, bytes.endIndex)
            // Prefer to break after a newline.
            if end < bytes.endIndex, let newline = bytes[start..<end].lastIndex(of: UInt8(ascii: "\n")) {
                end = newline + 1
            }
            var text = String(decoding: bytes[start..<end], as: UTF8.self)
            if text.hasSuffix("\n") { text.removeLast() }
            Log.hooks.info("\(event.rawValue, privacy: .public) hook \(name, privacy: .public) output:\n\(text, privacy: .public)")
            start = end
        }
        if output.discardedByteCount > 0 {
            Log.hooks.info(
                "\(event.rawValue, privacy: .public) hook \(name, privacy: .public): \(output.discardedByteCount, privacy: .public) more bytes of output not logged"
            )
        }
    }
}

extension HookOutcome {
    /// Decodes a `waitpid` status. Swift does not import the WIFEXITED family of macros.
    init(waitStatus: Int32) {
        let signal = waitStatus & 0x7F
        if signal == 0 {
            self = .exited(status: (waitStatus >> 8) & 0xFF)
        } else {
            self = .killedBySignal(signal)
        }
    }

    var logDescription: String {
        switch self {
        case .exited(let status): "exit status \(status)"
        case .killedBySignal(let signal): "killed by signal \(signal) (\(String(cString: strsignal(signal))))"
        case .timedOut: "timed out"
        case .failedToLaunch(let reason): "could not start: \(reason)"
        }
    }
}
