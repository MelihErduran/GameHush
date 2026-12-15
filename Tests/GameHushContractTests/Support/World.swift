import GameHushCore
import Synchronization
import Testing

enum CallResult: Hashable, Sendable {
    case succeeded, failed, cancelled
}

/// Everything the mocks observed, in one order.
enum Event: Hashable, Sendable {
    /// A marker the test writes, so that it can ask what happened after it.
    case note(String)
    case detectorSent(GameModeState)

    case captureBegan(ActionID)
    case captureEnded(ActionID, ActionSnapshot?, CallResult)
    case activateBegan(ActionID, ActionContext)
    case activateEnded(ActionID, CallResult)
    case deactivateBegan(ActionID, ActionContext, ActionSnapshot?)
    case deactivateEnded(ActionID, CallResult)

    case loaded
    case saved(SessionRecord)
    case saveFailed(SessionRecord)
    case cleared

    case sleepStarted(id: Int, deadline: Duration)
    case sleepEnded(id: Int)

    var actionID: ActionID? {
        switch self {
        case .captureBegan(let id), .captureEnded(let id, _, _), .activateBegan(let id, _),
            .activateEnded(let id, _), .deactivateBegan(let id, _, _), .deactivateEnded(let id, _):
            id
        default:
            nil
        }
    }

    var isCallStart: Bool {
        switch self {
        case .captureBegan, .activateBegan, .deactivateBegan: true
        default: false
        }
    }

    var isCallEnd: Bool {
        switch self {
        case .captureEnded, .activateEnded, .deactivateEnded: true
        default: false
        }
    }
}

struct Entry: Hashable, Sendable {
    let event: Event
    /// Manual clock time when it was recorded.
    let time: Duration
}

/// Shared state behind the mocks: the event log, the manual clock, the in-memory session file and
/// the safety bookkeeping. One lock, so the log order is the order things really happened in.
final class World: Sendable {
    struct Sleeper {
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .zero
        var sleepers: [Int: Sleeper] = [:]
        var nextSleeperID = 0

        var persisted: SessionRecord?
        var unreadableReason: String?
        var failSaves = false

        var inFlight: [ActionID: Int] = [:]
        /// Actions that may have changed the Mac and have not been undone successfully since.
        var possiblyChanged: Set<ActionID> = []
        var lastCaptured: [ActionID: ActionSnapshot] = [:]
        var violations: [String] = []
    }

    /// Wait predicates run under the log's lock: they may only look at the entries passed in.
    let log = Waitable<Entry>()
    private let state = Mutex(State())

    // MARK: Log

    var entries: [Entry] { log.elements }

    func record(_ event: Event) {
        mutate { _ in [event] }
    }

    /// Runs `body` under the lock and appends the events it returns, stamped with the clock.
    @discardableResult
    private func mutate<R>(_ body: (inout State) -> (events: [Event], result: R)) -> R {
        // The log has its own lock. Appending inside ours keeps both orders identical; nothing
        // takes the two locks the other way round.
        state.withLock { state in
            let (events, result) = body(&state)
            let time = state.now
            if !events.isEmpty {
                log.update { entries in
                    entries.append(contentsOf: events.map { Entry(event: $0, time: time) })
                }
            }
            return result
        }
    }

    private func mutate(_ body: (inout State) -> [Event]) {
        mutate { state in (body(&state), ()) }
    }

    func wait(
        for what: String,
        limit: Duration = failureLimit,
        sourceLocation: SourceLocation = #_sourceLocation,
        until predicate: @escaping @Sendable ([Entry]) -> Bool
    ) async throws -> [Entry] {
        try await log.wait(for: what, limit: limit, sourceLocation: sourceLocation, until: predicate)
    }

    var violations: [String] { state.withLock { $0.violations } }

    // MARK: Clock

    var now: Duration { state.withLock { $0.now } }

    var pendingDeadlines: [Duration] {
        state.withLock { $0.sleepers.values.map(\.deadline).sorted() }
    }

