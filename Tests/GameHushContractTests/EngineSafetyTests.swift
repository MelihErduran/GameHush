import GameHushCore
import GameHushEngine
import Testing

/// The safety rule and the concurrency rules. Besides the explicit expectations, every test ends
/// with `expectSafetyRulesHeld()`, which reports what the mocks caught as it happened:
/// `activate` without its snapshot on disk, overlapping calls to one action, and a record
/// removed from disk before its undo succeeded.
@Suite(.timeLimit(.minutes(1)))
struct EngineSafetyTests {
    @Test func theSnapshotIsOnDiskBeforeActivateRuns() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))

        let entries = try await h.waitUntilApplied(.shortcut, .scripts)
        for action in h.actions {
            let id = action.id
            let captured = entries.firstIndex { $0.event == .captureEnded(id, action.snapshot, .succeeded) }
            let saved = entries.firstIndex {
                if case .saved(let record) = $0.event { record.actions[id]?.snapshot == action.snapshot } else { false }
            }
            let activated = entries.firstIndex { if case .activateBegan(id, _) = $0.event { true } else { false } }
            #expect(captured != nil && saved != nil && activated != nil)
            if let captured, let saved, let activated {
                #expect(captured < saved && saved < activated, "\(id): capture \(captured), save \(saved), activate \(activated)")
            }
        }
        h.expectSafetyRulesHeld()
    }

    @Test func aFailedSaveMeansNoActivation() async throws {
        let h = EngineHarness()
        h.world.setSavesFail(true)
        try await h.start()
        h.send(.active(gameOne))

        try await h.waitFor("a failed save of each snapshot") { entries in
            [ActionID.shortcut, .scripts].allSatisfy { id in
                entries.events.contains {
                    if case .saveFailed(let record) = $0 { record.actions[id] != nil } else { false }
                }
            }
        }
        try await h.waitForStatus("Game Mode on, nothing applied") {
            $0.gameMode == .active(gameOne) && !$0.isApplied(.shortcut) && !$0.isApplied(.scripts)
        }

        // Once saving works again, the next game is applied normally.
        h.note("disk works")
        h.world.setSavesFail(false)
        h.send(.inactive)
        h.send(.active(gameOne))
        let entries = try await h.waitFor("both applied after the disk recovered") { entries in
            let after = entries.after("disk works")
            return [ActionID.shortcut, .scripts].allSatisfy {
                after.events.contains(.activateEnded($0, .succeeded)) && entries.isApplied($0)
            }
        }
        for id in h.ids {
            #expect(entries.before("disk works").activations(id).isEmpty, "\(id) was activated without a saved snapshot")
        }
        h.expectSafetyRulesHeld()
    }

    @Test func aFailedCaptureMeansNoActivation() async throws {
        let h = EngineHarness()
        h.shortcut.configure { $0.captureFails = true }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitFor("the scripts applied, the shortcut's capture failed") {
            $0.isApplied(.scripts) && $0.events.contains(.captureEnded(.shortcut, nil, .failed))
        }
        h.send(.inactive)

        let entries = try await h.waitFor("the scripts undone and the file deleted") {
            $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        #expect(entries.activations(.shortcut).isEmpty)
        #expect(entries.savedRecords.allSatisfy { $0.actions[.shortcut] == nil })
        h.expectSafetyRulesHeld()
    }

    @Test func aFailedActivateIsUndoneWithItsSnapshotReportedAndNotRetriedUntilTheNextGame() async throws {
        let h = EngineHarness()
        h.shortcut.configure { $0.activateFailures = 1 }
        try await h.start()
        h.send(.active(gameOne))

        var entries = try await h.waitFor("the failed activate undone and removed from the record") {
            $0.events.contains(.activateEnded(.shortcut, .failed)) && $0.isUndone(.shortcut)
                && $0.isApplied(.scripts) && $0.recordOnDisk?.actions[.shortcut] == nil
        }
        #expect(entries.deactivations(.shortcut).map(\.snapshot) == [h.shortcut.snapshot])
        #expect(entries.recordOnDisk?.actions[.scripts]?.snapshot == h.scripts.snapshot)
        try await h.statuses.wait(for: "the error reported") { statuses in
            statuses.contains { $0.action(.shortcut)?.lastError != nil }
        }
        try await h.waitForStatus("the shortcut not applied") {
            $0.gameMode == .active(gameOne) && !$0.isApplied(.shortcut) && $0.isApplied(.scripts)
        }

        h.note("next game")
        h.send(.inactive)
        h.send(.active(gameTwo))

        entries = try await h.waitFor("the shortcut applied in the next game") {
            $0.after("next game").events.contains(.activateEnded(.shortcut, .succeeded)) && $0.isApplied(.shortcut)
        }
        #expect(entries.before("next game").activations(.shortcut).count == 1, "retried before the next .active")
        try await h.waitForStatus("the error cleared by the success") {
            $0.isApplied(.shortcut) && $0.action(.shortcut)?.lastError == nil
        }
        h.expectSafetyRulesHeld()
    }

    @Test func anActivateThatIsNoLongerWantedIsCancelledAndThenUndone() async throws {
        let h = EngineHarness()
        h.shortcut.configure { $0.holdActivate = .respondingToCancellation }
        defer { h.releaseAll() }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitFor("activate running") { $0.activations(.shortcut).count == 1 }

        h.send(.paused(gameOne))

        let entries = try await h.waitFor("the activate cancelled, then undone and removed from the record") {
            $0.events.contains(.activateEnded(.shortcut, .cancelled)) && $0.isUndone(.shortcut)
                && $0.recordOnDisk?.actions[.shortcut] == nil
        }
        #expect(entries.deactivations(.shortcut).map(\.snapshot) == [h.shortcut.snapshot])
        h.expectSafetyRulesHeld()
    }

    @Test func anUndoNeverOverlapsAnActivateThatIgnoresCancellation() async throws {
        let h = EngineHarness(actions: EngineHarness.standardActions + [(.witness, .undoImmediately)])
        h.shortcut.configure { $0.holdActivate = .ignoringCancellation }
        defer { h.releaseAll() }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitFor("the shortcut's activate running, the witness applied") {
            $0.activations(.shortcut).count == 1 && $0.isApplied(.witness)
        }

        h.send(.paused(gameOne))
        // The witness is undone on the same pause, so the engine has acted on it.
        try await h.waitUntilUndone(.witness)
        #expect(h.world.entries.deactivations(.shortcut).isEmpty, "deactivate started while activate was running")

        h.shortcut.activateGate.open()

        let entries = try await h.waitFor("the shortcut undone and removed from the record") {
            $0.isUndone(.shortcut) && $0.recordOnDisk?.actions[.shortcut] == nil
        }
        #expect(entries.deactivations(.shortcut).last?.snapshot == h.shortcut.snapshot)
        h.expectSafetyRulesHeld()
    }

    @Test func aFailedUndoKeepsTheRecordAndIsRetriedOnSchedule() async throws {
        let h = EngineHarness()
        h.shortcut.configure { $0.deactivateFailures = 5 }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.note("end")
        h.send(.inactive)

        try await h.waitFor("the first undo failed, the scripts undone") {
            $0.events.contains(.deactivateEnded(.shortcut, .failed)) && $0.isUndone(.scripts)
        }
        #expect(h.world.persisted?.actions[.shortcut]?.snapshot == h.shortcut.snapshot, "the record was not kept")
        try await h.waitForStatus("the error reported") { $0.action(.shortcut)?.lastError != nil }

        // Step the clock from timer to timer and note when each retry happens.
        for attempt in 2...6 {
            try await h.waitForTimer()
            #expect(h.world.persisted?.actions[.shortcut] != nil, "the record was removed after a failed undo")
            h.world.advanceToNextDeadline()
            try await h.waitFor("undo attempt \(attempt)") {
                $0.after("end").deactivations(.shortcut).count >= attempt
            }
        }

        let entries = try await h.waitFor("the shortcut undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.lastWrite == .cleared
        }
        let times = entries.after("end").compactMap { entry -> Duration? in
            if case .deactivateBegan(.shortcut, _, _) = entry.event { entry.time } else { nil }
        }
        let intervals = zip(times.dropFirst(), times).map { $0 - $1 }
        // "Retry after 1, 5 and 30 seconds and then every 60 seconds" reads either as delays
        // between attempts or as times since the first failure. Both are accepted.
        let betweenAttempts: [Duration] = [.seconds(1), .seconds(5), .seconds(30), .seconds(60), .seconds(60)]
        let sinceFirstFailure: [Duration] = [.seconds(1), .seconds(4), .seconds(25), .seconds(60), .seconds(60)]
        #expect(intervals == betweenAttempts || intervals == sinceFirstFailure, "retried after \(intervals)")
        #expect(entries.deactivations(.shortcut).allSatisfy { $0.snapshot == h.shortcut.snapshot })
        try await h.waitForStatus("the error cleared by the success") {
            !$0.isApplied(.shortcut) && $0.action(.shortcut)?.lastError == nil
        }
        h.expectSafetyRulesHeld()
    }

    @Test func aSlowActionDoesNotDelayAnother() async throws {
        let h = EngineHarness()
        h.scripts.configure { $0.holdActivate = .ignoringCancellation }
        defer { h.releaseAll() }
        try await h.start()
        h.send(.active(gameOne))

        try await h.waitFor("the shortcut applied while the scripts are still starting") {
            $0.isApplied(.shortcut) && $0.inFlight(.scripts) == 1 && $0.activations(.scripts).count == 1
        }
        h.scripts.activateGate.open()
        try await h.waitUntilApplied(.shortcut, .scripts)

        h.scripts.configure { $0.holdDeactivate = .ignoringCancellation }
        h.send(.inactive)

        try await h.waitFor("the shortcut undone while the scripts are still stopping") {
            $0.isUndone(.shortcut) && $0.inFlight(.scripts) == 1 && $0.deactivations(.scripts).count == 1
        }
        h.scripts.deactivateGate.open()
        try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        h.expectSafetyRulesHeld()
    }

    @Test func callsToOneActionNeverOverlapAndTheLastGameModeWins() async throws {
        let h = EngineHarness()
        for action in h.actions {
            action.configure { $0.yields = 25 }
        }
        try await h.start()

        // Each burst ends in a state that occurs nowhere else in it, so a status showing that
        // state means the engine has seen the whole burst.
        for _ in 0..<20 {
            h.send(.active(gameOne))
            h.send(.paused(gameOne))
        }
        h.send(.inactive)
        h.send(.active(gameTwo))
        try await h.waitForStatus("the end of the first burst") { $0.gameMode == .active(gameTwo) }
        try await h.waitFor("both applied") { $0.isApplied(.shortcut) && $0.isApplied(.scripts) }
        #expect(h.world.persisted?.actions[.shortcut]?.snapshot == h.shortcut.snapshot)
        #expect(h.world.persisted?.actions[.scripts]?.snapshot == h.scripts.snapshot)

        for _ in 0..<20 {
            h.send(.paused(gameTwo))
            h.send(.active(gameTwo))
        }
        h.send(.inactive)
        try await h.waitForStatus("the end of the second burst") { $0.gameMode == .inactive }
        try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        #expect(h.world.persisted == nil)
        h.expectSafetyRulesHeld()
    }

    @Test func callsToOneActionNeverOverlapAndTheLastSettingWins() async throws {
        let h = EngineHarness()
        for action in h.actions {
            action.configure { $0.yields = 25 }
        }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        for _ in 0..<15 {
            await h.engine.setAction(.scripts, enabled: false)
            await h.engine.setAutomationPaused(true)
            await h.engine.setAction(.scripts, enabled: true)
            await h.engine.setAutomationPaused(false)
        }
        await h.engine.setAction(.scripts, enabled: false)

        try await h.waitFor("only the shortcut applied and recorded") {
            $0.isApplied(.shortcut) && $0.isUndone(.scripts)
                && $0.recordOnDisk.map { Set($0.actions.keys) } == [.shortcut]
        }
        #expect(!h.settings.isActionEnabled(.scripts))
        #expect(!h.settings.isAutomationPaused())
        try await h.waitForStatus("only the shortcut applied") {
            $0.isApplied(.shortcut) && !$0.isApplied(.scripts) && $0.action(.scripts)?.isEnabled == false
                && !$0.isAutomationPaused
        }
        h.expectSafetyRulesHeld()
    }
}
