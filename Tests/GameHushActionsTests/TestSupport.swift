import Foundation
import GameHushCore
import Synchronization

@testable import GameHushActions

/// Records the order of calls across fakes.
final class EventLog: Sendable {
    private let entries = Mutex<[String]>([])

    func append(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    var events: [String] { entries.withLock { $0 } }
}

/// Stands in for SkyLight and the preferences, so no test can change the real shortcut.
final class FakeHotKeys: SymbolicHotKeySystem {
    struct State {
        /// Live state by raw hot key number.
        var live: [Int32: Bool] = [64: true, 65: true]
        /// The user's saved `enabled` flag; a missing key means no saved entry.
        var saved: [Int32: Bool] = [:]
        var isAvailable = true
        /// Simulates a call that reports success but does not take effect.
        var ignoresChanges = false
        var setCalls: [Int32] = []
    }

    let state: Mutex<State>
    private let log: EventLog

    init(log: EventLog = EventLog(), _ configure: (inout State) -> Void = { _ in }) {
        var state = State()
        configure(&state)
        self.state = Mutex(state)
        self.log = log
    }

    var live64: Bool { state.withLock { $0.live[64]! } }

    func isEnabled(_ hotKey: SymbolicHotKey) throws -> Bool {
        try state.withLock { state in
            guard state.isAvailable else { throw SpotlightShortcutError.unavailable(detail: "fake") }
            return state.live[hotKey.rawValue]!
        }
    }

    func setEnabled(_ hotKey: SymbolicHotKey, _ enabled: Bool) throws -> Int32 {
        try state.withLock { state in
            guard state.isAvailable else { throw SpotlightShortcutError.unavailable(detail: "fake") }
            state.setCalls.append(hotKey.rawValue)
            if !state.ignoresChanges { state.live[hotKey.rawValue] = enabled }
        }
        log.append("set \(hotKey.rawValue) \(enabled)")
        return 0
    }

    func savedEnabledSetting(for hotKey: SymbolicHotKey) -> Bool? {
        log.append("read saved \(hotKey.rawValue)")
        return state.withLock { $0.saved[hotKey.rawValue] }
    }
}

final class FakeCrashGuard: CrashGuarding {
    struct State {
        var error: GuardLaunchError?
        /// Cancels the calling task, as the engine does when an activation is no longer wanted.
        var cancelsCaller = false
        var calls = 0
    }

    let state: Mutex<State>
    /// Yield to it to report a loss.
    let lossReports: AsyncStream<Void>.Continuation
    private let lossStream: AsyncStream<Void>
    private let log: EventLog

    init(log: EventLog = EventLog(), _ configure: (inout State) -> Void = { _ in }) {
        var state = State()
        configure(&state)
        self.state = Mutex(state)
        self.log = log
        (lossStream, lossReports) = AsyncStream.makeStream()
    }

    var calls: Int { state.withLock { $0.calls } }

    func losses() -> AsyncStream<Void> { lossStream }

    func ensureRunning() async throws {
        log.append("ensureRunning")
        let (error, cancels) = state.withLock { state in
            state.calls += 1
            return (state.error, state.cancelsCaller)
        }
        if cancels { withUnsafeCurrentTask { $0?.cancel() } }
        if let error { throw error }
    }
}

final class FakeSessionStore: SessionStoring {
    private let result: SessionLoadResult
    private let writes = Mutex(0)

    init(_ result: SessionLoadResult) {
        self.result = result
    }

    var writeCount: Int { writes.withLock { $0 } }

    func load() -> SessionLoadResult { result }

    func save(_ record: SessionRecord) throws {
        writes.withLock { $0 += 1 }
    }

    func clear() throws {
        writes.withLock { $0 += 1 }
    }
}

/// An action whose undo fails a set number of times.
final class RecordingAction: Action {
    struct Call: Equatable {
        var context: ActionContext
        var snapshot: ActionSnapshot?
    }

    let descriptor = ActionDescriptor(id: SpotlightShortcutAction.id, title: "Test", pauseBehavior: .undoImmediately)
    private let state: Mutex<(failuresLeft: Int, calls: [Call])>

    init(failures: Int = 0) {
        state = Mutex((failures, []))
    }

    var calls: [Call] { state.withLock { $0.calls } }

    func captureState() async throws -> ActionSnapshot? { ActionSnapshot() }
    func activate(_ context: ActionContext) async throws {}

    func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
        let fails = state.withLock { state in
            state.calls.append(Call(context: context, snapshot: snapshot))
            state.failuresLeft -= 1
            return state.failuresLeft >= 0
        }
        if fails { throw SpotlightShortcutError.didNotTurnOn(code: 1000) }
    }
}

/// Never really waits: a sleep records its length and moves the clock's time to its end. Time
/// otherwise stands still unless a test advances it.
final class RecordingClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let state = Mutex<(now: Duration, sleeps: [Duration])>((.zero, []))
    private let neverEndingFrom: Duration?

    /// - Parameter neverEndingFrom: Sleeps at least this long only end by cancellation, like a
    ///   timeout that is never reached. They are not recorded.
    init(neverEndingFrom: Duration? = nil) {
        self.neverEndingFrom = neverEndingFrom
    }

    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    var minimumResolution: Duration { .zero }
    var recordedSleeps: [Duration] { state.withLock { $0.sleeps } }

    func advance(by duration: Duration) {
        state.withLock { $0.now += duration }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let duration = deadline.offset - now.offset
        if let neverEndingFrom, duration >= neverEndingFrom {
            try await Task.sleep(for: .seconds(86_400))
        }
        try Task.checkCancellation()
        state.withLock { state in
            state.sleeps.append(duration)
            state.now = max(state.now, deadline.offset)
        }
    }
}

/// Polls until `condition` holds, for things that happen in real time such as a process starting.
func eventually(within timeout: Duration = .seconds(10), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "GameHushActionsTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Starts a shell script as a child of this process, with nothing inherited. The test collects it.
///
/// Not Foundation's `Process`: its `waitUntilExit` now and then never returns when it is called on
/// another thread than `run`, which happens after an `await`.
func spawnShell(_ script: String) throws -> pid_t {
    var fileActions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fileActions)
    defer { posix_spawn_file_actions_destroy(&fileActions) }
    for descriptor in STDIN_FILENO...STDERR_FILENO {
        posix_spawn_file_actions_addopen(&fileActions, descriptor, "/dev/null", O_RDWR, 0)
    }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

    // On its own line: Swift 6.3 otherwise takes the literal for an array of C strings.
    let arguments = ["/bin/sh", "-c", script]
    let argv = arguments.map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    let result = posix_spawn(&pid, "/bin/sh", &fileActions, &attributes, argv, envp)
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    return pid
}

/// Waits for a child of this process to exit without collecting it, so code under test can.
func waitForExitWithoutCollecting(_ pid: pid_t) {
    var info = siginfo_t()
    while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
}

/// Kills a child of this process, unless it has already exited, and collects it. Returns its status
/// as `waitpid` gives it.
@discardableResult
func killAndCollect(_ pid: pid_t) -> Int32 {
    kill(pid, SIGKILL)
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    return status
}
