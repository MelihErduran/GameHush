import Darwin
import Foundation
import GameHushCore

/// The body of the `gamehush-guard` executable. It lives here rather than in that target so that
/// tests can reach its parts.
///
/// `GuardProcess` starts it with the app's PID and the session file. Once it is watching the app, it
/// writes `ready` to standard output. When the app exits, however that happens, it follows the
/// "Guard process" section of docs/ARCHITECTURE.md and exits. It never writes the session file.
public enum CrashGuardCommand {
    static let readyLine = "ready"

    /// Runs the guard and returns its exit status.
    /// - Parameter makeStore: Opens the session file. The executable passes the engine's
    ///   `FileSessionStore`, which this module cannot depend on.
    public static func run(arguments: [String], makeStore: (URL) -> any SessionStoring) async -> Int32 {
        // The guard runs in its own session, so these only arrive when sent to it on purpose.
        // Ignoring them keeps it alive to do its job; a write to the app's closed pipe then fails
        // with EPIPE instead of ending the guard.
        signal(SIGINT, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)

        guard let options = GuardOptions(arguments: Array(arguments.dropFirst())) else {
            Log.crashGuard.error("Usage: gamehush-guard --parent-pid <pid> --session-file <path>")
            return EX_USAGE
        }
        let parent = options.parentPID

        // Before reporting ready, prove that the shortcut can be restored from this process.
        let hotKeys = SkyLightHotKeys()
        do {
            _ = try hotKeys.isEnabled(.spotlightSearch)
        } catch {
            Log.crashGuard.error("Cannot restore the shortcut: \(error.localizedDescription, privacy: .public)")
            return EX_UNAVAILABLE
        }

        do {
            if let watch = try ParentWatch(parent: parent) {
                reportReady()
                Log.crashGuard.info("Watching GameHush \(parent, privacy: .public)")
                await watch.waitForExit()
                Log.crashGuard.notice("GameHush \(parent, privacy: .public) has exited")
            } else {
                Log.crashGuard.error("GameHush \(parent, privacy: .public) exited before the guard was watching")
            }
        } catch {
            Log.crashGuard.error("Cannot watch GameHush: \(error.localizedDescription, privacy: .public)")
            return EX_OSERR
        }

        let restorer = CrashRestorer(
            store: makeStore(options.sessionFile),
            action: SpotlightShortcutAction(crashGuard: GuardOnlyUndoes(), hotKeys: hotKeys),
            clock: ContinuousClock()
        )
        return await restorer.restoreAfterAppExit() ? EXIT_SUCCESS : EXIT_FAILURE
    }

    private static func reportReady() {
        let line = Array("\(readyLine)\n".utf8)
        _ = line.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
        // The app stops reading after this line, so nothing else may go to its pipe.
        let devNull = open("/dev/null", O_WRONLY)
        if devNull >= 0 {
            dup2(devNull, STDOUT_FILENO)
            close(devNull)
        }
    }
}

/// The guard's command line, built by `GuardProcess` and parsed by the guard.
struct GuardOptions: Equatable {
    var parentPID: pid_t
    var sessionFile: URL

    init(parentPID: pid_t, sessionFile: URL) {
        self.parentPID = parentPID
        self.sessionFile = sessionFile
    }

    /// Accepts exactly `--parent-pid <pid> --session-file <absolute path>`, in either order.
    init?(arguments: [String]) {
        var values: [String: String] = [:]
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            guard ["--parent-pid", "--session-file"].contains(flag), values[flag] == nil,
                let value = rest.popFirst()
            else { return nil }
            values[flag] = value
        }
        // PID 1 is launchd, which an orphaned guard reports as its parent: never the app.
        guard let pid = values["--parent-pid"].flatMap({ pid_t($0) }), pid > 1,
            let path = values["--session-file"], path.hasPrefix("/")
        else { return nil }
        self.init(parentPID: pid, sessionFile: URL(filePath: path, directoryHint: .notDirectory))
    }

    var arguments: [String] {
        ["--parent-pid", String(parentPID), "--session-file", sessionFile.path]
    }
}

