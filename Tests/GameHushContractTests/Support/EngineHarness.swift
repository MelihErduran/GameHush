import GameHushCore
import GameHushEngine
import Synchronization
import Testing

extension ActionID {
    /// Behaves like the Spotlight shortcut: undone at once on a pause.
    static let shortcut = ActionID(rawValue: "test-shortcut")
    /// Behaves like the scripts: kept through a short pause.
    static let scripts = ActionID(rawValue: "test-scripts")
    /// A second `.undoImmediately` action, used as a witness that the engine got a state change.
    static let witness = ActionID(rawValue: "test-witness")
    static let retired = ActionID(rawValue: "retired-action")
}

let gameOne = GameIdentity(bundleIdentifier: "com.example.one", name: "Game One", processIdentifier: 101)
let gameTwo = GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 202)

let gracePeriod = AutomationEngine.defaultGracePeriod

/// An engine wired to mocks, with helpers to drive it and to wait for what it does.
final class EngineHarness: Sendable {
    enum Leftover: Sendable {
        case none
        case record(SessionRecord)
        case unreadable
    }

    static let standardActions: [(ActionID, PauseBehavior)] = [
        (.shortcut, .undoImmediately),
        (.scripts, .undoAfterGracePeriod),
    ]

    let world: World
    let detector: MockDetector
    let settings: MockSettings
    let actions: [MockAction]
    let engine: AutomationEngine
    let statuses = Waitable<EngineStatus>()
    private let statusTasks = Mutex<[Task<Void, Never>]>([])

    init(
        actions specs: [(ActionID, PauseBehavior)] = EngineHarness.standardActions,
        disabled: Set<ActionID> = [],
        automationPaused: Bool = false,
        leftover: Leftover = .none,
        gameMode: GameModeState = .inactive
    ) {
        let world = World()
        self.world = world
        actions = specs.map { MockAction($0.0.rawValue, pauseBehavior: $0.1, world: world) }
        detector = MockDetector(initial: gameMode, world: world)
        settings = MockSettings(disabled: disabled, automationPaused: automationPaused)
        switch leftover {
        case .none:
            break
        case .record(let record):
            // The earlier run may have changed everything its record lists.
            world.setLeftover(record, possiblyChanged: Set(record.actions.keys).intersection(specs.map(\.0)))
        case .unreadable:
            world.setLeftover(nil, unreadableReason: "damaged by the test", possiblyChanged: Set(specs.map(\.0)))
        }
        engine = AutomationEngine(
            detector: detector,
            actions: actions,
            store: MockStore(world: world),
            settings: settings,
            clock: ManualClock(world: world)
        )
    }

    deinit {
        for task in statusTasks.withLock({ $0 }) { task.cancel() }
    }

    func action(_ id: ActionID) -> MockAction {
        guard let action = actions.first(where: { $0.id == id }) else { preconditionFailure("No mock action \(id)") }
        return action
    }

    var shortcut: MockAction { action(.shortcut) }
    var scripts: MockAction { action(.scripts) }
    var witness: MockAction { action(.witness) }
    var ids: [ActionID] { actions.map(\.id) }

    // MARK: Driving

    /// Subscribes to status updates, then starts the engine.
    func start(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        subscribe(statuses)
        let engine = engine
        try await within(failureLimit, "start() to return", sourceLocation: sourceLocation) { await engine.start() }
    }

    /// Collects status updates into `log` for as long as the harness lives.
    func subscribe(_ log: Waitable<EngineStatus>) {
        let engine = engine
        let task = Task {
            for await status in await engine.statusUpdates() {
                log.append(status)
            }
        }
        statusTasks.withLock { $0.append(task) }
    }

    func send(_ state: GameModeState, sourceLocation: SourceLocation = #_sourceLocation) {
        detector.send(state, sourceLocation: sourceLocation)
    }

    func note(_ text: String) {
        world.record(.note(text))
    }

    /// Lets every held call finish. Call at the end of a test that holds calls.
    func releaseAll() {
        for action in actions { action.releaseAll() }
    }

    // MARK: Waiting

    @discardableResult
    func waitFor(
        _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        until predicate: @escaping @Sendable ([Entry]) -> Bool
    ) async throws -> [Entry] {
        try await world.wait(for: what, sourceLocation: sourceLocation, until: predicate)
    }

    /// Waits until the last call made to each action is a successful `activate`.
    @discardableResult
    func waitUntilApplied(_ ids: ActionID..., sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Entry] {
        try await waitFor("\(ids) applied", sourceLocation: sourceLocation) { entries in
            ids.allSatisfy { entries.isApplied($0) }
        }
    }

