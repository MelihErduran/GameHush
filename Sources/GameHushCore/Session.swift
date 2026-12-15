import Foundation

public struct ActionRecord: Codable, Hashable, Sendable {
    public var snapshot: ActionSnapshot
    public var appliedAt: Date

    public init(snapshot: ActionSnapshot, appliedAt: Date) {
        self.snapshot = snapshot
        self.appliedAt = appliedAt
    }
}

/// Contents of session.json: the actions that still have to be undone.
///
/// The file exists only while at least one action is applied or about to be. Finding it at launch
/// means the previous run did not finish restoring. The format is described in docs/ARCHITECTURE.md.
public struct SessionRecord: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var game: GameIdentity?
    public var actions: [ActionID: ActionRecord]

    public init(game: GameIdentity?, actions: [ActionID: ActionRecord] = [:]) {
        self.schemaVersion = Self.currentSchemaVersion
        self.game = game
        self.actions = actions
    }
}

public enum SessionLoadResult: Hashable, Sendable {
    case none
    case record(SessionRecord)
    /// The file exists but is damaged or from a newer version. Something may need restoring.
    case unreadable(reason: String)
}

public protocol SessionStoring: Sendable {
    func load() -> SessionLoadResult
    /// Replaces the file atomically. The data has reached the disk when this returns.
    func save(_ record: SessionRecord) throws
    /// Removes the file. Succeeds if there is none.
    func clear() throws
}
