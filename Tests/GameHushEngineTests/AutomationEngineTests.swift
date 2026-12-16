import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

private let gameA = GameIdentity(bundleIdentifier: "com.example.a", name: "Game A", processIdentifier: 101)
private let gameB = GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 202)
private let original = ActionSnapshot(values: ["state": "original"])

/// One engine with a shortcut-like and a hooks-like action, all fakes.
private struct Harness {
    let events = EventLog()
    let detector: FakeDetector
    let store: MemoryStore
    let settings = MemorySettings()
    let clock = ManualClock()
    /// Behaves like the Spotlight shortcut action.
    let quick: FakeAction
    /// Behaves like the hooks action.
    let slow: FakeAction
    let engine: AutomationEngine

    /// - Parameter slowNeedsGame: Whether the hooks-like action waits for the game to be named, as
    ///   the real one does.
    init(store: MemoryStore = MemoryStore(), slowNeedsGame: Bool = false, configure: (MemorySettings) -> Void = { _ in }) {
        detector = FakeDetector(events: events)
        self.store = store
        quick = FakeAction("quick", pauseBehavior: .undoImmediately, events: events)
        slow = FakeAction("slow", pauseBehavior: .undoAfterGracePeriod, needsGame: slowNeedsGame, events: events)
        configure(settings)
        engine = AutomationEngine(
            detector: detector,
            actions: [quick, slow],
            store: store,
            settings: settings,
            gracePeriod: .seconds(15),
            clock: clock
        )
    }

    func status() async -> EngineStatus {
        var iterator = await engine.statusUpdates().makeAsyncIterator()
        return await iterator.next()!
    }

    func status(of action: FakeAction) async -> ActionStatus {
        await status().actions.first { $0.id == action.id }!
    }

    func waitUntilApplied(_ actions: FakeAction..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil(actions, areApplied: true, sourceLocation: sourceLocation)
    }

    func waitUntilUndone(_ actions: FakeAction..., sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil(actions, areApplied: false, sourceLocation: sourceLocation)
    }

    /// Also waits for the calls to have returned, since the status changes just before.
    private func waitUntil(_ actions: [FakeAction], areApplied: Bool, sourceLocation: SourceLocation) async throws {
        try await eventually(areApplied ? "applied" : "undone", sourceLocation: sourceLocation) {
            let status = await status()
            return actions.allSatisfy { action in
                action.isIdle && status.actions.first { $0.id == action.id }!.isApplied == areApplied
            }
        }
    }

    func waitForCalls(_ action: FakeAction, _ names: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("\(action.id) calls are \(names)", sourceLocation: sourceLocation) {
            action.callNames == names && action.isIdle
        }
        await settle()
    }

    /// Returns once no action has a step in progress. The engine finishes a step, for example by
    /// updating the record, a little after the call to the action has returned.
    func settle() async {
        // Changes nothing, but waits for every action.
        await engine.setAutomationPaused(settings.isAutomationPaused())
    }

    func waitForSleepers(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("\(count) timers are waiting", sourceLocation: sourceLocation) { clock.sleeperCount == count }
    }

    func startInGame(_ game: GameIdentity = gameA) async throws {
        await engine.start()
        detector.send(.active(game))
        try await waitUntilApplied(quick, slow)
    }
}

@Suite struct AutomationEngineTests {
    // MARK: - Applying and undoing

    @Test func appliesDuringGameAndUndoesAfterwards() async throws {
        let h = Harness()
        try await h.startInGame()

        for action in [h.quick, h.slow] {
            #expect(action.calls == [.capture, .activate(ActionContext(game: gameA, trigger: .gameStarted))])
        }
        #expect(h.store.record?.game == gameA)
        #expect(h.store.record?.actions.mapValues(\.snapshot) == [h.quick.id: original, h.slow.id: original])

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        }
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    @Test func recordIsOnDiskBeforeActivate() async throws {
        let h = Harness()
        let recordedAtActivate = Locked<ActionRecord?>(nil)
        h.quick.configure { behavior in
            behavior.onActivate = { [store = h.store, id = h.quick.id] in
                recordedAtActivate.value = store.record?.actions[id]
            }
        }
        try await h.startInGame()
        #expect(recordedAtActivate.value?.snapshot == original)
        await h.engine.shutdown()
    }

    @Test func doesNotActivateWhenTheRecordCannotBeSaved() async throws {
        let h = Harness()
        h.store.setFailSaves(true)
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("errors are reported") {
            await h.status().actions.allSatisfy { $0.lastError != nil }
        }
        #expect(h.quick.callNames == ["capture"])
        #expect(h.slow.callNames == ["capture"])
        #expect(await h.status(of: h.quick).isApplied == false)
        await h.engine.shutdown()
        #expect(h.quick.callNames == ["capture"])
    }

