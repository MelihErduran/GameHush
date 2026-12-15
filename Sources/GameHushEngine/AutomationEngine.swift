import GameHushCore

/// Keeps every action in line with Game Mode, the user's settings and the saved session.
public actor AutomationEngine: AutomationControlling {
    public static let defaultGracePeriod: Duration = .seconds(15)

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
    ) {}

    // STUB: owned by the engine branch.
    public func start() async {}
    public func statusUpdates() async -> AsyncStream<EngineStatus> { AsyncStream { $0.yield(EngineStatus()) } }
    public func setAction(_ id: ActionID, enabled: Bool) async {}
    public func setAutomationPaused(_ paused: Bool) async {}
    public func restoreEverything() async {}
    public func shutdown() async {}
}