    /// Waits until the last call made to each action is a successful `deactivate`.
    @discardableResult
    func waitUntilUndone(_ ids: ActionID..., sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Entry] {
        try await waitFor("\(ids) undone", sourceLocation: sourceLocation) { entries in
            ids.allSatisfy { entries.isUndone($0) }
        }
    }

    /// Waits until the most recent status satisfies `predicate`.
    @discardableResult
    func waitForStatus(
        _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        until predicate: @escaping @Sendable (EngineStatus) -> Bool
    ) async throws -> EngineStatus {
        let statuses = try await statuses.wait(for: "status: \(what)", sourceLocation: sourceLocation) { statuses in
            statuses.last.map(predicate) ?? false
        }
        return statuses[statuses.count - 1]
    }

    /// Waits until the engine has a timer on the manual clock.
    @discardableResult
    func waitForTimer(sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Entry] {
        try await waitFor("the engine to sleep on the clock", sourceLocation: sourceLocation) { !$0.pendingSleeps.isEmpty }
    }

    // MARK: Checking

    /// The safety rules the mocks check on every call: record before activate, no overlapping
    /// calls, no record removed before its undo succeeded.
    func expectSafetyRulesHeld(sourceLocation: SourceLocation = #_sourceLocation) {
        let violations = world.violations
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))", sourceLocation: sourceLocation)
    }
}

extension EngineStatus {
    func action(_ id: ActionID) -> ActionStatus? {
        actions.first { $0.id == id }
    }

    func isApplied(_ id: ActionID) -> Bool { action(id)?.isApplied ?? false }
}

extension Array where Element == Entry {
    var events: [Event] { map(\.event) }

    /// Everything the mocks saw of one action, in order.
    func calls(_ id: ActionID) -> [Event] {
        events.filter { $0.actionID == id }
    }

    /// The entries after the marker written by `note(_:)`, or none if it was never written.
    func after(_ note: String) -> [Entry] {
        guard let index = firstIndex(where: { $0.event == .note(note) }) else { return [] }
        return Array(self[(index + 1)...])
    }

    /// The entries before the marker, or all of them if it was never written.
    func before(_ note: String) -> [Entry] {
        guard let index = firstIndex(where: { $0.event == .note(note) }) else { return self }
        return Array(self[..<index])
    }

    func captures(_ id: ActionID) -> Int {
        events.count { $0 == .captureBegan(id) }
    }

    func activations(_ id: ActionID) -> [ActionContext] {
        events.compactMap {
            if case .activateBegan(id, let context) = $0 { context } else { nil }
        }
    }

    func deactivations(_ id: ActionID) -> [(context: ActionContext, snapshot: ActionSnapshot?)] {
        events.compactMap {
            if case .deactivateBegan(id, let context, let snapshot) = $0 { (context, snapshot) } else { nil }
        }
    }

    func inFlight(_ id: ActionID) -> Int {
        let calls = calls(id)
        return calls.count(where: \.isCallStart) - calls.count(where: \.isCallEnd)
    }

    /// The last `activate` or `deactivate` that has finished.
    func lastChange(_ id: ActionID) -> Event? {
        calls(id).last {
            switch $0 {
            case .activateEnded, .deactivateEnded: true
            default: false
            }
        }
    }

    func isApplied(_ id: ActionID) -> Bool {
        inFlight(id) == 0 && lastChange(id) == .activateEnded(id, .succeeded)
    }

    func isUndone(_ id: ActionID) -> Bool {
        inFlight(id) == 0 && lastChange(id) == .deactivateEnded(id, .succeeded)
    }

    var pendingSleeps: [Int: Duration] {
        var pending: [Int: Duration] = [:]
        for event in events {
            switch event {
            case .sleepStarted(let id, let deadline): pending[id] = deadline
            case .sleepEnded(let id): pending[id] = nil
            default: break
            }
        }
        return pending
    }

    /// What the writes so far left on the mock disk: the last saved record, or nil after a clear.
    /// Does not know about a leftover record from before the test.
    var recordOnDisk: SessionRecord? {
        for event in events.reversed() {
            switch event {
            case .saved(let record): return record
            case .cleared: return nil
            default: continue
            }
        }
        return nil
    }

    /// The last successful save or clear.
    var lastWrite: Event? {
        events.last {
            switch $0 {
            case .saved, .cleared: true
            default: false
            }
        }
    }

    /// Every record that reached the mock disk.
    var savedRecords: [SessionRecord] {
        events.compactMap {
            if case .saved(let record) = $0 { record } else { nil }
        }
    }
}
