import GameHushCore

/// Turns the Spotlight keyboard shortcut off during a game.
public struct SpotlightShortcutAction: Action {
    public static let id = ActionID(rawValue: "spotlight-shortcut")

    public let descriptor = ActionDescriptor(
        id: Self.id,
        title: "Disable Spotlight shortcut",
        pauseBehavior: .undoImmediately
    )
    private let crashGuard: any CrashGuarding

    public init(crashGuard: any CrashGuarding) {
        self.crashGuard = crashGuard
    }

    // STUB: owned by the actions branch.
    public func captureState() async throws -> ActionSnapshot? { nil }
    public func activate(_ context: ActionContext) async throws {}
    public func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {}
}
