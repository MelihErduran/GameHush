import GameHushCore

/// What gamepolicyd's notification state says, before any checks of our own.
enum PolicyState: Hashable, Sendable {
    case off, on, paused

    /// 1 is on and 2 is paused. Anything else, including a failed read (nil), is off.
    init(notifyState: UInt64?) {
        switch notifyState {
        case 1: self = .on
        case 2: self = .paused
        default: self = .off
        }
    }
}

/// The decisions behind `NotifyGameModeDetector`, kept free of system calls so tests can drive them.
///
/// gamepolicyd says whether Game Mode is on but not for which process, and it has been seen to miss
/// an "off". So the game is identified here and its process is checked on every update:
///
/// - The game is the frontmost app at the moment gamepolicyd reports "on" afresh: in a notification,
///   or in a reading that was something else before. Game Mode turns on only for the app in front
///   and full screen. A pause never identifies anything: the app in front then is not the game.
/// - Once the identified game's process is gone, the state is `.inactive` whatever gamepolicyd says,
///   until gamepolicyd reports "off", or "on" afresh for the next game.
struct GameModeResolver {
    private let ownProcessIdentifier: Int32
    private let ownBundleIdentifier: String

    private var policy = PolicyState.off
    private var game: GameIdentity?
    /// The identified game has exited and gamepolicyd has not caught up yet.
    private var gameExited = false
    /// The last state returned, nil before the first update.
    private(set) var current: GameModeState?

    init(ownProcessIdentifier: Int32, ownBundleIdentifier: String) {
        self.ownProcessIdentifier = ownProcessIdentifier
        self.ownBundleIdentifier = ownBundleIdentifier
    }

    /// True while something can change without a notification, such as the game's process exiting.
    var needsPolling: Bool {
        current != nil && current != .inactive
    }

    /// Takes a new reading and returns the state if it differs from the last one returned.
    ///
    /// - Parameters:
    ///   - newPolicy: The state gamepolicyd reports now.
    ///   - posted: True when this reading follows a notification, so gamepolicyd has just
    ///     reported this state, possibly again.
    ///   - frontmost: The app in front now. Only asked when the game is being identified.
    ///   - isRunning: Whether a process still exists.
    mutating func update(
        _ newPolicy: PolicyState,
        posted: Bool,
        frontmost: () -> GameIdentity?,
        isRunning: (Int32) -> Bool
    ) -> GameModeState? {
        switch newPolicy {
        case .off:
            game = nil
            gameExited = false
        case .on where posted || policy != .on:
            identifyGame(frontmost: frontmost())
        case .on, .paused:
            break
        }
        policy = newPolicy

        if let game, !gameExited, !isRunning(game.processIdentifier) {
            gameExited = true
            Log.detector.notice(
                "\(game.name, privacy: .public) (pid \(game.processIdentifier, privacy: .public)) exited while gamepolicyd still reports \(String(describing: newPolicy), privacy: .public)"
            )
        }

        let state: GameModeState =
            switch policy {
            case .off: .inactive
            case _ where gameExited: .inactive
            case .on: .active(game)
            case .paused: .paused(game)
            }
        guard state != current else { return nil }
        current = state
        return state
    }

    /// Called when gamepolicyd reports "on" afresh, so the game is in front and full screen.
    private mutating func identifyGame(frontmost: GameIdentity?) {
        if let candidate = frontmost, couldBeTheGame(candidate) {
            game = candidate
            gameExited = false
        } else if gameExited {
            // gamepolicyd turned Game Mode on again after the old game exited, so a new game is
            // running, even though nothing in front can name it.
            game = nil
            gameExited = false
        }
        // Otherwise keep the game already known, or none: nothing in front can name it.
    }

    private func couldBeTheGame(_ app: GameIdentity) -> Bool {
        app.processIdentifier > 0
            && app.processIdentifier != ownProcessIdentifier
            && app.bundleIdentifier != ownBundleIdentifier
    }
}
