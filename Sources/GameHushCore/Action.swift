/// Stable identifier, used in the session file and in settings. Never rename a shipped one.
public struct ActionID: RawRepresentable, Codable, CodingKeyRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// What happens to an applied action while the player is briefly away from the game.
public enum PauseBehavior: Hashable, Sendable {
    /// Undo at once and reapply on return. For anything the user would miss straight away.
    case undoImmediately
    /// Undo only if the pause outlasts the engine's grace period. For anything slow or noisy.
    case undoAfterGracePeriod
}

public struct ActionDescriptor: Identifiable, Hashable, Sendable {
    public let id: ActionID
    /// Menu label, for example "Disable Spotlight shortcut".
    public let title: String
    public let pauseBehavior: PauseBehavior
    /// Whether `activate` needs to know the game, as the scripts do. The engine then does not start
    /// applying the action until the detector has named the game, about a second after Game Mode
    /// turns on.
    public let needsGame: Bool

    public init(id: ActionID, title: String, pauseBehavior: PauseBehavior, needsGame: Bool = false) {
        self.id = id
        self.title = title
        self.pauseBehavior = pauseBehavior
        self.needsGame = needsGame
    }
}

/// Why the engine is calling an action.
public enum ActionTrigger: String, Hashable, Sendable {
    case gameStarted, gamePaused, gameEnded
    /// The user switched this action on or off in the menu.
    case actionToggled
    /// The user switched "Pause automation" on or off.
    case automationToggled
    /// The user chose "Restore everything now".
    case manualRestore
    case appTerminating
    /// An earlier run ended without restoring.
    case crashRecovery
    /// The action said through `interruptions()` that it cannot stay applied.
    case interrupted
}

public struct ActionContext: Hashable, Sendable {
    public var game: GameIdentity?
    public var trigger: ActionTrigger

    public init(game: GameIdentity?, trigger: ActionTrigger) {
        self.game = game
        self.trigger = trigger
    }
}

/// What an action needs to put things back. Written to disk before `activate` runs.
public struct ActionSnapshot: Codable, Hashable, Sendable {
    public var values: [String: String]

    public init(values: [String: String] = [:]) {
        self.values = values
    }
}

/// Something GameHush does when Game Mode turns on and undoes when it turns off.
///
/// The engine calls, in this order, and never overlaps calls to the same action:
/// 1. `captureState()`. A nil result means there is nothing to do, and the sequence ends here.
/// 2. The snapshot is saved to disk.
/// 3. `activate(_:)`. If it throws, the engine calls `deactivate` with the snapshot.
/// 4. `deactivate(_:restoring:)`, and the snapshot is removed from disk only if that succeeds.
public protocol Action: Sendable {
    var descriptor: ActionDescriptor { get }

    /// Reads the state `activate` is about to change. Must not change anything.
    /// Returns nil if the change is already in place because of someone else, so that
    /// GameHush does not later undo a choice it did not make.
    func captureState() async throws -> ActionSnapshot?

    func activate(_ context: ActionContext) async throws

    /// Undoes `activate`. Must be safe to call repeatedly, after a partial `activate`, and in a
    /// different process from the one that activated. A nil snapshot means the saved state was
    /// lost or never existed: go back to what the user has configured, or do nothing if unsure.
    func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws

    /// Short, user-readable messages, each saying that the applied change can no longer be kept
    /// safely. The engine then undoes the action, shows the message, and does not apply the action
    /// again until Game Mode next turns on, another game becomes active, or the user switches it on.
    /// A message that arrives while the action is neither applied nor being applied is ignored.
    /// The engine calls this once, before anything else.
    func interruptions() -> AsyncStream<String>
}

extension Action {
    /// For actions that can always stay applied.
    public func interruptions() -> AsyncStream<String> {
        AsyncStream { $0.finish() }
    }
}
