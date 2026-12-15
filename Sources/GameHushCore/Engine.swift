/// User choices that outlive a session.
public protocol SettingsStoring: Sendable {
    /// True for an action the user has never touched.
    func isActionEnabled(_ id: ActionID) -> Bool
    func setAction(_ id: ActionID, enabled: Bool)
    func isAutomationPaused() -> Bool
    func setAutomationPaused(_ paused: Bool)
}

public struct ActionStatus: Identifiable, Hashable, Sendable {
    public var descriptor: ActionDescriptor
    public var isEnabled: Bool
    public var isApplied: Bool
    /// Short, user-readable. An error from applying is cleared by the next success, when the user
    /// switches the action on or off, and by "Restore everything now" once the action is undone.
    /// An error from undoing stays until the undo succeeds.
    public var lastError: String?

    public var id: ActionID { descriptor.id }

    public init(descriptor: ActionDescriptor, isEnabled: Bool, isApplied: Bool = false, lastError: String? = nil) {
        self.descriptor = descriptor
        self.isEnabled = isEnabled
        self.isApplied = isApplied
        self.lastError = lastError
    }
}

public struct EngineStatus: Hashable, Sendable {
    public var gameMode: GameModeState
    public var isAutomationPaused: Bool
    /// True after "Restore everything now" during a game: nothing is reapplied until that game ends
    /// or a different one becomes active.
    public var isHeldUntilNextGame: Bool
    public var actions: [ActionStatus]

    public init(
        gameMode: GameModeState = .inactive,
        isAutomationPaused: Bool = false,
        isHeldUntilNextGame: Bool = false,
        actions: [ActionStatus] = []
    ) {
        self.gameMode = gameMode
        self.isAutomationPaused = isAutomationPaused
        self.isHeldUntilNextGame = isHeldUntilNextGame
        self.actions = actions
    }
}

/// Everything the menu bar needs from the engine.
public protocol AutomationControlling: Sendable {
    /// Undoes anything left over from an earlier run, then starts reacting to Game Mode.
    /// Returns once the engine is listening. A leftover that could not be undone does not hold it
    /// up: that is retried in the background. Call once.
    func start() async
    /// Yields the current status right away, then every change. Supports several consumers.
    func statusUpdates() async -> AsyncStream<EngineStatus>
    /// Takes effect immediately, also in the middle of a game.
    func setAction(_ id: ActionID, enabled: Bool) async
    func setAutomationPaused(_ paused: Bool) async
    /// Undoes every action, including ones with no saved state, and holds until the next game.
    func restoreEverything() async
    /// Stops reacting and undoes everything. Returns once restoring has finished or failed.
    /// Call it after `start()` has returned.
    func shutdown() async
}

/// Makes sure something outside this process will restore the Mac if the process dies.
public protocol CrashGuarding: Sendable {
    /// Returns once the guard is confirmed to be watching. Cheap when it already is.
    func ensureRunning() async throws

    /// Yields each time a guard that was confirmed to be watching is lost: it has stopped and could
    /// not be replaced at once. Whatever relies on it must then be undone, because nothing would
    /// restore the Mac any more. No new guard is started until `ensureRunning()` is called again.
    /// A loss is kept until it is read, also when nobody is listening yet. For a single listener.
    func losses() -> AsyncStream<Void>
}