    func sleep(until deadline: Duration) async throws {
        try Task.checkCancellation()
        let id = state.withLock { state in
            state.nextSleeperID += 1
            return state.nextSleeperID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Start { case due, cancelled, waiting }
                let start: Start = mutate { state in
                    if deadline <= state.now { return ([], .due) }
                    if Task.isCancelled { return ([], .cancelled) }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return ([.sleepStarted(id: id, deadline: deadline)], .waiting)
                }
                switch start {
                case .due: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .waiting: break
                }
            }
        } onCancel: {
            let sleeper: Sleeper? = mutate { state in
                guard let sleeper = state.sleepers.removeValue(forKey: id) else { return ([], nil) }
                return ([.sleepEnded(id: id)], sleeper)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves the clock forward and wakes every sleeper that is due, earliest first.
    func advance(by duration: Duration) {
        let due: [Sleeper] = mutate { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }.sorted { $0.value.deadline < $1.value.deadline }
            for (id, _) in due { state.sleepers[id] = nil }
            return (due.map { .sleepEnded(id: $0.key) }, due.map(\.value))
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    /// Advances exactly to the earliest pending deadline. Returns the new time.
    @discardableResult
    func advanceToNextDeadline() -> Duration? {
        guard let next = pendingDeadlines.first else { return nil }
        advance(by: next - now)
        return next
    }

    // MARK: Session store

    func setLeftover(_ record: SessionRecord?, unreadableReason: String? = nil, possiblyChanged: Set<ActionID>) {
        state.withLock { state in
            state.persisted = record
            state.unreadableReason = unreadableReason
            state.possiblyChanged = possiblyChanged
        }
    }

    func setSavesFail(_ fail: Bool) {
        state.withLock { $0.failSaves = fail }
    }

    /// What is on "disk" right now.
    var persisted: SessionRecord? { state.withLock { $0.persisted } }

    func load() -> SessionLoadResult {
        mutate { state in
            if let reason = state.unreadableReason { return ([.loaded], .unreadable(reason: reason)) }
            return ([.loaded], state.persisted.map(SessionLoadResult.record) ?? .none)
        }
    }

    func save(_ record: SessionRecord) throws {
        let saved: Bool = mutate { state in
            if state.failSaves { return ([.saveFailed(record)], false) }
            checkRemovals(from: state.persisted, to: record, in: &state)
            state.persisted = record
            state.unreadableReason = nil
            return ([.saved(record)], true)
        }
        if !saved { throw MockFailure.save }
    }

    func clear() throws {
        mutate { state in
            if state.unreadableReason != nil, !state.possiblyChanged.isEmpty {
                state.violations.append(
                    "The unreadable session file was deleted while \(state.possiblyChanged.map(\.rawValue).sorted()) had not been undone"
                )
            }
            checkRemovals(from: state.persisted, to: nil, in: &state)
            state.persisted = nil
            state.unreadableReason = nil
            return [.cleared]
        }
    }

    /// Safety rule 3: the record of an action leaves the disk only after it was undone.
    private func checkRemovals(from old: SessionRecord?, to new: SessionRecord?, in state: inout State) {
        let oldIDs = Set(old.map { Array($0.actions.keys) } ?? [])
        let newIDs = Set(new.map { Array($0.actions.keys) } ?? [])
        let removed = oldIDs.subtracting(newIDs)
        for id in removed.intersection(state.possiblyChanged) {
            state.violations.append("The record of \(id) was removed from disk before it was undone successfully")
        }
    }

    // MARK: Action bookkeeping

    func callBegan(_ id: ActionID, _ event: Event) {
        mutate { state in
            if state.inFlight[id, default: 0] > 0 {
                state.violations.append("Overlapping calls to \(id): \(event) began while another call was running")
            }
            state.inFlight[id, default: 0] += 1
            if case .activateBegan = event {
                // Safety rule 1: what is needed to undo the change is on disk first.
                if let saved = state.persisted?.actions[id]?.snapshot {
                    if saved != state.lastCaptured[id] {
                        state.violations.append("activate(\(id)) ran with a saved snapshot that differs from captureState()'s")
                    }
                } else {
                    state.violations.append("activate(\(id)) ran while the record on disk did not contain it")
                }
                state.possiblyChanged.insert(id)
            }
            return [event]
        }
    }

    func callEnded(_ id: ActionID, _ event: Event) {
        mutate { state in
            state.inFlight[id, default: 0] -= 1
            switch event {
            case .captureEnded(_, let snapshot?, .succeeded):
                state.lastCaptured[id] = snapshot
            case .deactivateEnded(_, .succeeded):
                state.possiblyChanged.remove(id)
            default:
                break
            }
            return [event]
        }
    }
}

enum MockFailure: Error, CustomStringConvertible {
    case capture(ActionID), activate(ActionID), deactivate(ActionID), save

    var description: String {
        switch self {
        case .capture(let id): "mock capture of \(id) failed"
        case .activate(let id): "mock activate of \(id) failed"
        case .deactivate(let id): "mock deactivate of \(id) failed"
        case .save: "mock save failed"
        }
    }
}
