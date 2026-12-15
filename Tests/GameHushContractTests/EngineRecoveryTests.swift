import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// "Start" in docs/ARCHITECTURE.md: what the engine does with a session file left by a run
/// that did not finish restoring.
@Suite(.timeLimit(.minutes(1)))
struct EngineRecoveryTests {
    private static let appliedAt = Date(timeIntervalSince1970: 1_797_271_200)

    private static func leftover(_ ids: [ActionID], game: GameIdentity? = gameOne) -> SessionRecord {
        SessionRecord(
            game: game,
            actions: Dictionary(uniqueKeysWithValues: ids.map {
                ($0, ActionRecord(snapshot: ActionSnapshot(values: ["left by": "an earlier run", "id": $0.rawValue]), appliedAt: appliedAt))
            })
        )
    }

    @Test func aLeftoverRecordIsUndoneWithTheRecordedGameBeforeAnythingElse() async throws {
        let record = Self.leftover([.shortcut, .scripts])
        let h = EngineHarness(leftover: .record(record), gameMode: .active(gameTwo))
        // Keeps each undo in flight for a while, so an engine that already listens gets to act.
        for action in h.actions {
            action.configure { $0.yields = 200 }
        }
        try await h.start()

        let entries = try await h.waitFor("the leftovers undone and the new game applied") { entries in
            [ActionID.shortcut, .scripts].allSatisfy {
                entries.events.contains(.deactivateEnded($0, .succeeded)) && entries.isApplied($0)
            }
        }
        var recoveryEnds: [Int] = []
        for id in h.ids {
            let first = entries.deactivations(id).first
            #expect(first?.context == ActionContext(game: gameOne, trigger: .crashRecovery))
            #expect(first?.snapshot == record.actions[id]?.snapshot)
            if let end = entries.firstIndex(where: { $0.event == .deactivateEnded(id, .succeeded) }) {
                recoveryEnds.append(end)
            }
        }
        let firstCapture = entries.firstIndex { if case .captureBegan = $0.event { true } else { false } }
        #expect(recoveryEnds.count == 2)
        #expect(firstCapture.map { capture in recoveryEnds.allSatisfy { $0 < capture } } == true,
                "the new game was handled before the leftovers were undone")
        #expect(h.world.persisted?.game == gameTwo)
        h.expectSafetyRulesHeld()
    }

    @Test func aLeftoverRecordIsUndoneWhateverTheSettingsSay() async throws {
        let record = Self.leftover([.shortcut, .scripts])
        let h = EngineHarness(disabled: [.shortcut, .scripts], automationPaused: true, leftover: .record(record))
        try await h.start()

        // start() returns once the engine listens, and it listens only after the undo.
        for id in h.ids {
            #expect(h.world.entries.events.contains(.deactivateEnded(id, .succeeded)), "start() returned before undoing \(id)")
        }
        let entries = try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.lastWrite == .cleared
        }
        for id in h.ids {
            #expect(entries.deactivations(id).map(\.context) == [ActionContext(game: gameOne, trigger: .crashRecovery)])
            #expect(entries.deactivations(id).map(\.snapshot) == [record.actions[id]?.snapshot])
        }
        #expect(h.world.persisted == nil)
        h.expectSafetyRulesHeld()
    }

    /// From the doc comment of `start()` on the integration branch: a leftover that could not
    /// be undone does not hold it up, and is retried in the background.
    @Test func aLeftoverThatCannotBeUndoneDoesNotHoldUpStartAndIsRetried() async throws {
        let record = Self.leftover([.shortcut, .scripts])
        // Disabled, so that the new game has no reason to touch the scripts.
        let h = EngineHarness(disabled: [.scripts], leftover: .record(record))
        h.scripts.configure { $0.deactivateFailures = .max }
        try await h.start()

        #expect(h.world.entries.events.contains(.deactivateEnded(.scripts, .failed)), "start() returned before trying")
        h.send(.active(gameTwo))
        try await h.waitUntilApplied(.shortcut)
        #expect(h.world.persisted?.actions[.scripts]?.snapshot == record.actions[.scripts]?.snapshot, "the failed leftover left the record")

        try await h.waitForTimer()
        h.world.advanceToNextDeadline()
        var entries = try await h.waitFor("a retry") { $0.deactivations(.scripts).count >= 2 }
        #expect(entries.deactivations(.scripts).allSatisfy { $0.snapshot == record.actions[.scripts]?.snapshot })

        h.scripts.configure { $0.deactivateFailures = 0 }
        try await h.waitForTimer()
        h.world.advanceToNextDeadline()
        entries = try await h.waitFor("the leftover undone and removed from the record") {
            $0.isUndone(.scripts) && $0.recordOnDisk?.actions[.scripts] == nil
        }
        #expect(entries.isApplied(.shortcut))
        #expect(h.world.persisted?.actions[.shortcut]?.snapshot == h.shortcut.snapshot)
        h.expectSafetyRulesHeld()
    }

    @Test func aLeftoverRecordWithoutAGameIsUndoneWithANilGame() async throws {
        let record = Self.leftover([.shortcut], game: nil)
        let h = EngineHarness(leftover: .record(record))
        try await h.start()

        let entries = try await h.waitFor("undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.lastWrite == .cleared
        }
        #expect(entries.deactivations(.shortcut).map(\.context) == [ActionContext(game: nil, trigger: .crashRecovery)])
        h.expectSafetyRulesHeld()
    }

    @Test func anUnreadableRecordUndoesEveryActionWithANilSnapshot() async throws {
        let h = EngineHarness(disabled: [.scripts], leftover: .unreadable)
        try await h.start()

        let entries = try await h.waitFor("both undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.isUndone(.scripts) && $0.events.contains(.cleared)
        }
        for id in h.ids {
            #expect(entries.deactivations(id).map(\.snapshot) == [nil])
            #expect(entries.deactivations(id).map(\.context.trigger) == [.crashRecovery])
        }
        h.expectSafetyRulesHeld()
    }

    @Test func anUnreadableRecordIsKeptWhileAnUndoFails() async throws {
        let h = EngineHarness(leftover: .unreadable)
        h.scripts.configure { $0.deactivateFailures = .max }
        try await h.start()

        let entries = try await h.waitFor("the shortcut undone, the scripts failed") {
            $0.isUndone(.shortcut) && $0.events.contains(.deactivateEnded(.scripts, .failed))
        }
        #expect(!entries.events.contains(.cleared), "the file was deleted although an undo failed")
        // The mocks also flag a later deletion while the scripts are not undone.
        h.expectSafetyRulesHeld()
    }

    @Test func unknownActionsInTheRecordAreDropped() async throws {
        let record = Self.leftover([.shortcut, .retired])
        let h = EngineHarness(leftover: .record(record))
        try await h.start()

        try await h.waitFor("the shortcut undone and the file deleted") {
            $0.isUndone(.shortcut) && $0.lastWrite == .cleared
        }
        #expect(h.world.persisted == nil)
        h.expectSafetyRulesHeld()
    }

    @Test func aRecordOfOnlyUnknownActionsIsDeleted() async throws {
        let h = EngineHarness(leftover: .record(Self.leftover([.retired])))
        try await h.start()

        try await h.waitFor("the file deleted") { $0.lastWrite == .cleared }
        #expect(h.world.persisted == nil)
        h.expectSafetyRulesHeld()
    }
}
