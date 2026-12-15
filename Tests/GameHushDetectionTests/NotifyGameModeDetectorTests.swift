import GameHushCore
import Testing

@testable import GameHushDetection

/// Runs against the real notifyd. Whatever Game Mode is doing on this Mac, a first state must
/// arrive at once and everything must be torn down when the consumer goes away.
@Suite("Live detector wiring")
@MainActor
struct NotifyGameModeDetectorTests {
    @Test(.timeLimit(.minutes(1)))
    func yieldsAtOnceAndStopsWhenTheConsumerGoes() async {
        let detector = NotifyGameModeDetector()
        var iterator: AsyncStream<GameModeState>.Iterator? = detector.states().makeAsyncIterator()
        let first = await iterator?.next()
        #expect(first != nil)
        #expect(detector.hub.count == 1)

        await detector.refresh()
        iterator = nil
        while detector.hub.count > 0 {
            await Task.yield()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aConsumerThatLeavesAtOnceLeavesNothingRunning() async {
        let detector = NotifyGameModeDetector()
        var stream: AsyncStream<GameModeState>? = detector.states()
        let task = Task { [stream] in
            for await _ in stream! {}
        }
        stream = nil
        task.cancel()
        await task.value
        for _ in 0..<100 {
            await Task.yield()
        }
        #expect(detector.hub.count == 0)
    }
}
