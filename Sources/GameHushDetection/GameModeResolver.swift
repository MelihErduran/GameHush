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
    /// The second look at a posted "on" came due.
    case secondLook
    /// Anything else, such as the start, a wake, an app quitting, the timer or `refresh()`.
    case other

    /// Whether the second look is due a full second after this reading, even if it was due sooner.
    ///
    /// gamepolicyd posts its pause a moment after the player leaves the game. If an app switch did
    /// not restart the wait, a second look in that moment would take the app the player went to.
    var restartsSecondLook: Bool {
        self == .posted || self == .appSwitch
    }
}

/// The decisions behind `NotifyGameModeDetector`, kept free of system calls so tests can drive them.
///
/// gamepolicyd says whether Game Mode is on but not for which process, and it has been seen to miss
/// an "off", which leaves a stale state behind. So the game is identified here and its process is
/// checked on every update:
///
/// - When gamepolicyd posts "on", the frontmost app is the game: Game Mode turns on only for the
///   app in front.
/// - At that very moment another app, or none that could be a game, may be in front. So a second
///   look about a second later takes the app in front then, and without one the state is `.inactive`.
///   Until then the game is reported as unknown, unless the first look found the game already
///   settled in this session, or found no usable app and the app taken last is the settled game.
///   That is the usual return from a pause, which then keeps its name.
/// - A reading of "on" that was not just posted (at start, on wake, after an app switch) may be
///   stale. It counts only while the frontmost app has a window covering a whole screen, which is
///   checked at every reading. Otherwise the state is `.inactive`.
/// - A pause never identifies anything: the app in front then is not the game. Nor does it report a
///   game that is not settled.
/// - Once the process taken for the game is gone, settled or not, the state is `.inactive` whatever
///   gamepolicyd says, until gamepolicyd reports "off" or posts "on" for the next game.
struct GameModeResolver {
    private enum Session: Equatable {
        /// No game is known to be running, so "on" is not trusted yet.
        case unconfirmed
        /// "On" was only read, with this app in front and covering a screen. Its name counts as settled.
        case provisional(GameIdentity)
        /// gamepolicyd posted "on". The first value is the app taken for the game, nil if no app in
        /// front could be it. The second look replaces it with the app in front then, which counts
        /// as settled. `settled` is the game settled last in this session, if any.
        case confirmed(GameIdentity?, settled: GameIdentity?, lookedAgain: Bool)
        /// The game exited. Whatever gamepolicyd still reports is stale.
        case ended

        /// The app taken for the game, settled or not. Its exit ends the session.
        var candidate: GameIdentity? {
            switch self {
            case .unconfirmed, .ended: nil
            case .provisional(let game): game
            case .confirmed(let candidate, _, _): candidate
            }
        }

        var settled: GameIdentity? {
            switch self {
            case .unconfirmed, .ended: nil
            case .provisional(let game): game
            case .confirmed(_, let settled, _): settled
            }
        }

        /// The game as reported: only a settled one is ever named.
        var game: GameIdentity? {
            candidate == settled ? candidate : nil
        }
    }

    /// Parts of macOS that can be in front but are never the game.
    private static let systemBundleIdentifiers: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.Spotlight",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.ScreenSaver.Engine",
    ]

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

    /// True while a posted "on" still needs its second look. Not during a pause, when the app in
    /// front is not the game.
    var awaitsSecondLook: Bool {
        guard case .active = current, case .confirmed(_, _, lookedAgain: false) = session else { return false }
        return true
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
        func candidate() -> GameIdentity? {
            frontmost().flatMap { couldBeTheGame($0) ? $0 : nil }
        }
        func gameExited() -> Bool {
            session.candidate.map { !isRunning($0.processIdentifier) } ?? false
        }

        switch policy {
        case .off:
            session = .unconfirmed
        case .on where trigger == .posted:
            // If nothing in front can name it, keep the app already taken for it until the second
            // look. The game settled before keeps its name if this is the same one.
            session = .confirmed(candidate() ?? session.candidate, settled: session.settled, lookedAgain: false)
        case .on where gameExited():
            // Ended below. The app that was behind the game is not the next game.
            break
        case .on:
            switch session {
            case .unconfirmed, .provisional:
                if let candidate = candidate(), coversScreen(candidate.processIdentifier) {
                    session = .provisional(candidate)
                } else {
                    session = .unconfirmed
                }
            case .confirmed where trigger == .secondLook:
                session = candidate().map { .confirmed($0, settled: $0, lookedAgain: true) } ?? .unconfirmed
            case .confirmed, .ended:
                // A stale "on" after an exit the process check saw is never confirmed by a window.
                break
            }
        case .paused:
            break
        }

        if let game = session.candidate, gameExited() {
            session = .ended
            Log.detector.notice(
                "\(game.name, privacy: .public) (pid \(game.processIdentifier, privacy: .public)) exited while gamepolicyd still reports \(String(describing: policy), privacy: .public)"
            )
        }

        let state: GameModeState =
            switch (policy, session) {
            case (.off, _), (_, .ended), (.on, .unconfirmed): .inactive
            case (.on, .provisional), (.on, .confirmed): .active(session.game)
            case (.paused, _): .paused(session.game)
            }
        guard state != current else { return nil }
        current = state
        return state
    }

    private func couldBeTheGame(_ app: GameIdentity) -> Bool {
        app.processIdentifier > 0
            && app.processIdentifier != ownProcessIdentifier
            && app.bundleIdentifier != ownBundleIdentifier
            && !Self.systemBundleIdentifiers.contains(app.bundleIdentifier ?? "")
    }
}
