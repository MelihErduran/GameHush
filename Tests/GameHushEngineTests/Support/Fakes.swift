import Foundation
import GameHushCore
import Synchronization
import Testing

/// Ordered log shared by several fakes, for assertions about what happened before what.
final class EventLog: Sendable {
    private let entries = Mutex<[String]>([])

    func append(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    var all: [String] { entries.withLock { $0 } }
}

final class Locked<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(_ value: Value) {
        storage = Mutex(value)
    }

    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

/// Blocks callers until opened.
final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [Int: CheckedContinuation<Void, any Error>] = [:]
        var nextKey = 0
    }

    private let state = Mutex(State())

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters = [:] }
            return state.waiters.values
        }
        for waiter in waiters { waiter.resume() }
    }

    /// - Parameter honoringCancellation: Throw `CancellationError` if the task is cancelled
    ///   while waiting, the way a well-behaved action stops early.
    func wait(honoringCancellation: Bool) async throws {
        let key = state.withLock { state in
            defer { state.nextKey += 1 }
            return state.nextKey
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { state in
                    if state.isOpen { return .success(()) }
                    if honoringCancellation, Task.isCancelled { return .failure(CancellationError()) }
                    state.waiters[key] = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            guard honoringCancellation else { return }
            state.withLock { $0.waiters.removeValue(forKey: key) }?.resume(throwing: CancellationError())
        }
    }
}

struct FakeError: Error, Equatable {
    var message = "fake failure"
}

/// An action that records its calls and can be told to block or fail.
final class FakeAction: Action, Sendable {
    enum Call: Hashable, Sendable {
        case capture
        case activate(ActionContext)
        case deactivate(ActionContext, ActionSnapshot?)

        var name: String {
            switch self {
            case .capture: "capture"
            case .activate: "activate"
            case .deactivate: "deactivate"
            }
        }
    }

    struct Behavior: Sendable {
        var snapshot: ActionSnapshot? = ActionSnapshot(values: ["state": "original"])
        var captureError: FakeError?
        var captureGate: Gate?
        /// Each `activate` takes the first element, if any, and throws it.
        var activateErrors: [FakeError] = []
        /// The number of upcoming `deactivate` calls that throw.
        var deactivateFailures = 0
        var activateGate: Gate?
        var activateHonorsCancellation = true
        var deactivateGate: Gate?
        /// Called at the start of `activate`, for checks such as "the record is on disk".
        var onActivate: (@Sendable () -> Void)?
    }

    private struct State {
        var behavior = Behavior()
        var calls: [Call] = []
        var finished: [Call] = []
        var inFlight = 0
        var maxInFlight = 0
    }

    let descriptor: ActionDescriptor
    private let state = Mutex(State())
    private let events: EventLog?
    private let messages = AsyncStream.makeStream(of: String.self)

    init(_ id: String, pauseBehavior: PauseBehavior = .undoImmediately, needsGame: Bool = false, events: EventLog? = nil) {
        self.descriptor = ActionDescriptor(id: ActionID(rawValue: id), title: id, pauseBehavior: pauseBehavior, needsGame: needsGame)
        self.events = events
    }

    var id: ActionID { descriptor.id }

    func configure(_ change: (inout Behavior) -> Void) {
        state.withLock { change(&$0.behavior) }
    }

    /// Calls that have started, in order.
    var calls: [Call] { state.withLock { $0.calls } }
    /// Calls that have returned or thrown, in order.
    var finished: [Call] { state.withLock { $0.finished } }
    var callNames: [String] { calls.map(\.name) }
    var maxInFlight: Int { state.withLock { $0.maxInFlight } }
    var isIdle: Bool { state.withLock { $0.inFlight == 0 } }

    func count(_ name: String) -> Int {
        calls.filter { $0.name == name }.count
    }

    func interruptions() -> AsyncStream<String> {
        events?.append("\(id) interruptions")
        return messages.stream
    }

    /// Reports that the action cannot stay applied.
    func interrupt(_ message: String) {
        messages.continuation.yield(message)
    }

    func captureState() async throws -> ActionSnapshot? {
        let behavior = begin(.capture)
        defer { end(.capture) }
        try await behavior.captureGate?.wait(honoringCancellation: false)
        if let error = behavior.captureError { throw error }
        return behavior.snapshot
    }

    func activate(_ context: ActionContext) async throws {
        let call = Call.activate(context)
        let behavior = begin(call)
        defer { end(call) }
        behavior.onActivate?()
        let error = state.withLock { $0.behavior.activateErrors.isEmpty ? nil : $0.behavior.activateErrors.removeFirst() }
        try await behavior.activateGate?.wait(honoringCancellation: behavior.activateHonorsCancellation)
        if let error { throw error }
    }

