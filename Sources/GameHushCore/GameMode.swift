/// The game macOS switched Game Mode on for.
public struct GameIdentity: Codable, Hashable, Sendable {
    /// Nil for games that are not app bundles, such as a bare `java` process.
    public var bundleIdentifier: String?
    public var name: String
    public var processIdentifier: Int32

    public init(bundleIdentifier: String?, name: String, processIdentifier: Int32) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.processIdentifier = processIdentifier
    }
}

public enum GameModeState: Hashable, Sendable {
    /// No game is running, or the state could not be read.
    case inactive
    /// Game Mode is on. The game is nil while it is not known yet, which usually lasts about a
    /// second after Game Mode turns on.
    case active(GameIdentity?)
    /// A game is running but is not in front and full screen, so macOS has suspended Game Mode.
    /// The game is nil if it is not known.
    case paused(GameIdentity?)

    public var game: GameIdentity? {
        switch self {
        case .inactive: nil
        case .active(let game), .paused(let game): game
        }
    }
}

/// Reports Game Mode changes.
///
/// Missing the end of a game is worse than noticing it late, so a detector must:
/// - report `.active` only while it has positive evidence that Game Mode is on, and treat errors
///   and unknown values as `.inactive`;
/// - report `.inactive` once the game's process is gone, even if macOS never says so;
/// - name a game only once it is sure which one it is, and report it as unknown (nil) until then,
///   so that nothing that needs the game runs for the wrong one.
public protocol GameModeDetector: Sendable {
    /// Yields the current state right away, then every change, without consecutive duplicates.
    /// Observation stops when the consuming task ends. The engine calls this once.
    func states() -> AsyncStream<GameModeState>

    /// Reads the state again now and yields it if it changed.
    func refresh() async
}
