import GameHushCore

/// Runs `on.d` when a game starts and `off.d` when it ends.
public struct HooksAction: Action {
    public static let id = ActionID(rawValue: "hooks")

    public let descriptor = ActionDescriptor(
        id: Self.id,
        title: "Run my scripts",
        pauseBehavior: .undoAfterGracePeriod
    )
    private let paths: AppPaths
    private let runner: HookRunner

    public init(paths: AppPaths, runner: HookRunner = HookRunner()) {
        self.paths = paths
        self.runner = runner
    }

    // STUB: owned by the engine branch.
    public func captureState() async throws -> ActionSnapshot? { nil }
    public func activate(_ context: ActionContext) async throws {}
    public func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {}
}
