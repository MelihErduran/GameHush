import GameHushCore
import Testing

@testable import GameHush

/// The fake stands in for the engine in debug runs, so it has to keep the protocol's promises.
@Suite struct FakeAutomationEngineTests {
    @Test func yieldsTheCurrentStatusThenChanges() async {
        let engine = FakeAutomationEngine(status: FakeAutomationEngine.Scenario.active.status)
        var updates = await engine.statusUpdates().makeAsyncIterator()
        #expect(await updates.next()?.isAutomationPaused == false)
        await engine.setAutomationPaused(true)
        #expect(await updates.next()?.isAutomationPaused == true)
    }

    @Test func restoringDuringAGameHolds() async {
        let engine = FakeAutomationEngine(status: FakeAutomationEngine.Scenario.active.status)
        await engine.restoreEverything()
        let status = await engine.status
        #expect(status.isHeldUntilNextGame)
        #expect(status.actions.allSatisfy { !$0.isApplied })
    }

    @Test func recordsShutdown() async {
        let engine = FakeAutomationEngine()
        await engine.start()
        await engine.shutdown()
        #expect(await engine.events == ["start", "shutdown begin", "shutdown end"])
    }
}
