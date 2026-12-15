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

/// What made the detector read the state.
enum ReadTrigger: Sendable {
    /// gamepolicyd has just posted a state, possibly the same one again.
    case posted
    /// Another app came to the front.
    case appSwitch
    /// Anything else, such as the start, a wake, an app quitting, the timer or `refresh()`.
    case other
}

/// The decisions behind `NotifyGameModeDetector`, kept free of system calls so tests can drive them.
///
/// gamepolicyd says whether Game Mode is on but not for which process, and it has been seen to miss
/// an "off", which leaves a stale state behind. So the game is identified here and its process is
/// checked on every update:
///
/// - When gamepolicyd posts "on", the frontmost app is the game: Game Mode turns on only for the
///   app in front.
/// - A reading of "on" that was not just posted (at start, on wake, after an app switch) may be
///   stale. It counts only once the frontmost app has a window covering a whole screen, and until
///   then the state is `.inactive`.
/// - A pause never identifies anything: the app in front then is not the game.
/// - Once the identified game's process is gone, the state is `.inactive` whatever gamepolicyd says,
///   until gamepolicyd reports "off" or posts "on" for the next game.
struct GameModeResolver {
    private enum Session: Equatable {
        /// No game is known to be running, so "on" is not trusted yet.
        case unconfirmed
        /// gamepolicyd posted "on", or an app covering a screen was in front. Nil if it had no usable name.
        case confirmed(GameIdentity?)
        /// The confirmed game exited. Whatever gamepolicyd still reports is stale.
        case ended
    }

    private let ownProcessIdentifier: Int32
    private let ownBundleIdentifier: String
    private var session = Session.unconfirmed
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
    ///   - policy: The state gamepolicyd reports now.
    ///   - trigger: What made the detector read it.
    ///   - frontmost: The app in front now. Only asked when the game is being identified.
    ///   - coversScreen: Whether a process has a window covering a whole screen. Only asked to
    ///     confirm an "on" that was not just posted.
    ///   - isRunning: Whether a process still exists.
    mutating func update(
        _ policy: PolicyState,
        trigger: ReadTrigger,
        frontmost: () -> GameIdentity?,
        coversScreen: (Int32) -> Bool,
        isRunning: (Int32) -> Bool
    ) -> GameModeState? {
        switch policy {
        case .off:
            session = .unconfirmed
        case .on where trigger == .posted:
            if let candidate = frontmost(), couldBeTheGame(candidate) {
                session = .confirmed(candidate)
            } else if case .confirmed = session {
                // Nothing in front can name it, so keep the game already known.
            } else {
                session = .confirmed(nil)
            }
        case .on:
            // A stale "on" after an exit the process check saw is never confirmed this way.
            if session == .unconfirmed, let candidate = frontmost(), couldBeTheGame(candidate),
                coversScreen(candidate.processIdentifier)
            {
                session = .confirmed(candidate)
            }
        case .paused:
            break
        }

        if case .confirmed(let game?) = session, !isRunning(game.processIdentifier) {
            session = .ended
            Log.detector.notice(
                "\(game.name, privacy: .public) (pid \(game.processIdentifier, privacy: .public)) exited while gamepolicyd still reports \(String(describing: policy), privacy: .public)"
            )
        }

        let state: GameModeState =
            switch (policy, session) {
            case (.off, _), (_, .ended), (.on, .unconfirmed): .inactive
            case (.paused, .unconfirmed): .paused(nil)
            case (.on, .confirmed(let game)): .active(game)
            case (.paused, .confirmed(let game)): .paused(game)
            }
        guard state != current else { return nil }
        current = state
        return state
    }

    private func couldBeTheGame(_ app: GameIdentity) -> Bool {
        app.processIdentifier > 0
            && app.processIdentifier != ownProcessIdentifier
            && app.bundleIdentifier != ownBundleIdentifier
    }
}
