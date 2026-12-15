import Foundation
import GameHushCore

/// Keeps every action in line with Game Mode, the user's settings and the saved session.
///
/// How the work is arranged:
/// - Each action has at most one worker task, which moves the action one step at a time (apply or
///   undo) towards what is wanted at that moment, and looks again after every step. That is what
///   keeps calls to one action from overlapping while letting the latest wanted state win.
///   Workers of different actions are independent, so a slow script never delays the shortcut.
/// - Every change to the session record is made and saved within one synchronous stretch of the
///   actor, without an `await` in between, so concurrent workers cannot lose each other's updates.
///   An entry is added only once it is on disk, but leaves the record as soon as it is undone, even
///   if the file cannot be written. So the file may list too much for a while, but never too little.
/// - Events (Game Mode, settings, interruptions, timers) only update the wanted state and wake the
///   workers. If an action stops being wanted while its `activate` runs, that call, which runs in a
///   task of its own, is cancelled, and the worker undoes it next.
public actor AutomationEngine: AutomationControlling {
    public static let defaultGracePeriod: Duration = .seconds(15)
    /// Waits before each new attempt to undo an action whose `deactivate` failed, or to write the
    /// session file. The last repeats.
    private static let retryDelays: [Duration] = [.seconds(1), .seconds(5), .seconds(30), .seconds(60)]

    private let detector: any GameModeDetector
    private let store: any SessionStoring
    private let settings: any SettingsStoring
    private let gracePeriod: Duration
    private let clock: any Clock<Duration>
    /// In menu order.
    private let slots: [Slot]

    private var gameMode: GameModeState = .inactive
    private var isAutomationPaused: Bool
    private var isHeld = false
    /// The game that was running when the hold began, or the first one named after it.
    private var heldGame: GameIdentity?
    /// The last game named since Game Mode last turned `.active`, to tell a change of game from
    /// the game being named.
    private var namedGame: GameIdentity?
    private var isGracePeriodOver = false
    private var graceTimer: Task<Void, Never>?
    private var isStarted = false
    private var isStopped = false
    private var listener: Task<Void, Never>?

    /// What still has to be undone. Nil when nothing does, and then there should be no file.
    private var record: SessionRecord?
    private var file = FileState.current
    /// Runs while the file has to be written or deleted and the last attempt failed.
    private var writeRetry: Task<Void, Never>?
    /// Actions still to be undone because the session file found at start was unreadable.
    /// Until they are, that file stays as it is, so that the guard and the next launch still see it.
    private var unreadableLeftover: Set<ActionID> = []

    private var statusContinuations: [Int: AsyncStream<EngineStatus>.Continuation] = [:]
    private var nextContinuationKey = 0
    private var publishedStatus: EngineStatus?
    /// Tells the current grace timer from one that was replaced after it fired.
    private var graceGeneration = 0

    /// - Parameters:
    ///   - actions: In menu order. Must have unique ids.
    ///   - gracePeriod: How long a pause lasts before `.undoAfterGracePeriod` actions are undone.
    ///   - clock: Replaced in tests so that nothing has to wait.
    public init(
        detector: any GameModeDetector,
        actions: [any Action],
        store: any SessionStoring,
        settings: any SettingsStoring,
        gracePeriod: Duration = AutomationEngine.defaultGracePeriod,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        precondition(Set(actions.map(\.descriptor.id)).count == actions.count, "Action ids must be unique")
        self.detector = detector
        self.store = store
        self.settings = settings
        self.gracePeriod = gracePeriod
        self.clock = clock
        self.slots = actions.map { Slot(action: $0, isEnabled: settings.isActionEnabled($0.descriptor.id)) }
        self.isAutomationPaused = settings.isAutomationPaused()
    }

    // MARK: - AutomationControlling

    public func start() async {
        guard !isStarted, !isStopped else { return }
        isStarted = true
        for slot in slots {
            let messages = slot.action.interruptions()
            slot.interruptionListener = Task {
                for await message in messages { self.interrupted(slot, message) }
            }
        }
        recoverLeftoverSession()
        publish()
        await settle(slots)
        guard !isStopped else { return }

        let states = detector.states()
        listener = Task {
            for await state in states {
                self.receive(state)
            }
            self.detectorFinished()
        }
    }

    public func statusUpdates() async -> AsyncStream<EngineStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: EngineStatus.self)
        let key = nextContinuationKey
        nextContinuationKey += 1
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStatusContinuation(key) }
        }
        // Brings `publishedStatus` up to date first, so the next change is the next thing sent.
        publish()
        continuation.yield(publishedStatus ?? currentStatus())
        statusContinuations[key] = continuation
        return stream
    }

    /// Returns once the action has reached the new wanted state or failed to.
    public func setAction(_ id: ActionID, enabled: Bool) async {
        guard let slot = lookUp(id) else {
            Log.engine.error("setAction: unknown action \(id, privacy: .public)")
            return
        }
        settings.setAction(id, enabled: enabled)
        slot.isEnabled = enabled
        // Either way the user has dealt with what went wrong, so switching it on tries again.
        slot.applyError = nil
        slot.isSkippedUntilNextActive = false
        update(slot, because: .actionToggled)
        publish()
        await settle([slot])
    }

    /// Returns once every action has reached the new wanted state or failed to.
    public func setAutomationPaused(_ paused: Bool) async {
        settings.setAutomationPaused(paused)
        isAutomationPaused = paused
        updateAll(because: .automationToggled)
        publish()
        await settle(slots)
    }

    public func restoreEverything() async {
        guard !isStopped else { return }
        if gameMode != .inactive {
            isHeld = true
            heldGame = gameMode.game
        }
        Log.engine.notice("Restoring everything (held until the next game: \(self.isHeld, privacy: .public))")
        for slot in slots {
            if undoNeeded(slot) == nil { slot.needsUndoWithoutSnapshot = true }
            update(slot, because: .manualRestore, urgent: true)
        }
        publish()
        await settle(slots)
    }

    public func shutdown() async {
        if !isStopped {
            isStopped = true
            Log.engine.notice("Shutting down")
            listener?.cancel()
            listener = nil
            stopGraceTimer()
            stopWriteRetry()
            for slot in slots {
                slot.interruptionListener?.cancel()
                cancelRetry(slot)
                update(slot, because: .appTerminating, urgent: true)
            }
            publish()
        }
        await settle(slots)
        if file != .current { writeFile() }
    }

    // MARK: - Events

    private func recoverLeftoverSession() {
        switch store.load() {
        case .none:
            return
        case .record(var leftover):
            Log.engine.notice("Found a session from an earlier run; restoring it")
            let unknown = leftover.actions.keys.filter { lookUp($0) == nil }
            for id in unknown {
                Log.engine.error("Dropping unknown action \(id, privacy: .public) from the leftover session")
                leftover.actions[id] = nil
            }
            record = leftover.actions.isEmpty ? nil : leftover
            if record == nil || !unknown.isEmpty { writeFile() }
            for slot in slots where leftover.actions[slot.id] != nil {
                slot.isApplied = true
                update(slot, because: .crashRecovery, urgent: true)
            }
        case .unreadable(let reason):
            Log.engine.error("The leftover session file is unreadable (\(reason, privacy: .public)); undoing every action without saved state")
            file = .unreadable
            unreadableLeftover = Set(slots.map(\.id))
            for slot in slots {
                slot.needsUndoWithoutSnapshot = true
                update(slot, because: .crashRecovery, urgent: true)
            }
        }
    }

    private func receive(_ state: GameModeState) {
        guard state != gameMode else { return }
        let previous = gameMode
        gameMode = state
        let trigger: ActionTrigger
        switch state {
        case .active(let game):
            stopGraceTimer()
            if let game, isHeld {
                // A hold that began before the game was named holds the first game named.
                if heldGame == nil { heldGame = game }
                // The held game may stay open behind this one, so there may be no `.inactive` between.
                if game.processIdentifier != heldGame?.processIdentifier { endHold() }
            }
            let isTurningOn = if case .active = previous { false } else { true }
            if isTurningOn { namedGame = nil }
            // Naming the game is not a new start, so that an action that failed is not tried twice.
            // Another game is one, also with an unknown game in between.
            let isOtherGame =
                if let game, let namedGame { game.processIdentifier != namedGame.processIdentifier } else { false }
            if isTurningOn || isOtherGame {
                for slot in slots { slot.isSkippedUntilNextActive = false }
            }
            if let game { namedGame = game }
            trigger = .gameStarted
        case .paused:
            if case .paused = previous {} else { startGraceTimer() }
            trigger = .gamePaused
        case .inactive:
            stopGraceTimer()
            endHold()
            trigger = .gameEnded
        }
        Log.engine.info("Game Mode is now \(state.logName, privacy: .public)")
        updateAll(because: trigger)
        publish()
    }

    private func endHold() {
        isHeld = false
        heldGame = nil
    }

    private func detectorFinished() {
        guard !isStopped else { return }
        Log.engine.error("The Game Mode detector stopped reporting; treating Game Mode as off")
        receive(.inactive)
    }

    private func interrupted(_ slot: Slot, _ message: String) {
        // Without a worker, "applied" means that an undo failed and waits for its retry.
        let concernsCurrentChange = slot.isActivated || slot.isApplying || (slot.isApplied && slot.worker == nil)
        guard !isStopped, concernsCurrentChange else {
            Log.engine.info("Ignoring an interruption of \(slot.id, privacy: .public): \(message, privacy: .public)")
            return
        }
        applyingFailed(slot, message)
        // Undo it even if an `.active` makes it wanted again before the worker gets to it.
        slot.isActivated = false
        slot.isInterrupted = true
        update(slot, because: .interrupted, urgent: true)
    }

    private func startGraceTimer() {
        stopGraceTimer()
        graceGeneration += 1
        let generation = graceGeneration
        let (clock, gracePeriod) = (clock, gracePeriod)
        graceTimer = Task {
            do { try await clock.sleep(for: gracePeriod) } catch { return }
            self.gracePeriodEnded(generation)
        }
    }

    private func stopGraceTimer() {
        graceTimer?.cancel()
        graceTimer = nil
        isGracePeriodOver = false
    }

    private func gracePeriodEnded(_ generation: Int) {
        guard generation == graceGeneration, graceTimer != nil, case .paused = gameMode else { return }
        graceTimer = nil
        isGracePeriodOver = true
        Log.engine.info("Pause outlasted the grace period")
        updateAll(because: .gamePaused)
        publish()
    }

    // MARK: - Wanted state

    private func isWanted(_ slot: Slot) -> Bool {
        guard !isStopped, !isAutomationPaused, !isHeld, slot.isEnabled, !slot.isSkippedUntilNextActive else {
            return false
        }
        switch gameMode {
        case .active:
            // An action that needs the game waits for its name, but keeps what is applied or being applied.
            return !waitsForGame(slot) || slot.isActivated || slot.isApplying
        case .paused:
            // A pause never applies anything new, but may keep what is applied or being applied.
            return slot.action.descriptor.pauseBehavior == .undoAfterGracePeriod
                && !isGracePeriodOver
                && (slot.isActivated || slot.isApplying)
        case .inactive:
            return false
        }
    }

    private func waitsForGame(_ slot: Slot) -> Bool {
        slot.action.descriptor.needsGame && gameMode.game == nil
    }

    private func undoNeeded(_ slot: Slot) -> Undo? {
        if let entry = record?.actions[slot.id] { return .snapshot(entry.snapshot) }
        return slot.needsUndoWithoutSnapshot ? .withoutSnapshot : nil
    }

    private func updateAll(because trigger: ActionTrigger) {
        for slot in slots { update(slot, because: trigger) }
    }

    /// Wakes the action's worker if its wanted state calls for work.
    /// - Parameter urgent: Undo now even if a retry is scheduled for later.
    private func update(_ slot: Slot, because trigger: ActionTrigger?, urgent: Bool = false) {
        let wanted = isWanted(slot)
        let becameWanted = wanted && !slot.target
        if let trigger, urgent || wanted != slot.target { slot.trigger = trigger }
        slot.target = wanted

        if slot.worker != nil {
            // The worker looks again after its current step. Only `activate` is worth interrupting.
            if !wanted, let activation = slot.activation, !slot.isActivationCancelled {
                slot.isActivationCancelled = true
                activation.cancel()
            }
            return
        }
        let hasWork = wanted ? !slot.isActivated : undoNeeded(slot) != nil
        guard hasWork else { return }
        if slot.retry != nil, !(urgent || becameWanted) { return }
        cancelRetry(slot)
        slot.worker = Task { await self.runWorker(slot) }
    }

    // MARK: - Worker

    private func runWorker(_ slot: Slot) async {
        while true {
            let wanted = isWanted(slot)
            if wanted, slot.isActivated { break }
            if wanted, undoNeeded(slot) == nil {
                await apply(slot)
            } else if undoNeeded(slot) != nil {
                // Also when wanted: after a cancelled `activate` or a failed undo, the protocol only
                // promises that `deactivate` is safe, so that comes before applying again.
                guard await undo(slot) else { break }
            } else {
                break
            }
        }
        slot.worker = nil
        let waiters = slot.waiters
        slot.waiters = []
        for waiter in waiters { waiter.resume() }
        publish()
    }

    private func apply(_ slot: Slot) async {
        slot.isApplying = true
        defer { slot.isApplying = false }

        let snapshot: ActionSnapshot?
        do {
            snapshot = try await slot.action.captureState()
        } catch {
            applyingFailed(slot, "Could not read the current state: \(describe(error))")
            return
        }
        guard let snapshot else {
            Log.engine.notice("\(slot.id, privacy: .public) is already in place; leaving it alone")
            skipUntilNextActive(slot)
            return
        }
        // Nothing has changed yet, so if it is no longer wanted, stopping here is enough. The same
        // goes for an action that needs the game if the game is no longer known.
        guard isWanted(slot), !waitsForGame(slot) else { return }
        do {
            try saveEntry(for: slot, snapshot: snapshot)
        } catch {
            applyingFailed(slot, "Could not save the session file: \(describe(error))")
            return
        }

        slot.isInterrupted = false
        let action = slot.action
        let context = ActionContext(game: gameMode.game, trigger: slot.trigger)
        Log.engine.info("Applying \(slot.id, privacy: .public) (\(context.trigger.rawValue, privacy: .public))")
        // A task of its own, so that cancelling it does not cancel the worker's undo that follows.
        let activation = Task { try await action.activate(context) }
        slot.activation = activation
        let result = await activation.result
        slot.activation = nil
        let wasCancelled = slot.isActivationCancelled
        slot.isActivationCancelled = false

        switch result {
        case .success:
            slot.isApplied = true
            // After an interruption it has to be undone, even if it is wanted again by now.
            if !slot.isInterrupted {
                slot.isActivated = true
                slot.applyError = nil
            }
            Log.engine.notice("Applied \(slot.id, privacy: .public)")
        case .failure where wasCancelled:
            Log.engine.info("Stopped applying \(slot.id, privacy: .public): no longer wanted")
        case .failure(let error):
            applyingFailed(slot, "Could not apply: \(describe(error))")
        }
        publish()
    }

    /// Returns false if the action still needs undoing; a retry is then scheduled.
    private func undo(_ slot: Slot) async -> Bool {
        guard let undo = undoNeeded(slot) else { return true }
        slot.isActivated = false
        let context = ActionContext(game: record?.game ?? gameMode.game, trigger: slot.trigger)
        Log.engine.info(
            "Undoing \(slot.id, privacy: .public) (\(context.trigger.rawValue, privacy: .public), saved state: \(undo.snapshot != nil, privacy: .public))"
        )
        do {
            try await slot.action.deactivate(context, restoring: undo.snapshot)
        } catch {
            let message = "Could not undo: \(describe(error))"
            Log.engine.error("\(slot.id, privacy: .public): \(message, privacy: .public)")
            slot.undoError = message
            publish()
            scheduleRetry(slot)
            return false
        }
        forgetUndo(of: slot, undo)
        slot.isApplied = false
        slot.failedUndoCount = 0
        slot.undoError = nil
        if slot.trigger == .manualRestore { slot.applyError = nil }
        Log.engine.notice("Undid \(slot.id, privacy: .public)")
        publish()
        return true
    }

    private func applyingFailed(_ slot: Slot, _ message: String) {
        Log.engine.error("\(slot.id, privacy: .public): \(message, privacy: .public)")
        slot.applyError = message
        // So that a broken action is not retried in a loop.
        skipUntilNextActive(slot)
        publish()
    }

    private func skipUntilNextActive(_ slot: Slot) {
        slot.isSkippedUntilNextActive = true
        // `update` has to see that it becomes wanted again when the skipping ends.
        slot.target = false
    }

    private func scheduleRetry(_ slot: Slot) {
        guard !isStopped else { return }
        let delay = Self.retryDelay(afterFailures: slot.failedUndoCount)
        slot.failedUndoCount += 1
        slot.retryGeneration += 1
        let generation = slot.retryGeneration
        let clock = clock
        slot.retry = Task {
            do { try await clock.sleep(for: delay) } catch { return }
            self.retryDue(slot, generation)
        }
    }

    private static func retryDelay(afterFailures count: Int) -> Duration {
        retryDelays[min(count, retryDelays.count - 1)]
    }

    private func retryDue(_ slot: Slot, _ generation: Int) {
        guard slot.retryGeneration == generation, slot.retry != nil, !isStopped else { return }
        slot.retry = nil
        update(slot, because: nil, urgent: true)
    }

    private func cancelRetry(_ slot: Slot) {
        slot.retry?.cancel()
        slot.retry = nil
    }

    /// Waits until none of these actions has a step in progress. A scheduled retry does not count.
    private func settle(_ slots: [Slot]) async {
        for slot in slots where slot.worker != nil {
            await withCheckedContinuation { slot.waiters.append($0) }
        }
    }

    // MARK: - Session record

    private func saveEntry(for slot: Slot, snapshot: ActionSnapshot) throws {
        // Everything it stands for may be undone by now, with only the file left to delete.
        if file == .unreadable { writeFile() }
        guard file != .unreadable else { throw EngineError.unreadableLeftoverNotRestored }
        var next = record ?? SessionRecord(game: gameMode.game)
        // A record begun before the game was named gets the name now, before the action that may
        // need it runs. A name already there stays: it is the game the session began with.
        if next.game == nil { next.game = gameMode.game }
        next.actions[slot.id] = ActionRecord(snapshot: snapshot, appliedAt: Date())
        try store.save(next)
        record = next
        fileWasWritten()
    }

    private func forgetUndo(of slot: Slot, _ undo: Undo) {
        switch undo {
        case .snapshot:
            record?.actions[slot.id] = nil
            if record?.actions.isEmpty == true { record = nil }
            writeFile()
        case .withoutSnapshot:
            slot.needsUndoWithoutSnapshot = false
            if unreadableLeftover.remove(slot.id) != nil { writeFile() }
        }
    }

    /// Brings the file in line with `record`, and keeps trying if that fails.
    private func writeFile() {
        guard unreadableLeftover.isEmpty else { return }
        do {
            if let record { try store.save(record) } else { try store.clear() }
            fileWasWritten()
        } catch {
            Log.engine.error("Could not update the session file: \(describe(error), privacy: .public)")
            if file == .current { file = .outdated }
            retryWritingLater()
        }
    }

    private func fileWasWritten() {
        file = .current
        stopWriteRetry()
    }

    private func retryWritingLater() {
        guard writeRetry == nil, !isStopped else { return }
        let clock = clock
        writeRetry = Task {
            for failures in 0... {
                do { try await clock.sleep(for: Self.retryDelay(afterFailures: failures)) } catch { return }
                // Cancelled by the first write that succeeds, maybe after this timer has fired.
                guard !Task.isCancelled else { return }
                self.writeFile()
            }
        }
    }

    private func stopWriteRetry() {
        writeRetry?.cancel()
        writeRetry = nil
    }

    // MARK: - Status

    private func currentStatus() -> EngineStatus {
        EngineStatus(
            gameMode: gameMode,
            isAutomationPaused: isAutomationPaused,
            isHeldUntilNextGame: isHeld,
            actions: slots.map {
                ActionStatus(descriptor: $0.action.descriptor, isEnabled: $0.isEnabled, isApplied: $0.isApplied, lastError: $0.undoError ?? $0.applyError)
            }
        )
    }

    private func publish() {
        let status = currentStatus()
        guard status != publishedStatus else { return }
        publishedStatus = status
        for continuation in statusContinuations.values { continuation.yield(status) }
    }

    private func removeStatusContinuation(_ key: Int) {
        statusContinuations[key] = nil
    }

    private func lookUp(_ id: ActionID) -> Slot? {
        slots.first { $0.id == id }
    }
}

