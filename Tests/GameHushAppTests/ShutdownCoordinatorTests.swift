import Synchronization
import Testing

@testable import GameHush

@MainActor
@Suite struct ShutdownCoordinatorTests {
    @Test func runsTheOperationOnceForEveryCaller() async {
        let calls = Mutex(0)
        let coordinator = ShutdownCoordinator(limit: .seconds(3600)) {
            calls.withLock { $0 += 1 }
        }
        async let first = coordinator.run()
        async let second = coordinator.run()
        #expect(await [first, second] == [.finished, .finished])
        #expect(await coordinator.run() == .finished)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func stopsWaitingAtTheLimit() async {
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let coordinator = ShutdownCoordinator(limit: .zero) {
            for await _ in gate {}
        }
        #expect(await coordinator.run() == .timedOut)
        open.finish()
    }
}
