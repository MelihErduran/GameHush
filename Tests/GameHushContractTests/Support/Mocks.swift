import GameHushCore
import Synchronization
import Testing

/// A clock that moves only when the test says so. Its state lives in the `World`, so every
/// logged event carries the time it happened at.
struct ManualClock: Clock {
    struct Instant: InstantProtocol {
        let offset: Swift.Duration

        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    let world: World

    var now: Instant { Instant(offset: world.now) }
    var minimumResolution: Swift.Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        try await world.sleep(until: deadline.offset)
    }
}

/// Holds calls until the test opens it. Stays open once opened.
final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var waiters: [Int: CheckedContinuation<Bool, Never>] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters = [:] }
            return state.waiters
        }
        for continuation in waiters.values { continuation.resume(returning: true) }
    }

    /// Returns false if the calling task was cancelled while waiting and `respondToCancellation`
    /// is set. Otherwise returns true once the gate is open, cancelled or not.
    func pass(respondToCancellation: Bool) async -> Bool {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let body: (CheckedContinuation<Bool, Never>) -> Void = { continuation in
            let immediate = self.state.withLock { state -> Bool? in
                if state.isOpen { return true }
                if respondToCancellation, Task.isCancelled { return false }
                state.waiters[id] = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
        }
        guard respondToCancellation else {
            return await withCheckedContinuation(body)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation(body)
        } onCancel: {
            let continuation = state.withLock { $0.waiters.removeValue(forKey: id) }
            continuation?.resume(returning: false)
        }
    }
}

/// An action that records every call in the `World` and can fail or be held mid-call.
final class MockAction: Action {
    enum Hold: Sendable {
        case never
        /// Stays in the call until the gate opens, whatever happens to the task.
        case ignoringCancellation
        /// Stays in the call until the gate opens or the task is cancelled; then throws
        /// `CancellationError`.
        case respondingToCancellation
    }

    struct Behavior: Sendable {
        var snapshot: ActionSnapshot?
        var captureFails = false
        /// The next this many calls throw.
        var activateFailures = 0
        var deactivateFailures = 0
        var holdActivate = Hold.never
        var holdDeactivate = Hold.never
        /// `Task.yield()`s inside every call, so that calls stay in flight for a while
        /// without any real waiting.
        var yields = 0
    }

    let descriptor: ActionDescriptor
    let activateGate = Gate()
    let deactivateGate = Gate()
    private let world: World
    private let behavior: Mutex<Behavior>

    var id: ActionID { descriptor.id }

    init(_ rawID: String, pauseBehavior: PauseBehavior, world: World) {
        descriptor = ActionDescriptor(id: ActionID(rawValue: rawID), title: "Mock \(rawID)", pauseBehavior: pauseBehavior)
        self.world = world
        behavior = Mutex(Behavior(snapshot: Self.defaultSnapshot(for: ActionID(rawValue: rawID))))
    }

    static func defaultSnapshot(for id: ActionID) -> ActionSnapshot {
        ActionSnapshot(values: ["mock": id.rawValue])
    }

    var snapshot: ActionSnapshot? { behavior.withLock { $0.snapshot } }

    func configure(_ change: (inout Behavior) -> Void) {
        behavior.withLock { change(&$0) }
    }

    /// Opens both gates, so that nothing stays suspended after a test.
    func releaseAll() {
        activateGate.open()
        deactivateGate.open()
    }

    func captureState() async throws -> ActionSnapshot? {
        world.callBegan(id, .captureBegan(id))
        let current = behavior.withLock { $0 }
        await spin(current.yields)
        if current.captureFails {
            world.callEnded(id, .captureEnded(id, nil, .failed))
            throw MockFailure.capture(id)
        }
        world.callEnded(id, .captureEnded(id, current.snapshot, .succeeded))
        return current.snapshot
    }

