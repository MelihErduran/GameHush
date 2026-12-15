import GameHushCore
import GameHushEngine
import Testing

/// The rules under "Engine behavior" in docs/ARCHITECTURE.md, other than safety and recovery.
/// Nothing here waits for real time: the clock is manual and every wait ends on a recorded event.
@Suite(.timeLimit(.minutes(1)))
struct EngineBehaviorTests {
    // MARK: Game Mode on and off

    @Test func appliesEveryEnabledActionWhenGameModeTurnsOn() async throws {
        let h = EngineHarness()
        try await h.start()

        h.send(.active(gameOne))

        let entries = try await h.waitUntilApplied(.shortcut, .scripts)
        for action in h.actions {
            let id = action.id
            #expect(
                entries.calls(id) == [
                    .captureBegan(id),
                    .captureEnded(id, action.snapshot, .succeeded),
                    .activateBegan(id, ActionContext(game: gameOne, trigger: .gameStarted)),
                    .activateEnded(id, .succeeded),
                ]
            )
            #expect(h.world.persisted?.actions[id]?.snapshot == action.snapshot)
        }
        #expect(h.world.persisted?.game == gameOne)
        try await h.waitForStatus("Game Mode on, both applied") {
            $0.gameMode == .active(gameOne) && $0.isApplied(.shortcut) && $0.isApplied(.scripts)
        }
        h.expectSafetyRulesHeld()
    }

    @Test func undoesEveryActionAndDeletesTheRecordWhenGameModeTurnsOff() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        h.send(.inactive)

        let entries = try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        for action in h.actions {
            let undos = entries.deactivations(action.id)
            #expect(undos.map(\.context.trigger) == [.gameEnded])
            #expect(undos.map(\.snapshot) == [action.snapshot])
        }
        #expect(h.world.persisted == nil)
        try await h.waitForStatus("Game Mode off, nothing applied") {
            $0.gameMode == .inactive && !$0.isApplied(.shortcut) && !$0.isApplied(.scripts)
        }
        h.expectSafetyRulesHeld()
    }

    // MARK: Pauses and the grace period

    @Test func aPauseUndoesUndoImmediatelyActionsAndKeepsTheOthers() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        h.send(.paused(gameOne))

        let entries = try await h.waitFor("the shortcut undone and removed from the record") {
            $0.isUndone(.shortcut) && $0.recordOnDisk?.actions[.shortcut] == nil
        }
        let undos = entries.deactivations(.shortcut)
        #expect(undos.map(\.context.trigger) == [.gamePaused])
        #expect(undos.map(\.snapshot) == [h.shortcut.snapshot])
        #expect(entries.deactivations(.scripts).isEmpty)
        #expect(h.world.persisted?.actions[.scripts]?.snapshot == h.scripts.snapshot)
        try await h.waitForStatus("paused, only the scripts applied") {
            $0.gameMode == .paused(gameOne) && !$0.isApplied(.shortcut) && $0.isApplied(.scripts)
        }
        h.expectSafetyRulesHeld()
    }

    @Test func returningFromAPauseReappliesWhatThePauseUndid() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)

        h.note("resume")
        h.send(.active(gameOne))

        let entries = try await h.waitFor("the shortcut applied again") {
            $0.after("resume").events.contains(.activateEnded(.shortcut, .succeeded)) && $0.isApplied(.shortcut)
        }
        #expect(entries.activations(.shortcut).count == 2)
        #expect(entries.activations(.scripts).count == 1)
        #expect(entries.deactivations(.scripts).isEmpty)
        #expect(h.world.persisted?.actions[.shortcut]?.snapshot == h.shortcut.snapshot)
        #expect(h.world.persisted?.actions[.scripts]?.snapshot == h.scripts.snapshot)
        h.expectSafetyRulesHeld()
    }

    @Test func aGracePeriodActionIsUndoneExactlyWhenThePauseOutlastsTheGracePeriod() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)
        try await h.waitForTimer()

        h.world.advance(by: gracePeriod - .milliseconds(1))

        // Nothing can have reacted yet: the only timer is not due.
        #expect(h.world.entries.deactivations(.scripts).isEmpty, "undone before the grace period ran out")
        #expect(!h.world.pendingDeadlines.isEmpty, "no timer left for the rest of the grace period")

        h.world.advance(by: .milliseconds(1))

        let entries = try await h.waitFor("the scripts undone and the file deleted") {
            $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        let undos = entries.deactivations(.scripts)
        #expect(undos.map(\.context.trigger) == [.gamePaused])
        #expect(undos.map(\.snapshot) == [h.scripts.snapshot])
        let undoneAt = entries.first { if case .deactivateBegan(.scripts, _, _) = $0.event { true } else { false } }?.time
        #expect(undoneAt.map { $0 >= gracePeriod } == true, "undone at \(String(describing: undoneAt))")
        try await h.waitForStatus("still paused, nothing applied") {
            $0.gameMode == .paused(gameOne) && !$0.isApplied(.scripts) && !$0.isApplied(.shortcut)
        }
        h.expectSafetyRulesHeld()
    }

    @Test func returningJustBeforeTheGracePeriodEndsKeepsTheActionApplied() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)
        try await h.waitForTimer()
        h.world.advance(by: gracePeriod - .milliseconds(1))

        h.note("resume")
        h.send(.active(gameOne))
        try await h.waitFor("the shortcut applied again") {
            $0.after("resume").events.contains(.activateEnded(.shortcut, .succeeded))
        }
        try await h.waitForStatus("Game Mode on again") { $0.gameMode == .active(gameOne) }
        // Far past the end of the cancelled grace period.
        h.world.advance(by: .seconds(60))
        h.note("end")
        h.send(.inactive)

        let entries = try await h.waitFor("the scripts undone when the game ended") {
            $0.after("end").events.contains(.deactivateEnded(.scripts, .succeeded))
        }
        #expect(entries.activations(.scripts).count == 1)
        #expect(entries.deactivations(.scripts).map(\.context.trigger) == [.gameEnded])
        h.expectSafetyRulesHeld()
    }

    @Test func gameModeTurningOffEndsTheGracePeriodAtOnce() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)

        h.send(.inactive)

        let entries = try await h.waitFor("the scripts undone and the file deleted") {
            $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        #expect(entries.deactivations(.scripts).map(\.context.trigger) == [.gameEnded])
        #expect(entries.deactivations(.scripts).map(\.snapshot) == [h.scripts.snapshot])
        #expect(h.world.now == .zero, "the clock never moved")
        h.expectSafetyRulesHeld()
    }

    @Test func aPauseNeverAppliesAnythingNew() async throws {
        let h = EngineHarness(disabled: [.scripts])
        try await h.start()

        // The game starts in a window, then the user enables an action while it is still paused.
        h.send(.paused(gameOne))
        try await h.waitForStatus("paused") { $0.gameMode == .paused(gameOne) }
        await h.engine.setAction(.scripts, enabled: true)
        try await h.waitForStatus("paused with the scripts enabled") {
            $0.gameMode == .paused(gameOne) && $0.action(.scripts)?.isEnabled == true
        }

        h.note("full screen")
        h.send(.active(gameOne))

        let entries = try await h.waitUntilApplied(.shortcut, .scripts)
        #expect(entries.before("full screen").filter { $0.event.actionID != nil }.isEmpty, "called during the pause")
        h.expectSafetyRulesHeld()
    }

    @Test func togglingActionsDuringAPauseUndoesButNeverApplies() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)

        await h.engine.setAction(.scripts, enabled: false)
        var entries = try await h.waitUntilUndone(.scripts)
        #expect(entries.deactivations(.scripts).map(\.context.trigger) == [.actionToggled])
        #expect(h.world.now == .zero, "waited for the grace period although the user turned it off")

        await h.engine.setAction(.scripts, enabled: true)
        await h.engine.setAction(.shortcut, enabled: false)
        await h.engine.setAction(.shortcut, enabled: true)
        try await h.waitForStatus("paused with both enabled") {
            $0.gameMode == .paused(gameOne) && $0.actions.allSatisfy(\.isEnabled)
        }
        h.note("resume")
        h.send(.active(gameOne))

        entries = try await h.waitUntilApplied(.shortcut, .scripts)
        let duringPause = entries.before("resume")
        #expect(duringPause.activations(.shortcut).count == 1, "applied during the pause")
        #expect(duringPause.activations(.scripts).count == 1, "applied during the pause")
        h.expectSafetyRulesHeld()
    }

    // MARK: Settings mid-game

    @Test func turningAnActionOffMidGameUndoesItAtOnce() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        await h.engine.setAction(.scripts, enabled: false)

        let entries = try await h.waitFor("the scripts undone and removed from the record") {
            $0.isUndone(.scripts) && $0.recordOnDisk?.actions[.scripts] == nil
        }
        #expect(entries.deactivations(.scripts).map(\.context.trigger) == [.actionToggled])
        #expect(entries.deactivations(.scripts).map(\.snapshot) == [h.scripts.snapshot])
        #expect(entries.isApplied(.shortcut))
        #expect(entries.recordOnDisk?.actions[.shortcut] != nil)
        #expect(!h.settings.isActionEnabled(.scripts), "the choice was not saved")
        try await h.waitForStatus("scripts off, shortcut still applied") {
            $0.action(.scripts)?.isEnabled == false && !$0.isApplied(.scripts) && $0.isApplied(.shortcut)
        }
        h.expectSafetyRulesHeld()
    }

    @Test func turningAnActionOnMidGameAppliesIt() async throws {
        let h = EngineHarness(disabled: [.scripts])
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut)
        try await h.waitForStatus("shortcut applied, scripts disabled") {
            $0.isApplied(.shortcut) && $0.action(.scripts)?.isEnabled == false
        }

        h.note("enable")
        await h.engine.setAction(.scripts, enabled: true)

        let entries = try await h.waitUntilApplied(.scripts)
        #expect(entries.before("enable").calls(.scripts).isEmpty, "a disabled action was touched")
        #expect(entries.activations(.scripts) == [ActionContext(game: gameOne, trigger: .actionToggled)])
        #expect(h.settings.isActionEnabled(.scripts), "the choice was not saved")
        try await h.waitForStatus("both applied") { $0.isApplied(.scripts) && $0.action(.scripts)?.isEnabled == true }
        h.expectSafetyRulesHeld()
    }

    @Test func pausingAutomationUndoesEverythingAndResumingReappliesIt() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        await h.engine.setAutomationPaused(true)

        var entries = try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        for id in h.ids {
            #expect(entries.deactivations(id).map(\.context.trigger) == [.automationToggled])
        }
        #expect(h.settings.isAutomationPaused(), "the choice was not saved")
        try await h.waitForStatus("automation paused, nothing applied") {
            $0.isAutomationPaused && !$0.isApplied(.shortcut) && !$0.isApplied(.scripts)
        }

        h.note("resume")
        await h.engine.setAutomationPaused(false)

        entries = try await h.waitUntilApplied(.shortcut, .scripts)
        for id in h.ids {
            #expect(entries.after("resume").activations(id).map(\.trigger) == [.automationToggled])
            #expect(entries.after("resume").activations(id).map(\.game) == [gameOne])
        }
        #expect(!h.settings.isAutomationPaused())
        try await h.waitForStatus("automation on, both applied") {
            !$0.isAutomationPaused && $0.isApplied(.shortcut) && $0.isApplied(.scripts)
        }
        h.expectSafetyRulesHeld()
    }

    @Test func automationPausedAtLaunchAppliesNothing() async throws {
        let h = EngineHarness(automationPaused: true, gameMode: .active(gameOne))
        try await h.start()
        try await h.waitForStatus("Game Mode on, automation paused") {
            $0.gameMode == .active(gameOne) && $0.isAutomationPaused
        }

        h.note("resume")
        await h.engine.setAutomationPaused(false)

        let entries = try await h.waitUntilApplied(.shortcut, .scripts)
        #expect(entries.before("resume").filter { $0.event.actionID != nil }.isEmpty, "called while automation was paused")
        h.expectSafetyRulesHeld()
    }

    @Test func aDisabledActionIsNeverApplied() async throws {
        let h = EngineHarness(disabled: [.scripts])
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut)
        h.send(.inactive)

        let entries = try await h.waitFor("the shortcut undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.lastWrite == .cleared
        }
        #expect(entries.captures(.scripts) == 0)
        #expect(entries.activations(.scripts).isEmpty)
        #expect(entries.savedRecords.allSatisfy { $0.actions[.scripts] == nil })
        h.expectSafetyRulesHeld()
    }

    @Test func aNilSnapshotMeansNothingIsRecordedAppliedOrUndone() async throws {
        let h = EngineHarness()
        h.shortcut.configure { $0.snapshot = nil }
        try await h.start()
        h.send(.active(gameOne))

        var entries = try await h.waitFor("the scripts applied and the shortcut captured") {
            $0.isApplied(.scripts) && $0.events.contains(.captureEnded(.shortcut, nil, .succeeded))
        }
        #expect(entries.activations(.shortcut).isEmpty)
        try await h.waitForStatus("only the scripts applied") {
            $0.gameMode == .active(gameOne) && $0.isApplied(.scripts) && !$0.isApplied(.shortcut)
        }
        h.send(.inactive)

        entries = try await h.waitFor("the scripts undone and the file deleted") {
            $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        #expect(entries.calls(.shortcut) == [.captureBegan(.shortcut), .captureEnded(.shortcut, nil, .succeeded)])
        #expect(entries.savedRecords.allSatisfy { $0.actions[.shortcut] == nil })
        h.expectSafetyRulesHeld()
    }

    // MARK: Restore everything

    @Test func restoreEverythingUndoesEveryActionAndHoldsUntilTheGameEnds() async throws {
        let h = EngineHarness(actions: EngineHarness.standardActions + [(.witness, .undoImmediately)], disabled: [.witness])
        h.scripts.configure { $0.snapshot = nil }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitFor("the shortcut applied, the scripts captured") {
            $0.isApplied(.shortcut) && $0.events.contains(.captureEnded(.scripts, nil, .succeeded))
        }

        h.note("restore")
        let engine = h.engine
        try await within(failureLimit, "restoreEverything() to return") { await engine.restoreEverything() }

        var entries = try await h.waitFor("every action undone and the file deleted") { entries in
            let after = entries.after("restore")
            return [ActionID.shortcut, .scripts, .witness].allSatisfy {
                after.events.contains(.deactivateEnded($0, .succeeded))
            } && entries.lastWrite == .cleared
        }
        let restore = entries.after("restore")
        #expect(restore.deactivations(.shortcut).map(\.snapshot) == [h.shortcut.snapshot])
        #expect(restore.deactivations(.scripts).map(\.snapshot) == [nil])
        #expect(restore.deactivations(.witness).map(\.snapshot) == [nil], "a disabled action was not restored")
        for id in h.ids {
            #expect(restore.deactivations(id).map(\.context.trigger) == [.manualRestore])
        }
        try await h.waitForStatus("held, nothing applied") {
            $0.isHeldUntilNextGame && $0.actions.allSatisfy { !$0.isApplied }
        }

        // Nothing comes back during this game, whatever happens.
        h.scripts.configure { $0.snapshot = MockAction.defaultSnapshot(for: .scripts) }
        h.send(.paused(gameOne))
        h.send(.active(gameOne))
        await h.engine.setAction(.witness, enabled: true)
        await h.engine.setAutomationPaused(true)
        await h.engine.setAutomationPaused(false)
        try await h.waitForStatus("still held after the changes") {
            $0.gameMode == .active(gameOne) && $0.isHeldUntilNextGame && !$0.isAutomationPaused
                && $0.action(.witness)?.isEnabled == true
        }
        h.note("game over")
        h.send(.inactive)
        try await h.waitForStatus("no longer held") { $0.gameMode == .inactive && !$0.isHeldUntilNextGame }

        h.note("next game")
        h.send(.active(gameTwo))
        entries = try await h.waitUntilApplied(.shortcut, .scripts, .witness)
        let held = entries.after("restore").before("next game")
        #expect(held.filter { if case .activateBegan = $0.event { true } else { false } }.isEmpty, "applied while held")
        h.expectSafetyRulesHeld()
    }

    @Test func restoreEverythingWithoutAGameUndoesEverythingAndDoesNotHold() async throws {
        let h = EngineHarness()
        try await h.start()
        try await h.waitForStatus("Game Mode off") { $0.gameMode == .inactive }

        let engine = h.engine
        try await within(failureLimit, "restoreEverything() to return") { await engine.restoreEverything() }

        var entries = try await h.waitUntilUndone(.shortcut, .scripts)
        for id in h.ids {
            #expect(entries.deactivations(id).map(\.context.trigger) == [.manualRestore])
            #expect(entries.deactivations(id).map(\.snapshot) == [nil])
        }

        h.note("game")
        h.send(.active(gameOne))
        entries = try await h.waitUntilApplied(.shortcut, .scripts)
        #expect(entries.after("game").activations(.shortcut).count == 1)
        try await h.waitForStatus("not held, both applied") {
            !$0.isHeldUntilNextGame && $0.isApplied(.shortcut) && $0.isApplied(.scripts)
        }
        h.expectSafetyRulesHeld()
    }

    /// `.paused` means a game is still running, so "Restore everything" holds then too.
    @Test func restoreEverythingDuringAPauseHoldsUntilTheGameEnds() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)
        h.send(.paused(gameOne))
        try await h.waitUntilUndone(.shortcut)

        h.note("restore")
        let engine = h.engine
        try await within(failureLimit, "restoreEverything() to return") { await engine.restoreEverything() }
        try await h.waitFor("the scripts undone and the file deleted") {
            $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        try await h.waitForStatus("held") { $0.isHeldUntilNextGame }

        h.note("back")
        h.send(.active(gameOne))
        try await h.waitForStatus("Game Mode on, still held") { $0.gameMode == .active(gameOne) && $0.isHeldUntilNextGame }
        h.note("end")
        h.send(.inactive)
        try await h.waitForStatus("released") { $0.gameMode == .inactive && !$0.isHeldUntilNextGame }

        let held = h.world.entries.after("restore")
        #expect(held.filter { if case .activateBegan = $0.event { true } else { false } }.isEmpty, "applied while held")
        h.expectSafetyRulesHeld()
    }

    // MARK: Shutdown

    @Test func shutdownUndoesEverythingBeforeItReturns() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        let engine = h.engine
        try await within(failureLimit, "shutdown() to return") { await engine.shutdown() }

        let entries = h.world.entries
        for action in h.actions {
            #expect(entries.isUndone(action.id))
            #expect(entries.deactivations(action.id).map(\.context.trigger) == [.appTerminating])
            #expect(entries.deactivations(action.id).map(\.snapshot) == [action.snapshot])
        }
        #expect(h.world.persisted == nil)
        #expect(entries.lastWrite == .cleared)
        // "Stop listening" is not checked: nothing happening has no event to wait for.
        h.expectSafetyRulesHeld()
    }

    @Test func shutdownReturnsAndKeepsWhatFailedInTheRecord() async throws {
        let h = EngineHarness()
        h.scripts.configure { $0.deactivateFailures = .max }
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        let engine = h.engine
        try await within(failureLimit, "shutdown() to return although an undo fails") { await engine.shutdown() }

        let entries = h.world.entries
        #expect(entries.isUndone(.shortcut))
        #expect(entries.events.contains(.deactivateEnded(.scripts, .failed)))
        #expect(h.world.persisted?.actions[.scripts]?.snapshot == h.scripts.snapshot, "the failed one left the record")
        #expect(h.world.persisted?.actions[.shortcut] == nil, "the restored one is still in the record")
        #expect(h.world.persisted?.game == gameOne)
        h.expectSafetyRulesHeld()
    }

    // MARK: Change of game

    @Test func goingStraightToAnotherGameKeepsActionsAndTheOriginalGame() async throws {
        let h = EngineHarness()
        try await h.start()
        h.send(.active(gameOne))
        try await h.waitUntilApplied(.shortcut, .scripts)

        h.send(.active(gameTwo))
        try await h.waitForStatus("the second game") { $0.gameMode == .active(gameTwo) }
        h.note("end")
        h.send(.inactive)

        let entries = try await h.waitUntilUndone(.shortcut, .scripts)
        for id in h.ids {
            #expect(entries.before("end").deactivations(id).isEmpty, "undone on the change of game")
            #expect(entries.activations(id).count == 1, "applied again on the change of game")
            #expect(entries.deactivations(id).count == 1)
        }
        #expect(!entries.savedRecords.isEmpty)
        #expect(entries.savedRecords.allSatisfy { $0.game == gameOne }, "the record lost the original game")
        h.expectSafetyRulesHeld()
    }

    // MARK: Status

    @Test func statusStartsWithTheCurrentStateInMenuOrder() async throws {
        let h = EngineHarness(
            actions: [(.scripts, .undoAfterGracePeriod), (.shortcut, .undoImmediately)],
            disabled: [.scripts],
            automationPaused: true
        )
        try await h.start()

        let late = Waitable<EngineStatus>()
        h.subscribe(late)
        let first = try await late.wait(for: "a status right away") { !$0.isEmpty }[0]

        #expect(first.actions.map(\.descriptor) == h.actions.map(\.descriptor))
        #expect(first.actions.map(\.isEnabled) == [false, true])
        #expect(first.actions.allSatisfy { !$0.isApplied && $0.lastError == nil })
        #expect(first.isAutomationPaused)
        #expect(first.gameMode == .inactive)
        #expect(!first.isHeldUntilNextGame)
    }

    @Test func statusChangesReachEveryConsumer() async throws {
        let h = EngineHarness()
        try await h.start()
        let second = Waitable<EngineStatus>()
        h.subscribe(second)

        h.send(.active(gameOne))

        for log in [h.statuses, second] {
            try await log.wait(for: "Game Mode on, both applied") { statuses in
                guard let last = statuses.last else { return false }
                return last.gameMode == .active(gameOne) && last.isApplied(.shortcut) && last.isApplied(.scripts)
            }
        }
    }
}
