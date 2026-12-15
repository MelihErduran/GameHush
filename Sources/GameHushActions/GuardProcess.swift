import Darwin
import Foundation
import GameHushCore
import Synchronization

/// Launches and supervises the `gamehush-guard` helper.
///
/// The guard is a child of this process in a session of its own, so signals sent to the app's
/// process group, such as Ctrl-C under `swift run`, do not reach it. It writes `ready` to its
/// standard output once it is watching. It watches the app through kqueue rather than a shared file
/// descriptor, so a script the app started cannot hide the app's death by holding one open.
public actor GuardProcess: CrashGuarding {
    static let defaultReadyTimeout: Duration = .seconds(5)

    private let executableURL: URL
    private let sessionFile: URL
    private let readyTimeout: Duration
    private let clock: any Clock<Duration>
    /// A guard that reported ready. It is our child and is not collected until it has exited, so
    /// its PID cannot be reused while this is set.
    private var runningGuard: pid_t?
    /// Shared by concurrent callers, so that they never start two guards.
    private var pendingLaunch: Task<pid_t, any Error>?

    /// The helper next to the running executable, both in the .app and under `swift run`.
    public static var bundledExecutableURL: URL {
        (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0]))
            .deletingLastPathComponent()
            .appending(path: AppInfo.guardExecutableName, directoryHint: .notDirectory)
    }

    public init(executableURL: URL = GuardProcess.bundledExecutableURL, sessionFile: URL) {
        self.init(
            executableURL: executableURL,
            sessionFile: sessionFile,
            readyTimeout: Self.defaultReadyTimeout,
            clock: ContinuousClock()
        )
    }

    init(executableURL: URL, sessionFile: URL, readyTimeout: Duration, clock: any Clock<Duration>) {
        self.executableURL = executableURL
        self.sessionFile = sessionFile
        self.readyTimeout = readyTimeout
        self.clock = clock
    }

    public func ensureRunning() async throws {
        if let pendingLaunch {
            _ = try await pendingLaunch.value
            return
        }
        if let pid = runningGuard {
            if Self.isRunning(pid) { return }
            Log.crashGuard.error("gamehush-guard \(pid, privacy: .public) has exited; starting a new one")
            runningGuard = nil
        }
        let options = GuardOptions(parentPID: getpid(), sessionFile: sessionFile)
        let launch = Task { [executableURL, readyTimeout, clock] in
            try await Self.launch(executableURL, options: options, readyTimeout: readyTimeout, clock: clock)
        }
        pendingLaunch = launch
        defer { pendingLaunch = nil }
        runningGuard = try await launch.value
    }

    /// For tests: the guard that last reported ready.
    var runningGuardPID: pid_t? { runningGuard }

    static func isRunning(_ pid: pid_t) -> Bool {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, WNOHANG)
        } while result == -1 && errno == EINTR
        // 0: still running. The PID: it exited and has now been collected. -1: not our child.
        return result == 0
    }

    private static func launch(
        _ executable: URL,
        options: GuardOptions,
        readyTimeout: Duration,
        clock: any Clock<Duration>
    ) async throws -> pid_t {
        let (pid, output) = try spawn(executable, arguments: options.arguments)
        let reader = HandshakeReader(fileDescriptor: output)
        let timeout = Task {
            try await clock.sleep(for: readyTimeout)
            reader.stop()
        }
        let outcome = await reader.outcome()
        timeout.cancel()

        switch outcome {
        case .ready:
            Log.crashGuard.info("gamehush-guard \(pid, privacy: .public) is watching")
            return pid
        case .closed(let output):
            let status = stopAndCollect(pid)
            Log.crashGuard.error(
                "gamehush-guard \(status, privacy: .public) before it was ready; it wrote \(output, privacy: .public)")
            throw GuardLaunchError.quit(status: status)
        case .stopped:
            _ = stopAndCollect(pid)
            Log.crashGuard.error("gamehush-guard was not ready after \(String(describing: readyTimeout), privacy: .public)")
            throw GuardLaunchError.notReady(timeout: readyTimeout)
        }
    }

    /// Kills the child if it still runs and collects it, so that no stray guard or zombie is left.
    /// Returns how it ended.
    private static func stopAndCollect(_ pid: pid_t) -> String {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, 0)
        } while result == -1 && errno == EINTR
        guard result == pid else { return "exited" }
        let signal = status & 0x7f
        return signal == 0 ? "exited with status \((status >> 8) & 0xff)" : "was ended by signal \(signal)"
    }

    private static func spawn(_ executable: URL, arguments: [String]) throws -> (pid: pid_t, output: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw GuardLaunchError.couldNotStart(errno: errno) }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        // Straight away, so that scripts started on other threads never inherit either end.
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
        // The guard gets its own copy. Keeping ours would hide the guard's exit from the reader.
        defer { close(writeEnd) }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // SETSID: a session and process group of its own, out of reach of the app's group.
        // CLOEXEC_DEFAULT: only the three descriptors above are inherited. In particular not the
        // instance lock, which would otherwise stay held after the app died.
        // SETSIGDEF, SETSIGMASK: no ignored or blocked signals are carried over from the app.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var allSignals = ~sigset_t(0)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t(0)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &fileActions, &attributes, argv, envp)
        guard result == 0 else {
            close(readEnd)
            Log.crashGuard.error(
                "Could not start gamehush-guard: \(String(cString: strerror(result)), privacy: .public)")
            throw GuardLaunchError.couldNotStart(errno: result)
        }
        return (pid, readEnd)
    }
}

