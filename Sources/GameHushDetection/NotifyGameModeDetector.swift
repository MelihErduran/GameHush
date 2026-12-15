import GameHushCore

/// Reads Game Mode from gamepolicyd's Darwin notification.
public final class NotifyGameModeDetector: GameModeDetector {
    public init() {}

    // STUB: owned by the detector branch.
    public func states() -> AsyncStream<GameModeState> {
        AsyncStream { $0.yield(.inactive) }
    }

    public func refresh() async {}
}