// MARK: - Per-action state

private enum Undo {
    case snapshot(ActionSnapshot)
    /// The saved state was lost or never existed.
    case withoutSnapshot

    var snapshot: ActionSnapshot? {
        if case .snapshot(let snapshot) = self { snapshot } else { nil }
    }
}

/// How the session file compares to the engine's record.
private enum FileState {
    case current
    /// A write failed, so it still lists actions that are already undone.
    case outdated
    /// Left by an earlier run. It has to be deleted before anything new may be saved.
    case unreadable
}

private enum EngineError: LocalizedError {
    case unreadableLeftoverNotRestored

    var errorDescription: String? {
        "an unreadable session file from an earlier run is still being restored"
    }
}

/// Only touched by the engine actor.
private final class Slot {
    let action: any Action
    var id: ActionID { action.descriptor.id }

    var isEnabled: Bool
    /// What the menu shows: our change may be in place. Set by a successful `activate` or a
    /// leftover record, cleared by a successful undo.
    var isApplied = false
    /// Why it is not applied: applying failed or was interrupted. Outlives the undo that follows and
    /// the game, until the next successful `activate` or until the user acts on it.
    var applyError: String?
    /// Why it is still applied. Shown first, and cleared only by a successful undo.
    var undoError: String?

    /// The last call that changed anything was a successful `activate`, and nothing has happened
    /// since that calls for an undo first.
    var isActivated = false
    /// Between the start of `captureState` and the end of `activate`.
    var isApplying = false
    /// For undo requests that have no record: "Restore everything" and an unreadable leftover.
    var needsUndoWithoutSnapshot = false
    /// Set after applying failed, was interrupted or found the change already in place. Ends when
    /// Game Mode turns on again or another game becomes active, but not when the game is named.
    /// Also ends when the user switches the action on.
    var isSkippedUntilNextActive = false

    /// The wanted state at the last update, and why it changed. Passed to the action.
    var target = false
    var trigger: ActionTrigger = .gameStarted

    var interruptionListener: Task<Void, Never>?
    var worker: Task<Void, Never>?
    var waiters: [CheckedContinuation<Void, Never>] = []
    var activation: Task<Void, any Error>?
    var isActivationCancelled = false
    /// The action reported since `activate` was last called that it cannot stay applied.
    var isInterrupted = false
    var retry: Task<Void, Never>?
    var retryGeneration = 0
    var failedUndoCount = 0

    init(action: any Action, isEnabled: Bool) {
        self.action = action
        self.isEnabled = isEnabled
    }
}

private func describe(_ error: any Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}

private extension GameModeState {
    var logName: String {
        switch self {
        case .inactive: "inactive"
        case .active: "active"
        case .paused: "paused"
        }
    }
}