enum GuardLaunchError: LocalizedError, Equatable {
    case couldNotStart(errno: Int32)
    case quit(status: String)
    case notReady(timeout: Duration)

    var errorDescription: String? {
        switch self {
        case .couldNotStart(let code):
            "\(AppInfo.guardExecutableName) could not be started: \(String(cString: strerror(code)))."
        case .quit(let status):
            "\(AppInfo.guardExecutableName) \(status) before it was ready."
        case .notReady(let timeout):
            "\(AppInfo.guardExecutableName) was not ready after \(timeout)."
        }
    }
}

/// Waits for the guard's first line without tying up a thread, so that the timeout can always end
/// the wait. Owns the file descriptor and closes it when done.
private final class HandshakeReader: Sendable {
    enum Outcome: Sendable {
        case ready
        /// The guard closed its output, normally by exiting, without reporting ready.
        case closed(output: String)
        case stopped
    }

    private struct State {
        var output: [UInt8] = []
        var outcome: Outcome?
        var continuation: CheckedContinuation<Outcome, Never>?
    }

    private let fileDescriptor: Int32
    private let source: any DispatchSourceRead
    private let state = Mutex(State())

    init(fileDescriptor: Int32) {
        self.fileDescriptor = fileDescriptor
        source = DispatchSource.makeReadSource(
            fileDescriptor: fileDescriptor,
            queue: DispatchQueue(label: "io.github.meliherduran.GameHush.guard-handshake")
        )
        // The handlers keep `self` alive until `finish` cancels the source.
        source.setEventHandler { self.readAvailable() }
        source.setCancelHandler { close(fileDescriptor) }
        source.resume()
    }

    func outcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            let finished: Outcome? = state.withLock { state in
                if state.outcome == nil { state.continuation = continuation }
                return state.outcome
            }
            if let finished { continuation.resume(returning: finished) }
        }
    }

    func stop() {
        finish(.stopped)
    }

    /// Runs on the source's serial queue only.
    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 64)
        let count = read(fileDescriptor, &chunk, chunk.count)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
        let output = state.withLock { state in
            if count > 0 { state.output += chunk[..<count] }
            return state.output
        }
        if let newline = output.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: output[..<newline], as: UTF8.self)
            finish(line == CrashGuardCommand.readyLine ? .ready : .closed(output: line))
        } else if count <= 0 || output.count > 1024 {
            finish(.closed(output: String(decoding: output, as: UTF8.self)))
        }
    }

    private func finish(_ outcome: Outcome) {
        let (isFirst, continuation) = state.withLock { state in
            guard state.outcome == nil else { return (false, nil as CheckedContinuation<Outcome, Never>?) }
            state.outcome = outcome
            defer { state.continuation = nil }
            return (true, state.continuation)
        }
        guard isFirst else { return }
        source.cancel()
        continuation?.resume(returning: outcome)
    }
}
