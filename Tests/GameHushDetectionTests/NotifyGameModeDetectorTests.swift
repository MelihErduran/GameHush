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

/// What a pretend Mac answers, and the waits an observation has started on it.
@MainActor
private final class ProbedMac {
    var notifyState: UInt64? = 0
    var frontmost: GameIdentity?
    /// Every wait so far, in order.
    private(set) var started: [Duration] = []
    private var waiting: [Int: AsyncStream<Never>.Continuation] = [:]

    /// The waits still running.
    var pending: [Duration] { waiting.keys.sorted().map { started[$0] } }

    var probe: SystemProbe {
        SystemProbe(
            notifyState: { _ in self.notifyState },
            frontmost: { self.frontmost },
            coversScreen: { _ in false },
            isRunning: { _ in true },
            sleep: { try await self.sleep($0) }
        )
    }

    /// Ends the wait that was started last with this length.
    func finish(_ duration: Duration) {
        waiting.filter { started[$0.key] == duration }.max { $0.key < $1.key }?.value.finish()
    }

    private func sleep(_ duration: Duration) async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Never.self)
        let id = started.count
        started.append(duration)
        waiting[id] = continuation
        // Ends when `finish` is called or the task is cancelled.
        for await _ in stream {}
        waiting[id] = nil
        try Task.checkCancellation()
    }
}

/// Calls `recheck` directly instead of starting the observation, so nothing on this Mac interferes.
@Suite("Detector timers", .timeLimit(.minutes(1)))
@MainActor
struct DetectorTimerTests {
    private let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 101)
    private let poll = LiveObservation.pollInterval
    private let look = LiveObservation.secondLookDelay
    private let mac = ProbedMac()
    private let observation: LiveObservation
    private let stream: AsyncStream<GameModeState>

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: GameModeState.self)
        self.stream = stream
        observation = LiveObservation(continuation: continuation, probe: mac.probe)
    }

    private func post(_ state: UInt64) {
        mac.notifyState = state
        observation.recheck(.posted)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled {
            await Task.yield()
        }
    }

    @Test func looksAgainASecondAfterAPostedOnAndThenRestsWhileInactive() async {
        var states = stream.makeAsyncIterator()
        observation.recheck(.other)
        #expect(await states.next() == .inactive)
        post(1)
        #expect(await states.next() == .active(nil))
        await waitUntil { mac.pending.count == 2 }
        #expect(Set(mac.pending) == [poll, look])

        mac.finish(look)
        #expect(await states.next() == .inactive)
        await waitUntil { mac.pending.isEmpty }
        #expect(mac.started.count == 2, "nothing waits while Game Mode is off")
    }

    @Test func anAppSwitchStartsTheWaitAgainButOtherReadingsDoNot() async {
        var states = stream.makeAsyncIterator()
        post(1)
        #expect(await states.next() == .active(nil))
        await waitUntil { mac.pending.count == 2 }

        observation.recheck(.other)
        mac.frontmost = game
        observation.recheck(.appSwitch)
        await waitUntil { mac.started.count == 3 && mac.pending.count == 2 }
        #expect(mac.started.filter { $0 == look }.count == 2)

        mac.finish(look)
        #expect(await states.next() == .active(game))
        await waitUntil { mac.pending == [poll] }
        observation.stop()
        await waitUntil { mac.pending.isEmpty }
    }

    @Test(arguments: [UInt64(0), 2])
    func aPauseOrAnOffCallsOffTheSecondLook(state: UInt64) async {
        post(1)
        await waitUntil { mac.pending.count == 2 }
        post(state)
        await waitUntil { mac.pending == (state == 2 ? [poll] : []) }
        observation.stop()
        await waitUntil { mac.pending.isEmpty }
        #expect(mac.started.count == 2)
    }
}