/// Learns of the app's exit however it happens: normal exit, crash or SIGKILL.
///
/// kqueue's NOTE_EXIT belongs to the process, not to a file descriptor, so a script the app started
/// cannot delay it by holding one open. Being the app's child rules out a reused PID: see `init`.
final class ParentWatch: Sendable {
    private let queue: Int32

    /// Returns nil when `parent` is no longer this process's parent, which means it has exited.
    /// - Parameter currentParent: Replaced in tests.
    init?(parent: pid_t, currentParent: () -> pid_t = getppid) throws {
        let queue = kqueue()
        guard queue >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var change = kevent(
            ident: UInt(parent), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: NOTE_EXIT, data: 0, udata: nil)
        if kevent(queue, &change, 1, nil, 0, nil) == -1 {
            let code = errno
            close(queue)
            // ESRCH: no such process, or one that is already exiting.
            if code == ESRCH { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        // Checked after registering, not before: an exiting process hands its children to launchd
        // before its PID can be reused. If the app is still our parent now, the registration above
        // was on the app and not on some later process that got its PID.
        guard currentParent() == parent else {
            close(queue)
            return nil
        }
        self.queue = queue
    }

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                self.blockUntilExit()
                continuation.resume()
            }
        }
    }

    private func blockUntilExit() {
        var event = kevent()
        while true {
            let count = kevent(queue, nil, 0, &event, 1, nil)
            if count == 1 { break }
            if count == -1 && errno != EINTR {
                // Not seen in practice. Without a way to watch, assume the worst and restore.
                Log.crashGuard.error("kevent failed (errno \(errno, privacy: .public)); restoring now")
                break
            }
        }
        close(queue)
    }
}

/// What the guard does once the app has gone.
struct CrashRestorer: Sendable {
    /// About seven seconds in all. Then the guard gives up, and the next launch of the app undoes it.
    static let retryDelays: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4)]

    enum Decision: Equatable {
        case nothingToDo
        case restore(ActionSnapshot?, game: GameIdentity?)
    }

    let store: any SessionStoring
    let action: any Action
    let clock: any Clock<Duration>

    /// Undo the action if the session lists it or cannot be read. After a clean quit there is no
    /// session, and nothing to do.
    func decision(for load: SessionLoadResult) -> Decision {
        switch load {
        case .none:
            return .nothingToDo
        case .record(let record):
            guard let entry = record.actions[action.descriptor.id] else { return .nothingToDo }
            return .restore(entry.snapshot, game: record.game)
        case .unreadable:
            return .restore(nil, game: nil)
        }
    }

    /// Returns false if the undo still failed after the last retry. Only reads the session file:
    /// what is left in it is for the next launch, which also runs the user's "off" scripts.
    func restoreAfterAppExit() async -> Bool {
        let load = store.load()
        if case .unreadable(let reason) = load {
            Log.crashGuard.error("The session file is unreadable (\(reason, privacy: .public)); restoring anyway")
        }
        guard case .restore(let snapshot, let game) = decision(for: load) else {
            Log.crashGuard.notice("Nothing to restore")
            return true
        }
        let context = ActionContext(game: game, trigger: .crashRecovery)
        for attempt in 0...Self.retryDelays.count {
            if attempt > 0 {
                try? await clock.sleep(for: Self.retryDelays[attempt - 1])
            }
            do {
                try await action.deactivate(context, restoring: snapshot)
                Log.crashGuard.notice("Restored \(action.descriptor.id, privacy: .public)")
                return true
            } catch {
                Log.crashGuard.error(
                    "Restoring \(action.descriptor.id, privacy: .public) failed (attempt \(attempt + 1, privacy: .public)): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        return false
    }
}

/// The guard only ever undoes, and nothing watches the guard itself.
private struct GuardOnlyUndoes: CrashGuarding {
    func ensureRunning() async throws {
        throw SpotlightShortcutError.crashGuardNotRunning(detail: "the guard never turns the shortcut off")
    }
}