    @Test func nilSnapshotMeansNothingToDo() async throws {
        let h = Harness()
        h.quick.configure { $0.snapshot = nil }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.slow)
        try await h.waitForCalls(h.quick, ["capture"])
        #expect(h.store.record?.actions.keys.sorted { $0.rawValue < $1.rawValue } == [h.slow.id])

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.slow)
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture"])
        await h.engine.shutdown()
    }

    @Test func failedActivateIsUndoneAndNotRetriedUntilTheNextActive() async throws {
        let h = Harness()
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameStarted), original))
        let status = await h.status(of: h.quick)
        #expect(status.lastError != nil)
        #expect(status.isApplied == false)
        #expect(h.store.record?.actions[h.quick.id] == nil)

        // Other events do not bring it back.
        await h.engine.setAutomationPaused(true)
        await h.engine.setAutomationPaused(false)
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"])

        // The next `.active` does.
        h.detector.send(.paused(gameA))
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate"])
        try await h.waitUntilApplied(h.quick)
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.shutdown()
    }

    @Test func failedCaptureIsReportedAndNothingIsApplied() async throws {
        let h = Harness()
        h.quick.configure { $0.captureError = FakeError() }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("error reported") { await h.status(of: h.quick).lastError != nil }
        #expect(h.quick.callNames == ["capture"])
        #expect(h.store.record?.actions[h.quick.id] == nil)
        await h.engine.shutdown()
    }

    // MARK: - Failed undo

    @Test func failedUndoKeepsTheRecordAndRetriesOnSchedule() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 4 }
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.slow)
        try await h.waitForSleepers(1)

        var attempts = 1
        #expect(h.quick.count("deactivate") == attempts)
        #expect(h.store.record?.actions[h.quick.id]?.snapshot == original)
        #expect(await h.status(of: h.quick).lastError != nil)
        #expect(await h.status(of: h.quick).isApplied)

        for delay in [Duration.seconds(1), .seconds(5), .seconds(30), .seconds(60)] {
            h.clock.advance(by: delay - .milliseconds(1))
            try await letOtherTasksRun()
            #expect(h.quick.count("deactivate") == attempts, "no attempt before \(delay)")
            h.clock.advance(by: .milliseconds(1))
            attempts += 1
            try await eventually("attempt \(attempts)") { h.quick.count("deactivate") == attempts && h.quick.isIdle }
            if attempts < 5 { try await h.waitForSleepers(1) }
        }

        try await h.waitUntilUndone(h.quick)
        #expect(h.store.contents == .none)
        #expect(await h.status(of: h.quick).lastError == nil)
        for call in h.quick.calls.dropFirst(2) {
            #expect(call == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        }
        #expect(h.clock.sleeperCount == 0)
        await h.engine.shutdown()
    }

    @Test func retriesEverySixtySecondsAfterThat() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 6 }
        h.detector.send(.inactive)
        try await h.waitForSleepers(1)
        var attempts = 1
        for delay in [Duration.seconds(1), .seconds(5), .seconds(30), .seconds(60), .seconds(60), .seconds(60)] {
            try await h.waitForSleepers(1)
            h.clock.advance(by: delay)
            attempts += 1
            try await eventually("attempt \(attempts)") { h.quick.count("deactivate") == attempts && h.quick.isIdle }
        }
        try await h.waitUntilUndone(h.quick)
        await h.engine.shutdown()
    }

    @Test func undoesWhatFailedToUndoBeforeApplyingAgain() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 1 }
        h.detector.send(.inactive)
        try await h.waitForSleepers(1)

        // A new game does not wait for the retry timer, but undoes first.
        h.detector.send(.active(gameB))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "deactivate", "capture", "activate"])
        try await h.waitUntilApplied(h.quick)
        #expect(h.clock.sleeperCount == 0)
        await h.engine.shutdown()
    }

    // MARK: - Failed writes

    @Test func aSuccessfulUndoIsNotRepeatedWhenTheFileCannotBeWritten() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailSaves(true)
        await h.engine.setAction(h.slow.id, enabled: false)
        #expect(h.slow.callNames == ["capture", "activate", "deactivate"])
        #expect(await h.status(of: h.slow).isApplied == false)
        #expect(await h.status(of: h.slow).lastError == nil)
        #expect(h.store.record.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id], "still on disk")

        // Only the write is tried again, with the waits of a failed undo.
        var attempts = h.store.attemptCount
        for delay in [Duration.seconds(1), .seconds(5), .seconds(30), .seconds(60), .seconds(60)] {
            try await h.waitForSleepers(1)
            h.clock.advance(by: delay - .milliseconds(1))
            try await letOtherTasksRun()
            #expect(h.store.attemptCount == attempts, "no attempt before \(delay)")
            h.clock.advance(by: .milliseconds(1))
            attempts += 1
            try await eventually("write \(attempts)") { h.store.attemptCount == attempts }
        }
        h.store.setFailSaves(false)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(60))
        try await eventually("file updated") { h.store.record.map { Set($0.actions.keys) } == [h.quick.id] }
        try await letOtherTasksRun()
        #expect(h.clock.sleeperCount == 0)
        #expect(h.slow.count("deactivate") == 1)
        #expect(await h.status(of: h.quick).isApplied)
        await h.engine.shutdown()
    }

    /// Deleting a file works on a full disk.
    @Test func theLastUndoDeletesTheFileAlthoughTheWriteBeforeItFailed() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailSaves(true)
        await h.engine.setAction(h.quick.id, enabled: false)
        try await h.waitForSleepers(1)
        await h.engine.setAction(h.slow.id, enabled: false)
        #expect(h.store.contents == .none)
        try await h.waitForSleepers(0)
        #expect(h.quick.count("deactivate") == 1)
        #expect(h.slow.count("deactivate") == 1)
        await h.engine.shutdown()
    }

    @Test func bothUndoneAtOnceOnAFullDiskLeaveNoFile() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailSaves(true)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        #expect(h.store.contents == .none)
        try await h.waitForSleepers(0)
        #expect(h.quick.count("deactivate") == 1)
        #expect(h.slow.count("deactivate") == 1)
        await h.engine.shutdown()
    }

    @Test func aNewRecordReplacesAWriteThatIsStillPending() async throws {
        let h = Harness()
        try await h.startInGame(gameA)
        h.store.setFailSaves(true)
        h.store.setFailClears(true)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        try await h.waitForSleepers(1)
        #expect(h.store.record?.game == gameA)

        h.store.setFailSaves(false)
        h.store.setFailClears(false)
        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        try await h.waitForSleepers(0)
        let saved = h.store.record
        #expect(saved?.game == gameB)
        #expect(saved.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id])

        let attempts = h.store.attemptCount
        h.clock.advance(by: .seconds(120))
        try await letOtherTasksRun()
        #expect(h.store.record == saved)
        #expect(h.store.attemptCount == attempts)
        #expect(h.quick.count("deactivate") == 1)
        await h.engine.shutdown()
        #expect(h.store.contents == .none)
    }

    @Test func aWriteStaysPendingWhenTheNextGameCannotBeSavedEither() async throws {
        let h = Harness()
        try await h.startInGame(gameA)
        h.store.setFailSaves(true)
        h.store.setFailClears(true)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        h.detector.send(.active(gameB))
        try await eventually("errors are reported") {
            await h.status().actions.allSatisfy { $0.lastError != nil }
        }
        #expect(h.quick.callNames == ["capture", "activate", "deactivate", "capture"])
        #expect(h.store.record?.game == gameA)

        h.store.setFailClears(false)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(1))
        try await eventually("file deleted") { h.store.contents == .none }
        try await h.waitForSleepers(0)
        #expect(h.quick.count("deactivate") == 1)
        await h.engine.shutdown()
    }

    @Test func shutdownTriesAPendingWriteOnceMore() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailClears(true)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        try await h.waitForSleepers(1)
        h.store.setFailClears(false)
        await h.engine.shutdown()
        #expect(h.store.contents == .none)
        #expect(h.clock.sleeperCount == 0)
        #expect(h.quick.count("deactivate") == 1)
        #expect(h.slow.count("deactivate") == 1)
    }

    @Test func shutdownReturnsWhenTheFileStillCannotBeWritten() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailSaves(true)
        h.store.setFailClears(true)
        await h.engine.shutdown()
        #expect(h.quick.count("deactivate") == 1)
        #expect(h.slow.count("deactivate") == 1)
        #expect(h.store.record.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id])
        #expect(h.clock.sleeperCount == 0)
    }

    @Test func anUndoneActionIsNotDroppedFromTheRecordWithOneThatFailed() async throws {
        let h = Harness()
        try await h.startInGame()
        h.store.setFailSaves(true)
        h.quick.configure { $0.deactivateFailures = 1 }
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.slow)
        // The undo of one, the write for the other.
        try await h.waitForSleepers(2)
        #expect(h.store.record?.actions[h.quick.id]?.snapshot == original)
        h.clock.advance(by: .seconds(1))
        try await h.waitUntilUndone(h.quick)
        #expect(h.store.contents == .none)
        try await h.waitForSleepers(0)
        #expect(h.quick.count("deactivate") == 2)
        #expect(h.slow.count("deactivate") == 1)
        await h.engine.shutdown()
    }

    // MARK: - Errors

    @Test func switchingOffClearsAnApplyErrorAndSwitchingOnTriesAgain() async throws {
        let h = Harness()
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        #expect(await h.status(of: h.quick).lastError != nil)

        await h.engine.setAction(h.quick.id, enabled: false)
        #expect(await h.status(of: h.quick).lastError == nil)
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"])

        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(h.quick.callNames == ["capture", "activate", "deactivate", "capture", "activate"])
        #expect(h.quick.calls.last == .activate(ActionContext(game: gameA, trigger: .actionToggled)))
        #expect(await h.status(of: h.quick).isApplied)
        await h.engine.shutdown()
    }

    @Test func switchingOnTriesAgainAfterANilSnapshot() async throws {
        let h = Harness()
        h.quick.configure { $0.snapshot = nil }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture"])
        h.quick.configure { $0.snapshot = original }
        await h.engine.setAction(h.quick.id, enabled: false)
        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(h.quick.callNames == ["capture", "capture", "activate"])
        await h.engine.shutdown()
    }

    @Test func restoreEverythingClearsAnApplyErrorOnceTheActionIsUndone() async throws {
        let h = Harness()
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.slow)
        #expect(await h.status(of: h.quick).lastError != nil, "still shown after the game")

        await h.engine.restoreEverything()
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.shutdown()
    }

    @Test func restoreEverythingShowsAFailedUndoUntilItSucceeds() async throws {
        let h = Harness()
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])

        h.quick.configure { $0.deactivateFailures = 1 }
        await h.engine.restoreEverything()
        #expect(await h.status(of: h.quick).lastError?.hasPrefix("Could not undo") == true)

        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(1))
        try await eventually("error cleared") { await h.status(of: h.quick).lastError == nil }
        #expect(h.quick.callNames == ["capture", "activate", "deactivate", "deactivate", "deactivate"])
        await h.engine.shutdown()
    }

    @Test func anErrorFromAFailingUndoStaysWhateverTheUserSwitches() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 100 }
        await h.engine.setAction(h.quick.id, enabled: false)
        let error = await h.status(of: h.quick).lastError
        #expect(error?.hasPrefix("Could not undo") == true)

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.slow)
        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(await h.status(of: h.quick).lastError == error)
        await h.engine.setAction(h.quick.id, enabled: false)
        #expect(await h.status(of: h.quick).lastError == error)
        await h.engine.restoreEverything()
        #expect(await h.status(of: h.quick).lastError == error)
        await h.engine.shutdown()
    }

    @Test func anApplyErrorIsShownAgainOnceAFailedUndoSucceeded() async throws {
        let h = Harness()
        h.quick.configure {
            $0.activateErrors = [FakeError(message: "no guard")]
            $0.deactivateFailures = 1
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForSleepers(1)
        #expect(await h.status(of: h.quick).lastError?.hasPrefix("Could not undo") == true)
        h.clock.advance(by: .seconds(1))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "deactivate"])
        try await eventually("the first error is back") {
            await h.status(of: h.quick).lastError?.contains("no guard") == true
        }
        await h.engine.shutdown()
    }

    /// Switching on counts as wanting the action again, so a failed undo does not wait for its timer.
    @Test func switchingOnAfterAFailedApplyAndUndoUndoesAtOnceAndTriesAgain() async throws {
        let h = Harness()
        h.quick.configure {
            $0.activateErrors = [FakeError()]
            $0.deactivateFailures = 1
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForSleepers(1)
        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(h.quick.callNames == ["capture", "activate", "deactivate", "deactivate", "capture", "activate"])
        #expect(await h.status(of: h.quick).lastError == nil)
        #expect(h.clock.sleeperCount == 0)
        await h.engine.shutdown()
    }

    // MARK: - Interruptions

    @Test func anInterruptionUndoesAtOnceAndLastsUntilTheNextActive() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.interrupt("guard lost")
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        try await h.waitUntilUndone(h.quick)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .interrupted), original))
        #expect(await h.status(of: h.quick).lastError == "guard lost")
        #expect(await h.status(of: h.slow).isApplied)

        await h.engine.setAutomationPaused(true)
        await h.engine.setAutomationPaused(false)
        try await h.waitUntilApplied(h.slow)
        #expect(h.quick.count("activate") == 1)

        h.detector.send(.paused(gameA))
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.shutdown()
    }

    @Test func switchingOnAfterAnInterruptionTriesAgain() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.interrupt("guard lost")
        try await h.waitUntilUndone(h.quick)
        await h.engine.setAction(h.quick.id, enabled: false)
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(await h.status(of: h.quick).isApplied)
        await h.engine.shutdown()
    }

    @Test func anInterruptionAlsoUndoesWhatAPauseWouldKeep() async throws {
        let h = Harness()
        try await h.startInGame()
        h.detector.send(.paused(gameA))
        try await h.waitUntilUndone(h.quick)
        h.slow.interrupt("stopped")
        try await h.waitUntilUndone(h.slow)
        #expect(h.slow.calls.last == .deactivate(ActionContext(game: gameA, trigger: .interrupted), original))
        #expect(await h.status(of: h.slow).lastError == "stopped")
        await h.engine.shutdown()
    }

    @Test func anInterruptionDuringCaptureMeansNoActivation() async throws {
        let h = Harness()
        let gate = Gate()
        h.quick.configure { $0.captureGate = gate }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("capture is running") { h.quick.callNames == ["capture"] }
        h.quick.interrupt("guard lost")
        try await eventually("message shown") { await h.status(of: h.quick).lastError == "guard lost" }
        gate.open()
        try await h.waitUntilApplied(h.slow)
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture"])
        #expect(await h.status(of: h.quick).lastError == "guard lost")
        await h.engine.shutdown()
    }

    @Test(arguments: [true, false])
    func anInterruptionDuringActivateCancelsAndUndoesIt(honorsCancellation: Bool) async throws {
        let h = Harness()
        let gate = Gate()
        h.quick.configure {
            $0.activateGate = gate
            $0.activateHonorsCancellation = honorsCancellation
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("activate is running") { h.quick.callNames == ["capture", "activate"] }
        h.quick.interrupt("guard lost")
        try await eventually("message shown") { await h.status(of: h.quick).lastError == "guard lost" }
        // Without cancellation, `activate` still succeeds. That must not count as a success.
        if !honorsCancellation { gate.open() }
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        try await h.waitUntilUndone(h.quick)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .interrupted), original))
        #expect(await h.status(of: h.quick).lastError == "guard lost")
        #expect(h.store.record?.actions[h.quick.id] == nil)
        #expect(h.quick.maxInFlight == 1)
        await h.engine.shutdown()
    }

    /// The next `.active` allows applying again, but not keeping what was interrupted.
    @Test func anInterruptedActivateIsUndoneEvenIfWantedAgainBeforeItReturns() async throws {
        let h = Harness()
        let gate = Gate()
        h.quick.configure {
            $0.activateGate = gate
            $0.activateHonorsCancellation = false
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("activate is running") { h.quick.callNames == ["capture", "activate"] }
        h.quick.interrupt("guard lost")
        try await eventually("message shown") { await h.status(of: h.quick).lastError == "guard lost" }
        h.detector.send(.active(gameB))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameB) }
        gate.open()
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate"])
        try await h.waitUntilApplied(h.quick)
        #expect(await h.status(of: h.quick).lastError == nil)
        #expect(h.quick.maxInFlight == 1)
        await h.engine.shutdown()
    }

    @Test func anInterruptionDuringAnUndoIsIgnored() async throws {
        let h = Harness()
        try await h.startInGame()
        let gate = Gate()
        h.quick.configure { $0.deactivateGate = gate }
        h.detector.send(.paused(gameA))
        try await eventually("deactivate is running") { h.quick.callNames.last == "deactivate" }
        h.quick.interrupt("guard lost")
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        #expect(await h.status(of: h.quick).lastError == nil)
        gate.open()

        // What is applied next is a new change, which the message was not about.
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate"])
        try await h.waitUntilApplied(h.quick)
        #expect(h.quick.maxInFlight == 1)
        await h.engine.shutdown()
    }

    @Test func anInterruptionWhileNotAppliedIsIgnored() async throws {
        let h = Harness()
        await h.engine.start()
        h.quick.interrupt("too early")
        try await letOtherTasksRun()
        #expect(h.quick.calls.isEmpty)
        #expect(await h.status(of: h.quick).lastError == nil)

        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick, h.slow)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        h.quick.interrupt("too late")
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"])
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.shutdown()
    }

    @Test func theMessageOutlivesAFailingUndo() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 1 }
        h.quick.interrupt("guard lost")
        try await h.waitForSleepers(1)
        #expect(await h.status(of: h.quick).lastError?.hasPrefix("Could not undo") == true)
        #expect(await h.status(of: h.quick).isApplied)

        h.clock.advance(by: .seconds(1))
        try await h.waitUntilUndone(h.quick)
        #expect(await h.status(of: h.quick).lastError == "guard lost")
        #expect(h.quick.callNames == ["capture", "activate", "deactivate", "deactivate"])
        await h.engine.shutdown()
    }

    @Test func anInterruptionDoesNotWaitForTheRetryOfAFailedUndo() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 1 }
        h.detector.send(.paused(gameA))
        // The grace period and the retry.
        try await h.waitForSleepers(2)
        h.quick.interrupt("guard lost")
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "deactivate"])
        try await h.waitUntilUndone(h.quick)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .interrupted), original))
        try await h.waitForSleepers(1)
        await h.engine.shutdown()
    }

    @Test func anInterruptionDuringShutdownChangesNothing() async throws {
        let h = Harness()
        try await h.startInGame()
        let gate = Gate()
        h.quick.configure {
            $0.deactivateGate = gate
            $0.deactivateFailures = 100
        }
        let shutdown = Task { await h.engine.shutdown() }
        try await eventually("deactivate is running") { h.quick.callNames.last == "deactivate" }
        h.quick.interrupt("guard lost")
        try await letOtherTasksRun()
        gate.open()
        await shutdown.value
        h.quick.interrupt("guard lost again")
        try await letOtherTasksRun()
        #expect(h.quick.count("deactivate") == 1)
        #expect(await h.status(of: h.quick).lastError?.hasPrefix("Could not undo") == true)
        #expect(h.store.record?.actions[h.quick.id]?.snapshot == original)
        #expect(h.clock.sleeperCount == 0)
    }

    @Test func shutdownDuringAnInterruptedUndoWaitsForIt() async throws {
        let h = Harness()
        try await h.startInGame()
        let gate = Gate()
        h.quick.configure { $0.deactivateGate = gate }
        h.quick.interrupt("guard lost")
        try await eventually("deactivate is running") { h.quick.callNames.last == "deactivate" }
        let shutdown = Task { await h.engine.shutdown() }
        try await h.waitUntilUndone(h.slow)
        gate.open()
        await shutdown.value
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"])
        #expect(h.store.contents == .none)
    }

    // MARK: - Overlap

    @Test func activateIsCancelledAndUndoneWhenNoLongerWanted() async throws {
        let h = Harness()
        let gate = Gate()
        h.quick.configure { $0.activateGate = gate }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("activate is running") { h.quick.callNames == ["capture", "activate"] }

        h.detector.send(.paused(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gamePaused), original))
        #expect(h.quick.maxInFlight == 1)
        #expect(h.store.record?.actions[h.quick.id] == nil)
        // Cancelling is not a failure.
        #expect(await h.status(of: h.quick).lastError == nil)
        await h.engine.shutdown()
    }

    @Test func wantedAgainDuringCancelledActivateUndoesThenAppliesAgain() async throws {
        let h = Harness()
        let deactivateGate = Gate()
        h.quick.configure {
            $0.activateGate = Gate()
            $0.deactivateGate = deactivateGate
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("activate is running") { h.quick.callNames == ["capture", "activate"] }

        h.detector.send(.paused(gameA))
        try await eventually("deactivate is running") { h.quick.callNames.last == "deactivate" }
        h.quick.configure { $0.activateGate = nil }
        h.detector.send(.active(gameA))
        h.detector.send(.paused(gameA))
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"], "nothing overlaps the running deactivate")

        deactivateGate.open()
        try await h.waitUntilApplied(h.quick)
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate"])
        #expect(h.quick.maxInFlight == 1)
        #expect(h.store.record?.actions[h.quick.id]?.snapshot == original)
        await h.engine.shutdown()
    }

    @Test func rapidFlappingEndsInTheLatestStateWithoutOverlap() async throws {
        let h = Harness()
        let activateGate = Gate()
        h.quick.configure { $0.activateGate = activateGate }
        h.slow.configure { $0.activateGate = activateGate }
        await h.engine.start()
        for _ in 0..<20 {
            h.detector.send(.active(gameA))
            h.detector.send(.paused(gameA))
        }
        // Occurs nowhere else in the burst, so seeing it means the engine has seen all of it.
        h.detector.send(.active(gameB))
        activateGate.open()

        try await eventually("the whole burst seen") { await h.status().gameMode == .active(gameB) }
        await h.settle()
        for action in [h.quick, h.slow] {
            #expect(await h.status(of: action).isApplied)
            #expect(action.maxInFlight == 1)
            #expect(action.callNames.last == "activate")
            #expect(action.count("activate") == action.count("deactivate") + 1)
        }
        #expect(h.store.record.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id])

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    @Test func undoAndApplyAlternateUnderRapidChanges() async throws {
        let h = Harness()
        try await h.startInGame()
        let deactivateGate = Gate()
        h.quick.configure { $0.deactivateGate = deactivateGate }
        h.detector.send(.paused(gameA))
        try await eventually("deactivate is running") { h.quick.callNames.last == "deactivate" }
        for _ in 0..<10 {
            h.detector.send(.active(gameA))
            h.detector.send(.paused(gameA))
        }
        h.detector.send(.inactive)
        h.detector.send(.active(gameB))
        try await letOtherTasksRun()
        deactivateGate.open()

        try await h.waitUntilApplied(h.quick)
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate"])
        #expect(h.quick.calls.last == .activate(ActionContext(game: gameB, trigger: .gameStarted)))
        #expect(h.quick.maxInFlight == 1)
        await h.engine.shutdown()
    }

    @Test func aSlowActionDoesNotDelayAnother() async throws {
        let h = Harness()
        let slowGate = Gate()
        h.slow.configure {
            $0.activateGate = slowGate
            $0.activateHonorsCancellation = false
        }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        #expect(h.slow.callNames == ["capture", "activate"])

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick)
        #expect(h.slow.callNames == ["capture", "activate"], "still stuck in activate")

        slowGate.open()
        try await h.waitForCalls(h.slow, ["capture", "activate", "deactivate"])
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    // MARK: - Pause and grace period

    @Test func pauseUndoesQuickActionsAtOnceAndSlowOnesAfterTheGracePeriod() async throws {
        let h = Harness()
        try await h.startInGame()
        h.detector.send(.paused(gameA))
        try await h.waitUntilUndone(h.quick)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gamePaused), original))
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(14))
        try await letOtherTasksRun()
        #expect(h.slow.callNames == ["capture", "activate"])

        h.clock.advance(by: .seconds(1))
        try await h.waitUntilUndone(h.slow)
        #expect(h.slow.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gamePaused), original))
        await h.engine.shutdown()
    }

    @Test func returningToTheGameCancelsTheGracePeriod() async throws {
        let h = Harness()
        try await h.startInGame()
        h.detector.send(.paused(gameA))
        try await h.waitUntilUndone(h.quick)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(10))
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        try await h.waitForSleepers(0)

        // A new pause starts a new grace period.
        h.detector.send(.paused(gameA))
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(10))
        try await letOtherTasksRun()
        #expect(h.slow.callNames == ["capture", "activate"])
        h.clock.advance(by: .seconds(5))
        try await h.waitUntilUndone(h.slow)
        await h.engine.shutdown()
    }

    @Test func gameEndingEndsTheGracePeriodAtOnce() async throws {
        let h = Harness()
        try await h.startInGame()
        h.detector.send(.paused(gameA))
        try await h.waitForSleepers(1)
        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        #expect(h.slow.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        await h.engine.shutdown()
    }

    @Test func pauseNeverAppliesAnythingNew() async throws {
        let h = Harness { $0.setAction(ActionID(rawValue: "slow"), enabled: false) }
        await h.engine.start()
        h.detector.send(.paused(gameA))
        try await letOtherTasksRun()
        #expect(h.quick.calls.isEmpty && h.slow.calls.isEmpty)

        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        h.detector.send(.paused(gameA))
        try await h.waitUntilUndone(h.quick)
        await h.engine.setAction(h.slow.id, enabled: true)
        await h.engine.setAutomationPaused(true)
        await h.engine.setAutomationPaused(false)
        try await letOtherTasksRun()
        #expect(h.slow.calls.isEmpty)
        await h.engine.shutdown()
    }

    // MARK: - Settings

    @Test func togglingAnActionTakesEffectDuringAGame() async throws {
        let h = Harness()
        try await h.startInGame()
        await h.engine.setAction(h.quick.id, enabled: false)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .actionToggled), original))
        #expect(h.settings.isActionEnabled(h.quick.id) == false)
        #expect(await h.status(of: h.quick).isEnabled == false)

        await h.engine.setAction(h.quick.id, enabled: true)
        #expect(h.quick.calls.last == .activate(ActionContext(game: gameA, trigger: .actionToggled)))
        #expect(h.settings.isActionEnabled(h.quick.id))
        await h.engine.shutdown()
    }

    @Test func pausingAutomationUndoesEverything() async throws {
        let h = Harness()
        try await h.startInGame()
        await h.engine.setAutomationPaused(true)
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .deactivate(ActionContext(game: gameA, trigger: .automationToggled), original))
        }
        #expect(h.settings.isAutomationPaused())
        #expect(await h.status().isAutomationPaused)
        #expect(h.store.contents == .none)

        await h.engine.setAutomationPaused(false)
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .activate(ActionContext(game: gameA, trigger: .automationToggled)))
        }
        await h.engine.shutdown()
    }

    @Test func readsSettingsAtLaunch() async throws {
        let h = Harness { $0.setAutomationPaused(true) }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        try await letOtherTasksRun()
        #expect(h.quick.calls.isEmpty)
        #expect(await h.status().isAutomationPaused)
        await h.engine.shutdown()
    }

    // MARK: - Start

    @Test func undoesALeftoverSessionBeforeListening() async throws {
        let leftover = SessionRecord(
            game: gameB,
            actions: [
                ActionID(rawValue: "quick"): ActionRecord(snapshot: original, appliedAt: Date(timeIntervalSince1970: 0)),
                ActionID(rawValue: "retired"): ActionRecord(snapshot: original, appliedAt: Date(timeIntervalSince1970: 0)),
            ]
        )
        // Undone whatever the settings say.
        let h = Harness(store: MemoryStore(.record(leftover))) { settings in
            settings.setAutomationPaused(true)
            settings.setAction(ActionID(rawValue: "quick"), enabled: false)
        }
        await h.engine.start()
        #expect(h.quick.calls == [.deactivate(ActionContext(game: gameB, trigger: .crashRecovery), original)])
        #expect(h.slow.calls.isEmpty)
        #expect(h.store.contents == .none)
        try await eventually("listening") { h.events.all.contains("detector states") }
        #expect(h.events.all == ["quick interruptions", "slow interruptions", "quick deactivate", "detector states"])
        await h.engine.shutdown()
    }

    @Test func dropsUnknownActionsFromALeftoverSessionEvenIfUndoFails() async throws {
        let leftover = SessionRecord(
            game: gameB,
            actions: [
                ActionID(rawValue: "quick"): ActionRecord(snapshot: original, appliedAt: Date(timeIntervalSince1970: 0)),
                ActionID(rawValue: "retired"): ActionRecord(snapshot: original, appliedAt: Date(timeIntervalSince1970: 0)),
            ]
        )
        let h = Harness(store: MemoryStore(.record(leftover)))
        h.quick.configure { $0.deactivateFailures = 1 }
        await h.engine.start()
        #expect(h.store.record?.actions.keys.map(\.rawValue) == ["quick"])
        #expect(h.store.record?.game == gameB)
        #expect(await h.status(of: h.quick).isApplied)

        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(1))
        try await h.waitUntilUndone(h.quick)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameB, trigger: .crashRecovery), original))
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    @Test func undoesEverythingWithoutSnapshotWhenTheLeftoverIsUnreadable() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        await h.engine.start()
        for action in [h.quick, h.slow] {
            #expect(action.calls == [.deactivate(ActionContext(game: nil, trigger: .crashRecovery), nil)])
        }
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    @Test func keepsAnUnreadableLeftoverUntilEveryUndoSucceeded() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        h.quick.configure { $0.deactivateFailures = 2 }
        await h.engine.start()
        #expect(h.store.contents == .unreadable)

        // Saving now would erase the only trace of what still needs undoing.
        h.detector.send(.active(gameA))
        try await eventually("slow reports an error") { await h.status(of: h.slow).lastError != nil }
        try await eventually("quick tried again") { h.quick.count("deactivate") == 2 && h.quick.isIdle }
        #expect(h.store.contents == .unreadable)
        #expect(h.slow.callNames == ["deactivate", "capture"])

        h.detector.send(.inactive)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(5))
        try await eventually("file removed") { h.store.contents == .none }
        #expect(h.quick.calls.allSatisfy { if case .deactivate(_, nil) = $0 { true } else { false } })
        await h.engine.shutdown()
    }

    @Test func anUnreadableLeftoverThatCannotBeDeletedBlocksOnlyNewChanges() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        h.store.setFailClears(true)
        await h.engine.start()
        #expect(h.store.contents == .unreadable)
        try await h.waitForSleepers(1)

        h.detector.send(.active(gameA))
        try await eventually("errors are reported") {
            await h.status().actions.allSatisfy { $0.lastError != nil }
        }
        for delay in [Duration.seconds(1), .seconds(5), .seconds(30), .seconds(60)] {
            let attempts = h.store.attemptCount
            h.clock.advance(by: delay)
            try await eventually("another attempt") { h.store.attemptCount > attempts }
            try await h.waitForSleepers(1)
        }
        #expect(h.store.contents == .unreadable)
        for action in [h.quick, h.slow] {
            #expect(action.callNames == ["deactivate", "capture"])
        }

        h.store.setFailClears(false)
        h.clock.advance(by: .seconds(60))
        try await eventually("file removed") { h.store.contents == .none }
        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        #expect(h.quick.callNames == ["deactivate", "capture", "capture", "activate"])
        #expect(h.store.record?.game == gameB)
        await h.engine.shutdown()
    }

    /// A game that starts between two attempts does not have to go without.
    @Test func aNewGameDeletesAnUnreadableLeftoverThatIsFullyUndone() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        h.store.setFailClears(true)
        await h.engine.start()
        h.store.setFailClears(false)
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick, h.slow)
        #expect(h.store.record.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id])
        try await h.waitForSleepers(0)
        #expect(h.quick.callNames == ["deactivate", "capture", "activate"])
        await h.engine.shutdown()
    }

    @Test func shutdownTriesOnceMoreToDeleteAnUnreadableLeftover() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        h.store.setFailClears(true)
        await h.engine.start()
        h.store.setFailClears(false)
        await h.engine.shutdown()
        #expect(h.store.contents == .none)
        #expect(h.quick.callNames == ["deactivate"])
        #expect(h.slow.callNames == ["deactivate"])
        #expect(h.clock.sleeperCount == 0)
    }

    @Test func shutdownKeepsAnUnreadableLeftoverWhileAnUndoFails() async throws {
        let h = Harness(store: MemoryStore(.unreadable))
        h.quick.configure { $0.deactivateFailures = 100 }
        await h.engine.start()
        await h.engine.shutdown()
        #expect(h.store.contents == .unreadable)
    }

    @Test func aLeftoverOfOnlyUnknownActionsIsDeletedLaterIfNotAtOnce() async throws {
        let entry = ActionRecord(snapshot: original, appliedAt: Date(timeIntervalSince1970: 0))
        let h = Harness(store: MemoryStore(.record(SessionRecord(game: gameB, actions: [ActionID(rawValue: "retired"): entry]))))
        h.store.setFailClears(true)
        await h.engine.start()
        h.store.setFailClears(false)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(1))
        try await eventually("file removed") { h.store.contents == .none }
        #expect(h.quick.calls.isEmpty && h.slow.calls.isEmpty)
        await h.engine.shutdown()
    }

    // MARK: - Restore everything

    @Test func restoreEverythingUndoesAllAndHoldsUntilTheGameEnds() async throws {
        let h = Harness()
        try await h.startInGame()
        await h.engine.restoreEverything()
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .deactivate(ActionContext(game: gameA, trigger: .manualRestore), original))
        }
        #expect(h.store.contents == .none)
        #expect(await h.status().isHeldUntilNextGame)

        h.detector.send(.paused(gameA))
        h.detector.send(.active(gameA))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        await h.engine.setAutomationPaused(false)
        try await letOtherTasksRun()
        #expect(h.quick.count("activate") == 1)

        h.detector.send(.inactive)
        try await eventually("hold released") { await !h.status().isHeldUntilNextGame }
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick, h.slow)
        await h.engine.shutdown()
    }

    /// The held game may stay open in the background, so `.inactive` never comes.
    @Test func aDifferentGameEndsTheHoldOnceItIsActive() async throws {
        let h = Harness()
        try await h.startInGame(gameA)
        await h.engine.restoreEverything()

        h.detector.send(.paused(gameA))
        h.detector.send(.paused(gameB))
        try await eventually("game mode seen") { await h.status().gameMode == .paused(gameB) }
        #expect(await h.status().isHeldUntilNextGame, "it only counts once it is active")

        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        #expect(await h.status().isHeldUntilNextGame == false)
        #expect(h.quick.calls.last == .activate(ActionContext(game: gameB, trigger: .gameStarted)))
        #expect(h.store.record?.game == gameB)

        // Going back is a change of game like any other.
        h.detector.send(.active(gameA))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        #expect(await h.status(of: h.quick).isApplied)
        await h.engine.shutdown()
    }

    @Test(arguments: [
        (held: gameA, next: nil),
        (held: nil, next: gameB),
        // The same process under another name.
        (held: gameA, next: GameIdentity(bundleIdentifier: nil, name: "Renamed", processIdentifier: gameA.processIdentifier)),
    ] as [(held: GameIdentity?, next: GameIdentity?)])
    func theHoldStaysUnlessTheGameIsKnownToBeDifferent(held: GameIdentity?, next: GameIdentity?) async throws {
        let h = Harness()
        await h.engine.start()
        h.detector.send(.active(held))
        try await h.waitUntilApplied(h.quick, h.slow)
        await h.engine.restoreEverything()

        h.detector.send(.active(next))
        try await eventually("game mode seen") { await h.status().gameMode == .active(next) }
        try await letOtherTasksRun()
        #expect(await h.status().isHeldUntilNextGame)
        #expect(h.quick.count("activate") == 1)

        h.detector.send(.inactive)
        try await eventually("hold released") { await !h.status().isHeldUntilNextGame }
        await h.engine.shutdown()
    }

    @Test func restoringAgainHoldsForTheGameThatIsRunningThen() async throws {
        let h = Harness()
        try await h.startInGame(gameA)
        await h.engine.restoreEverything()
        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        await h.engine.restoreEverything()
        #expect(await h.status().isHeldUntilNextGame)
        h.detector.send(.paused(gameB))
        h.detector.send(.active(gameB))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameB) }
        try await letOtherTasksRun()
        #expect(h.quick.count("activate") == 2)
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick, h.slow)
        await h.engine.shutdown()
    }

    @Test func restoreEverythingPassesNilForActionsWithoutRecord() async throws {
        let h = Harness()
        await h.engine.start()
        await h.engine.restoreEverything()
        for action in [h.quick, h.slow] {
            #expect(action.calls == [.deactivate(ActionContext(game: nil, trigger: .manualRestore), nil)])
        }
        #expect(await h.status().isHeldUntilNextGame == false)
        await h.engine.shutdown()
    }

    @Test func restoreEverythingCancelsARunningActivate() async throws {
        let h = Harness()
        h.slow.configure { $0.activateGate = Gate() }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        try await eventually("slow is activating") { h.slow.callNames == ["capture", "activate"] }
        await h.engine.restoreEverything()
        #expect(h.slow.callNames == ["capture", "activate", "deactivate"])
        #expect(h.slow.calls.last == .deactivate(ActionContext(game: gameA, trigger: .manualRestore), original))
        #expect(h.store.contents == .none)
        await h.engine.shutdown()
    }

    // MARK: - Shutdown

    @Test func shutdownUndoesEverythingBeforeReturning() async throws {
        let h = Harness()
        try await h.startInGame()
        await h.engine.shutdown()
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .deactivate(ActionContext(game: gameA, trigger: .appTerminating), original))
            #expect(action.isIdle)
        }
        #expect(h.store.contents == .none)

        // Stops reacting.
        h.detector.send(.inactive)
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        #expect(h.quick.count("activate") == 1)
    }

    @Test func shutdownLeavesFailuresInTheRecordAndDoesNotRetry() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 100 }
        await h.engine.shutdown()
        #expect(h.store.record?.actions.keys.map(\.rawValue) == ["quick"])
        #expect(h.clock.sleeperCount == 0)
        #expect(h.quick.count("deactivate") == 1)
    }

    @Test func shutdownTriesAPendingRetryOnceMore() async throws {
        let h = Harness()
        try await h.startInGame()
        h.quick.configure { $0.deactivateFailures = 1 }
        h.detector.send(.inactive)
        try await h.waitForSleepers(1)
        await h.engine.shutdown()
        #expect(h.quick.count("deactivate") == 2)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .appTerminating), original))
        #expect(h.store.contents == .none)
        #expect(h.clock.sleeperCount == 0)
    }

    @Test func shutdownCancelsARunningActivate() async throws {
        let h = Harness()
        h.slow.configure { $0.activateGate = Gate() }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("slow is activating") { h.slow.callNames == ["capture", "activate"] }
        await h.engine.shutdown()
        #expect(h.slow.callNames == ["capture", "activate", "deactivate"])
        #expect(h.store.contents == .none)
    }

    // MARK: - Detector

    @Test func detectorEndingCountsAsInactive() async throws {
        let h = Harness()
        try await h.startInGame()
        h.detector.finish()
        try await h.waitUntilUndone(h.quick, h.slow)
        #expect(await h.status().gameMode == .inactive)
        #expect(h.quick.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        await h.engine.shutdown()
    }

    @Test func changingGamesKeepsActionsAndTheOriginalGame() async throws {
        let h = Harness()
        try await h.startInGame(gameA)
        h.detector.send(.active(gameB))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameB) }
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture", "activate"])
        #expect(h.store.record?.game == gameA)

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        #expect(h.slow.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        await h.engine.shutdown()
    }

    // MARK: - A game that is not named yet

    @Test func theShortcutGoesOffAtOnceWhileTheScriptsWaitForTheGame() async throws {
        let h = Harness(slowNeedsGame: true)
        await h.engine.start()
        h.detector.send(.active(nil))
        try await h.waitUntilApplied(h.quick)
        #expect(h.quick.calls == [.capture, .activate(ActionContext(game: nil, trigger: .gameStarted))])
        try await letOtherTasksRun()
        #expect(h.slow.calls.isEmpty)

        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.slow)
        #expect(h.slow.calls == [.capture, .activate(ActionContext(game: gameA, trigger: .gameStarted))])
        #expect(h.quick.callNames == ["capture", "activate"], "naming the game changes nothing for the shortcut")
        await h.engine.shutdown()
    }

    /// The reported bug: the scripts got the app that was in front a moment before the game.
    @Test func theScriptsAndTheRecordGetTheGameOnceItIsNamed() async throws {
        let h = Harness(slowNeedsGame: true)
        let recordAtActivate = Locked<SessionRecord?>(nil)
        h.slow.configure { behavior in
            behavior.onActivate = { [store = h.store] in recordAtActivate.value = store.record }
        }
        await h.engine.start()
        h.detector.send(.active(nil))
        try await h.waitUntilApplied(h.quick)
        #expect(h.store.record?.game == nil)

        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.slow)
        #expect(recordAtActivate.value?.game == gameA, "on disk before the scripts run")
        #expect(recordAtActivate.value.map { Set($0.actions.keys) } == [h.quick.id, h.slow.id])
        #expect(h.slow.calls.last == .activate(ActionContext(game: gameA, trigger: .gameStarted)))

        h.detector.send(.inactive)
        try await h.waitUntilUndone(h.quick, h.slow)
        for action in [h.quick, h.slow] {
            #expect(action.calls.last == .deactivate(ActionContext(game: gameA, trigger: .gameEnded), original))
        }
        await h.engine.shutdown()
    }

    @Test func aGameAlreadyInTheRecordIsNotReplaced() async throws {
        let h = Harness(slowNeedsGame: true) { $0.setAction(ActionID(rawValue: "slow"), enabled: false) }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.quick)
        h.detector.send(.active(nil))
        h.detector.send(.active(gameB))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameB) }
        await h.engine.setAction(h.slow.id, enabled: true)
        #expect(h.slow.callNames == ["capture", "activate"])
        #expect(h.store.record?.game == gameA)
        await h.engine.shutdown()
    }

    @Test(arguments: [GameModeState.paused(nil), .inactive])
    func aPauseOrAnOffBeforeTheGameIsNamedRunsNoScripts(next: GameModeState) async throws {
        let h = Harness(slowNeedsGame: true)
        await h.engine.start()
        h.detector.send(.active(nil))
        try await h.waitUntilApplied(h.quick)
        h.detector.send(next)
        try await h.waitUntilUndone(h.quick)
        #expect(h.store.contents == .none)
        if next != .inactive {
            try await h.waitForSleepers(1)
            h.clock.advance(by: .seconds(15))
            h.detector.send(.inactive)
        }
        try await letOtherTasksRun()
        #expect(h.slow.calls.isEmpty)
        await h.engine.shutdown()
    }

    /// The first look on a return from a pause may see another app, so the game is unknown for a moment.
    @Test func aReturnBeforeTheGameIsNamedAgainKeepsTheScriptsApplied() async throws {
        let h = Harness(slowNeedsGame: true)
        try await h.startInGame(gameA)
        h.detector.send(.paused(gameA))
        try await h.waitUntilUndone(h.quick)
        try await h.waitForSleepers(1)
        h.clock.advance(by: .seconds(10))
        h.detector.send(.active(nil))
        try await h.waitUntilApplied(h.quick)
        try await h.waitForSleepers(0)

        h.detector.send(.active(gameA))
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        h.clock.advance(by: .seconds(15))
        try await letOtherTasksRun()
        #expect(h.slow.calls == [.capture, .activate(ActionContext(game: gameA, trigger: .gameStarted))])
        #expect(await h.status(of: h.slow).isApplied)
        await h.engine.shutdown()
    }

    @Test func scriptsAlreadyRunningGoOnWhenTheGameIsNoLongerKnown() async throws {
        let h = Harness(slowNeedsGame: true)
        let gate = Gate()
        h.slow.configure { $0.activateGate = gate }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("slow is activating") { h.slow.callNames == ["capture", "activate"] }
        h.detector.send(.paused(gameA))
        h.detector.send(.active(nil))
        try await eventually("game mode seen") { await h.status().gameMode == .active(nil) }
        try await letOtherTasksRun()
        gate.open()
        try await h.waitUntilApplied(h.slow)
        #expect(h.slow.callNames == ["capture", "activate"])
        await h.engine.shutdown()
    }

    @Test func scriptsAreNotStartedOnceTheGameIsNoLongerKnown() async throws {
        let h = Harness(slowNeedsGame: true)
        let gate = Gate()
        h.slow.configure { $0.captureGate = gate }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await eventually("capture is running") { h.slow.callNames == ["capture"] }
        h.detector.send(.active(nil))
        try await eventually("game mode seen") { await h.status().gameMode == .active(nil) }
        gate.open()
        try await eventually("capture returned") { h.slow.isIdle }
        await h.settle()
        #expect(h.slow.callNames == ["capture"])
        #expect(h.store.record?.actions[h.slow.id] == nil)

        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.slow)
        #expect(h.slow.calls.last == .activate(ActionContext(game: gameA, trigger: .gameStarted)))
        await h.engine.shutdown()
    }

    /// The reported bug: after "Restore everything now", coming back to the game from a browser
    /// applied everything again, because the browser was taken for another game. The detector no
    /// longer names the browser; this checks that the engine keeps the hold until the game is named.
    @Test func aHoldOutlastsAReturnToTheGameBeforeItIsNamed() async throws {
        let h = Harness(slowNeedsGame: true)
        try await h.startInGame(gameA)
        await h.engine.restoreEverything()
        h.detector.send(.paused(gameA))
        h.detector.send(.active(nil))
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        #expect(await h.status().isHeldUntilNextGame)
        #expect(h.quick.count("activate") == 1)
        #expect(h.slow.count("activate") == 1)

        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        await h.engine.shutdown()
    }

    @Test func aHoldThatBeganBeforeTheGameWasNamedHoldsTheGameNamedNext() async throws {
        let h = Harness(slowNeedsGame: true)
        await h.engine.start()
        h.detector.send(.active(nil))
        try await h.waitUntilApplied(h.quick)
        await h.engine.restoreEverything()
        #expect(await h.status().isHeldUntilNextGame)

        h.detector.send(.active(gameA))
        h.detector.send(.paused(gameA))
        h.detector.send(.active(nil))
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        try await eventually("game mode seen") { await h.status().gameMode == .active(gameA) }
        #expect(await h.status().isHeldUntilNextGame)
        #expect(h.quick.count("activate") == 1)
        #expect(h.slow.callNames == ["deactivate"])

        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick, h.slow)
        #expect(await h.status().isHeldUntilNextGame == false)
        await h.engine.shutdown()
    }

    @Test func aFailedApplyIsNotTriedAgainWhenTheGameIsNamed() async throws {
        let h = Harness(slowNeedsGame: true)
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(nil))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        h.detector.send(.active(gameA))
        try await h.waitUntilApplied(h.slow)
        try await letOtherTasksRun()
        #expect(h.quick.callNames == ["capture", "activate", "deactivate"])
        #expect(await h.status(of: h.quick).lastError != nil)
        await h.engine.shutdown()
    }

    /// An unknown game between two known ones: only a different game is a new start.
    @Test func aFailedApplyIsTriedAgainForAnotherGameButNotForTheSameOne() async throws {
        let h = Harness(slowNeedsGame: true)
        h.quick.configure { $0.activateErrors = [FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        h.detector.send(.active(nil))
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        await h.settle()
        #expect(h.quick.count("activate") == 1)

        h.detector.send(.active(nil))
        h.detector.send(.active(gameB))
        try await h.waitUntilApplied(h.quick)
        #expect(h.quick.calls.last == .activate(ActionContext(game: gameB, trigger: .gameStarted)))
        await h.engine.shutdown()
    }

    @Test func aFailedApplyIsTriedAgainOnceAfterAPause() async throws {
        let h = Harness(slowNeedsGame: true)
        h.quick.configure { $0.activateErrors = [FakeError(), FakeError()] }
        await h.engine.start()
        h.detector.send(.active(gameA))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate"])
        h.detector.send(.paused(gameA))
        h.detector.send(.active(nil))
        try await h.waitForCalls(h.quick, ["capture", "activate", "deactivate", "capture", "activate", "deactivate"])
        h.detector.send(.active(gameA))
        try await letOtherTasksRun()
        await h.settle()
        #expect(h.quick.count("activate") == 2)
        await h.engine.shutdown()
    }

    // MARK: - Status

    @Test func statusUpdatesServeSeveralConsumers() async throws {
        let h = Harness()
        let first = await h.engine.statusUpdates()
        let second = await h.engine.statusUpdates()
        let initial = EngineStatus(actions: [
            ActionStatus(descriptor: h.quick.descriptor, isEnabled: true),
            ActionStatus(descriptor: h.slow.descriptor, isEnabled: true),
        ])
        await h.engine.start()
        h.detector.send(.active(gameA))
        for stream in [first, second] {
            var seen: [EngineStatus] = []
            for await status in stream {
                seen.append(status)
                if status.actions.allSatisfy(\.isApplied) { break }
            }
            #expect(seen.first == initial)
            #expect(seen.last?.gameMode == .active(gameA))
            #expect(zip(seen, seen.dropFirst()).allSatisfy { $0 != $1 }, "only changes are sent")
        }
        await h.engine.shutdown()
    }
}