    func activate(_ context: ActionContext) async throws {
        world.callBegan(id, .activateBegan(id, context))
        let (hold, fails, yields) = behavior.withLock { behavior in
            let fails = behavior.activateFailures > 0
            if fails { behavior.activateFailures -= 1 }
            return (behavior.holdActivate, fails, behavior.yields)
        }
        await spin(yields)
        if hold != .never, !(await activateGate.pass(respondToCancellation: hold == .respondingToCancellation)) {
            world.callEnded(id, .activateEnded(id, .cancelled))
            throw CancellationError()
        }
        if fails {
            world.callEnded(id, .activateEnded(id, .failed))
            throw MockFailure.activate(id)
        }
        world.callEnded(id, .activateEnded(id, .succeeded))
    }

    func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
        world.callBegan(id, .deactivateBegan(id, context, snapshot))
        let (hold, fails, yields) = behavior.withLock { behavior in
            let fails = behavior.deactivateFailures > 0
            if fails { behavior.deactivateFailures -= 1 }
            return (behavior.holdDeactivate, fails, behavior.yields)
        }
        await spin(yields)
        if hold != .never, !(await deactivateGate.pass(respondToCancellation: hold == .respondingToCancellation)) {
            world.callEnded(id, .deactivateEnded(id, .cancelled))
            throw CancellationError()
        }
        if fails {
            world.callEnded(id, .deactivateEnded(id, .failed))
            throw MockFailure.deactivate(id)
        }
        world.callEnded(id, .deactivateEnded(id, .succeeded))
    }

    private func spin(_ yields: Int) async {
        for _ in 0..<yields { await Task.yield() }
    }
}

/// An in-memory session.json backed by the `World`, which checks the safety rules on every write.
struct MockStore: SessionStoring {
    let world: World

    func load() -> SessionLoadResult { world.load() }
    func save(_ record: SessionRecord) throws { try world.save(record) }
    func clear() throws { try world.clear() }
}

final class MockSettings: SettingsStoring {
    private struct State {
        var enabled: [ActionID: Bool] = [:]
        var automationPaused = false
    }

    private let state: Mutex<State>

    init(disabled: Set<ActionID> = [], automationPaused: Bool = false) {
        state = Mutex(State(enabled: Dictionary(uniqueKeysWithValues: disabled.map { ($0, false) }), automationPaused: automationPaused))
    }

    func isActionEnabled(_ id: ActionID) -> Bool { state.withLock { $0.enabled[id] ?? true } }
    func setAction(_ id: ActionID, enabled: Bool) { state.withLock { $0.enabled[id] = enabled } }
    func isAutomationPaused() -> Bool { state.withLock { $0.automationPaused } }
    func setAutomationPaused(_ paused: Bool) { state.withLock { $0.automationPaused = paused } }
}

/// A detector the test drives by hand.
final class MockDetector: GameModeDetector {
    private struct State {
        var current: GameModeState
        var continuations: [Int: AsyncStream<GameModeState>.Continuation] = [:]
        var nextID = 0
    }

    private let world: World
    private let state: Mutex<State>

    init(initial: GameModeState, world: World) {
        self.world = world
        state = Mutex(State(current: initial))
    }

    func states() -> AsyncStream<GameModeState> {
        let (stream, continuation) = AsyncStream.makeStream(of: GameModeState.self)
        let id = state.withLock { state in
            state.nextID += 1
            state.continuations[state.nextID] = continuation
            continuation.yield(state.current)
            return state.nextID
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.continuations.removeValue(forKey: id) }
        }
        return stream
    }

    func refresh() async {}

    /// Logs the change first, so that anything the engine does about it comes after it in the log.
    func send(_ newState: GameModeState, sourceLocation: SourceLocation = #_sourceLocation) {
        world.record(.detectorSent(newState))
        let continuations = state.withLock { state -> [AsyncStream<GameModeState>.Continuation]? in
            // The contract promises no consecutive duplicates.
            guard state.current != newState else { return nil }
            state.current = newState
            return Array(state.continuations.values)
        }
        guard let continuations else {
            Issue.record("Test bug: \(newState) sent twice in a row", sourceLocation: sourceLocation)
            return
        }
        for continuation in continuations { continuation.yield(newState) }
    }
}
