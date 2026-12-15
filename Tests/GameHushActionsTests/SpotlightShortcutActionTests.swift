import Foundation
import GameHushCore
import Testing

@testable import GameHushActions

@Suite struct SpotlightShortcutActionTests {
    private let log = EventLog()
    private let context = ActionContext(game: nil, trigger: .gameStarted)

    private func makeAction(
        hotKeys: FakeHotKeys,
        crashGuard: FakeCrashGuard? = nil
    ) -> SpotlightShortcutAction {
        SpotlightShortcutAction(crashGuard: crashGuard ?? FakeCrashGuard(log: log), hotKeys: hotKeys)
    }

    // MARK: captureState

    @Test(arguments: [(nil, "missing"), (true, "true"), (false, "false")] as [(Bool?, String)])
    func captureStateRecordsTheShortcutAndTheSavedSetting(saved: Bool?, recorded: String) async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.saved[64] = saved }
        let snapshot = try await makeAction(hotKeys: hotKeys).captureState()
        #expect(snapshot == ActionSnapshot(values: ["symbolicHotKey": "64", "savedEnabled": recorded]))
        #expect(hotKeys.state.withLock { $0.setCalls }.isEmpty)
    }

    @Test func captureStateReturnsNilWhenTheShortcutIsAlreadyOff() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.live[64] = false }
        #expect(try await makeAction(hotKeys: hotKeys).captureState() == nil)
        #expect(hotKeys.state.withLock { $0.setCalls }.isEmpty)
    }

    @Test func captureStateThrowsAClearErrorWithoutTheSwitch() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.isAvailable = false }
        let error = await #expect(throws: SpotlightShortcutError.self) {
            try await makeAction(hotKeys: hotKeys).captureState()
        }
        #expect(error == .unavailable(detail: "fake"))
        #expect(error?.localizedDescription.contains("version of macOS") == true)
    }

    // MARK: activate

    @Test func activateConfirmsTheGuardBeforeTurningTheShortcutOff() async throws {
        let hotKeys = FakeHotKeys(log: log)
        try await makeAction(hotKeys: hotKeys).activate(context)
        #expect(log.events == ["ensureRunning", "set 64 false"])
        #expect(hotKeys.live64 == false)
    }

    @Test func activateLeavesTheShortcutAloneWhenTheGuardIsNotRunning() async throws {
        let hotKeys = FakeHotKeys(log: log)
        let crashGuard = FakeCrashGuard(log: log) { $0.error = .notReady(timeout: .seconds(5)) }
        let error = await #expect(throws: SpotlightShortcutError.self) {
            try await makeAction(hotKeys: hotKeys, crashGuard: crashGuard).activate(context)
        }
        guard case .crashGuardNotRunning = error else {
            Issue.record("Unexpected error \(String(describing: error))")
            return
        }
        #expect(error?.localizedDescription.contains("left on") == true)
        #expect(hotKeys.state.withLock { $0.setCalls }.isEmpty)
        #expect(hotKeys.live64)
    }

    @Test func activateThrowsWhenTheShortcutStaysOn() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.ignoresChanges = true }
        await #expect(throws: SpotlightShortcutError.didNotTurnOff(code: 0)) {
            try await makeAction(hotKeys: hotKeys).activate(context)
        }
    }

    @Test func activateChangesNothingOnceCancelled() async throws {
        let hotKeys = FakeHotKeys(log: log)
        let crashGuard = FakeCrashGuard(log: log) { $0.cancelsCaller = true }
        await #expect(throws: CancellationError.self) {
            try await makeAction(hotKeys: hotKeys, crashGuard: crashGuard).activate(context)
        }
        #expect(hotKeys.live64)
    }

    // MARK: deactivate

    @Test(arguments: [nil, true] as [Bool?])
    func deactivateTurnsTheShortcutBackOn(saved: Bool?) async throws {
        let hotKeys = FakeHotKeys(log: log) {
            $0.live[64] = false
            $0.saved[64] = saved
        }
        try await makeAction(hotKeys: hotKeys).deactivate(context, restoring: ActionSnapshot())
        #expect(hotKeys.live64)
    }

    @Test func deactivateLeavesTheShortcutOffWhenTheUserTurnedItOffInSettings() async throws {
        let hotKeys = FakeHotKeys(log: log) {
            $0.live[64] = false
            $0.saved[64] = false
        }
        try await makeAction(hotKeys: hotKeys).deactivate(context, restoring: ActionSnapshot())
        #expect(hotKeys.live64 == false)
        #expect(hotKeys.state.withLock { $0.setCalls }.isEmpty)
    }

    /// Only a change to "off" since capture is the user's choice; with no snapshot, or one written
    /// before the saved setting was recorded, "off" now is enough.
    @Test(arguments: [
        (ActionSnapshot(values: ["symbolicHotKey": "64", "savedEnabled": "false"]), true),
        (ActionSnapshot(values: ["symbolicHotKey": "64", "savedEnabled": "true"]), false),
        (ActionSnapshot(values: ["symbolicHotKey": "64", "savedEnabled": "missing"]), false),
        (ActionSnapshot(values: ["symbolicHotKey": "64"]), false),
        (nil, false),
    ] as [(ActionSnapshot?, Bool)])
    func deactivateComparesTheSavedOffWithCapture(snapshot: ActionSnapshot?, turnsOn: Bool) async throws {
        let hotKeys = FakeHotKeys(log: log) {
            $0.live[64] = false
            $0.saved[64] = false
        }
        try await makeAction(hotKeys: hotKeys).deactivate(context, restoring: snapshot)
        #expect(hotKeys.live64 == turnsOn)
    }

    /// A saved "off" that was never applied, for example by `defaults write`, while the shortcut
    /// was on: the game must not leave it off.
    @Test func aSavedOffFromBeforeTheGameDoesNotKeepTheShortcutOff() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.saved[64] = false }
        let action = makeAction(hotKeys: hotKeys)
        let snapshot = try #require(try await action.captureState())
        try await action.activate(context)
        #expect(hotKeys.live64 == false)
        try await action.deactivate(context, restoring: snapshot)
        #expect(hotKeys.live64)
    }

    @Test func aSavedOffChosenDuringTheGameKeepsTheShortcutOff() async throws {
        let hotKeys = FakeHotKeys(log: log)
        let action = makeAction(hotKeys: hotKeys)
        let snapshot = try #require(try await action.captureState())
        try await action.activate(context)
        hotKeys.state.withLock { $0.saved[64] = false }
        try await action.deactivate(context, restoring: snapshot)
        #expect(hotKeys.live64 == false)
    }

    @Test func deactivateReadsTheSavedSettingEachTime() async throws {
        let hotKeys = FakeHotKeys(log: log) {
            $0.live[64] = false
            $0.saved[64] = false
        }
        let action = makeAction(hotKeys: hotKeys)
        try await action.deactivate(context, restoring: nil)
        #expect(hotKeys.live64 == false)

        hotKeys.state.withLock { $0.saved[64] = nil }
        try await action.deactivate(context, restoring: nil)
        #expect(hotKeys.live64)
        #expect(log.events.filter { $0 == "read saved 64" }.count == 2)
    }

    @Test func deactivateThrowsWhenTheShortcutStaysOff() async throws {
        let hotKeys = FakeHotKeys(log: log) {
            $0.live[64] = false
            $0.ignoresChanges = true
        }
        let error = await #expect(throws: SpotlightShortcutError.didNotTurnOn(code: 0)) {
            try await makeAction(hotKeys: hotKeys).deactivate(context, restoring: ActionSnapshot())
        }
        #expect(error?.localizedDescription.contains("back on") == true)
    }

    @Test(arguments: [true, false])
    func deactivateIsSafeToRepeat(startsOn: Bool) async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.live[64] = startsOn }
        let action = makeAction(hotKeys: hotKeys)
        for snapshot in [nil, ActionSnapshot(values: ["symbolicHotKey": "64"]), nil] {
            try await action.deactivate(context, restoring: snapshot)
            #expect(hotKeys.live64)
        }
    }

    @Test func deactivateNeverNeedsTheCrashGuard() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.live[64] = false }
        let crashGuard = FakeCrashGuard(log: log) { $0.error = .couldNotStart(errno: ENOENT) }
        try await makeAction(hotKeys: hotKeys, crashGuard: crashGuard).deactivate(context, restoring: nil)
        #expect(hotKeys.live64)
        #expect(crashGuard.calls == 0)
    }

    @Test func deactivateWithoutTheSwitchHasNothingToRestore() async throws {
        let hotKeys = FakeHotKeys(log: log) { $0.isAvailable = false }
        try await makeAction(hotKeys: hotKeys).deactivate(context, restoring: nil)
    }

    // MARK: interruptions

    @Test func interruptionsPassOnEachLossOfTheGuard() async {
        let crashGuard = FakeCrashGuard()
        let hotKeys = FakeHotKeys(log: log) { $0.live[64] = false }
        crashGuard.lossReports.yield()
        var messages = makeAction(hotKeys: hotKeys, crashGuard: crashGuard).interruptions().makeAsyncIterator()
        #expect(await messages.next() == SpotlightShortcutAction.guardLostMessage)
        crashGuard.lossReports.yield()
        #expect(await messages.next() == SpotlightShortcutAction.guardLostMessage)
        crashGuard.lossReports.finish()
        #expect(await messages.next() == nil)
        // Turning the shortcut back on is up to the engine.
        #expect(log.events == [])
    }

    // MARK: Scope

    @Test func onlyTheSpotlightShortcutIsEverChanged() async throws {
        let hotKeys = FakeHotKeys(log: log)
        let action = makeAction(hotKeys: hotKeys)
        _ = try await action.captureState()
        try await action.activate(context)
        try await action.deactivate(context, restoring: nil)
        #expect(hotKeys.state.withLock { $0.setCalls } == [64, 64])
        #expect(hotKeys.state.withLock { $0.live[65] } == true)
        #expect(SymbolicHotKey.spotlightSearch.rawValue == 64)
    }

    @Test func descriptorMatchesTheSessionFormat() {
        let action = makeAction(hotKeys: FakeHotKeys())
        #expect(action.descriptor.id.rawValue == "spotlight-shortcut")
        #expect(action.descriptor.pauseBehavior == .undoImmediately)
    }
}