    func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
        let call = Call.deactivate(context, snapshot)
        let behavior = begin(call)
        defer { end(call) }
        try await behavior.deactivateGate?.wait(honoringCancellation: false)
        let fails = state.withLock { state in
            guard state.behavior.deactivateFailures > 0 else { return false }
            state.behavior.deactivateFailures -= 1
            return true
        }
        if fails { throw FakeError(message: "deactivate failed") }
    }

    private func begin(_ call: Call) -> Behavior {
        events?.append("\(id) \(call.name)")
        return state.withLock { state in
            state.calls.append(call)
            state.inFlight += 1
            state.maxInFlight = max(state.maxInFlight, state.inFlight)
            return state.behavior
        }
    }

    private func end(_ call: Call) {
        state.withLock { state in
            state.inFlight -= 1
            state.finished.append(call)
        }
    }
}

final class FakeDetector: GameModeDetector, Sendable {
    private let stream: AsyncStream<GameModeState>
    private let continuation: AsyncStream<GameModeState>.Continuation
    private let events: EventLog?

    init(initial: GameModeState? = .inactive, events: EventLog? = nil) {
        (stream, continuation) = AsyncStream.makeStream(of: GameModeState.self)
        self.events = events
        if let initial { continuation.yield(initial) }
    }

    func states() -> AsyncStream<GameModeState> {
        events?.append("detector states")
        return stream
    }

    func refresh() async {}

    func send(_ state: GameModeState) {
        continuation.yield(state)
    }

    func finish() {
        continuation.finish()
    }
}

/// Models the file: nothing, a record, or something unreadable.
final class MemoryStore: SessionStoring, Sendable {
    enum Contents: Hashable, Sendable {
        case none
        case record(SessionRecord)
        case unreadable
    }

    private struct State {
        var contents: Contents
        var failSaves = false
        var failClears = false
        var attemptCount = 0
    }

    private let state: Mutex<State>

    init(_ contents: Contents = .none) {
        state = Mutex(State(contents: contents))
    }

    var contents: Contents { state.withLock { $0.contents } }
    var record: SessionRecord? {
        if case .record(let record) = contents { record } else { nil }
    }
    /// Saves and clears, including the ones that failed.
    var attemptCount: Int { state.withLock { $0.attemptCount } }

    /// A full disk fails saves only: deleting a file still works.
    func setFailSaves(_ fail: Bool) {
        state.withLock { $0.failSaves = fail }
    }

    func setFailClears(_ fail: Bool) {
        state.withLock { $0.failClears = fail }
    }

    func load() -> SessionLoadResult {
        switch contents {
        case .none: .none
        case .record(let record): .record(record)
        case .unreadable: .unreadable(reason: "test")
        }
    }

    func save(_ record: SessionRecord) throws {
        try state.withLock { state in
            state.attemptCount += 1
            if state.failSaves { throw FakeError(message: "disk full") }
            state.contents = .record(record)
        }
    }

    func clear() throws {
        try state.withLock { state in
            state.attemptCount += 1
            if state.failClears { throw FakeError(message: "cannot delete") }
            state.contents = .none
        }
    }
}

final class MemorySettings: SettingsStoring, Sendable {
    private struct State {
        var enabled: [ActionID: Bool] = [:]
        var paused = false
    }

    private let state = Mutex(State())

    func isActionEnabled(_ id: ActionID) -> Bool { state.withLock { $0.enabled[id] ?? true } }
    func setAction(_ id: ActionID, enabled: Bool) { state.withLock { $0.enabled[id] = enabled } }
    func isAutomationPaused() -> Bool { state.withLock { $0.paused } }
    func setAutomationPaused(_ paused: Bool) { state.withLock { $0.paused = paused } }
}

/// A clock that moves only when told to.
final class ManualClock: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [Int: Sleeper] = [:]
        var nextKey = 0
    }

    private let state = Mutex(State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }
    /// Sleeps that have not ended yet.
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let key = state.withLock { state in
            defer { state.nextKey += 1 }
            return state.nextKey
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[key] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: key) }?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for key in due.keys { state.sleepers[key] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

struct TimedOut: Error {}

/// Polls until `condition` holds. The timeout only guards against a hang; no test relies on it.
func eventually(
    _ description: String,
    timeout: Duration = .seconds(10),
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting until \(description)", sourceLocation: sourceLocation)
            throw TimedOut()
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Gives other tasks a chance to run, for checks that something did not happen.
func letOtherTasksRun() async throws {
    for _ in 0..<20 { await Task.yield() }
    try await Task.sleep(for: .milliseconds(20))
}

/// A fresh folder for one test, removed by the caller.
func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "GameHushEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // Resolve /var -> /private/var so that paths compare equal to what processes report.
    return url.resolvingSymlinksInPath()
}
