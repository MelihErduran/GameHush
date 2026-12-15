import Foundation
import GameHushCore

public enum HookEvent: String, Hashable, Sendable {
    case on, off
}

public enum HookOutcome: Hashable, Sendable {
    case exited(status: Int32)
    case killedBySignal(Int32)
    /// Still running at the timeout, so it was stopped along with any children in its process group.
    case timedOut
    case failedToLaunch(reason: String)

    public var isSuccess: Bool { self == .exited(status: 0) }
}

public struct HookResult: Hashable, Sendable {
    /// File name inside the hook folder.
    public var script: String
    public var outcome: HookOutcome

    public init(script: String, outcome: HookOutcome) {
        self.script = script
        self.outcome = outcome
    }
}

/// Runs the user's scripts, one at a time.
///
/// Runs every visible, executable regular file in the folder (symlinks are followed), ordered by
/// the bytes of its name, so `10-a` runs before `9-b`. A failure or timeout never stops the rest.
///
/// Scripts inherit the app's environment plus:
/// - `GAMEHUSH_EVENT`: `on` or `off`
/// - `GAMEHUSH_GAME_NAME` and `GAMEHUSH_GAME_BUNDLE_ID`: always set, empty when unknown
public struct HookRunner: Sendable {
    public static let defaultTimeout: Duration = .seconds(10)
    private let timeout: Duration

    /// - Parameter timeout: Per script.
    public init(timeout: Duration = HookRunner.defaultTimeout) {
        self.timeout = timeout
    }

    /// Returns one result per script that was tried, in order. A missing folder gives no results.
    // STUB: owned by the engine branch.
    public func run(_ event: HookEvent, in directory: URL, game: GameIdentity?) async -> [HookResult] { [] }
}
