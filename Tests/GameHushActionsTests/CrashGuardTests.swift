import Foundation
import GameHushCore
import Testing

@testable import GameHushActions

@Suite struct GuardOptionsTests {
    @Test func roundTripsThroughTheCommandLine() {
        let options = GuardOptions(parentPID: 4242, sessionFile: URL(filePath: "/tmp/a b/session.json"))
        #expect(GuardOptions(arguments: options.arguments) == options)
        let reordered = ["--session-file", "/tmp/a b/session.json", "--parent-pid", "4242"]
        #expect(GuardOptions(arguments: reordered) == options)
    }

    @Test(arguments: [
        [],
        ["--parent-pid", "4242"],
        ["--session-file", "/tmp/session.json"],
        ["--parent-pid", "4242", "--session-file"],
        ["--parent-pid", "1", "--session-file", "/tmp/session.json"],
        ["--parent-pid", "0", "--session-file", "/tmp/session.json"],
        ["--parent-pid", "abc", "--session-file", "/tmp/session.json"],
        ["--parent-pid", "4242", "--session-file", "session.json"],
        ["--parent-pid", "4242", "--parent-pid", "4243", "--session-file", "/tmp/session.json"],
        ["--parent-pid", "4242", "--session-file", "/tmp/session.json", "--verbose"],
    ])
    func rejectsAnythingElse(arguments: [String]) {
        #expect(GuardOptions(arguments: arguments) == nil)
    }
}

/// Watches real child processes of the test runner. The "parent" check is replaced, because the
/// test runner is not their child.
@Suite struct ParentWatchTests {
    private func spawn(_ script: String, input: Pipe? = nil) throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", script]
        if let input { process.standardInput = input }
        try process.run()
        return process
    }

    @Test func noticesAKill() async throws {
        let process = try spawn("exec sleep 600")
        let pid = process.processIdentifier
        let watch = try #require(try ParentWatch(parent: pid, currentParent: { pid }))
        kill(pid, SIGKILL)
        await watch.waitForExit()
        process.waitUntilExit()
    }

    @Test func noticesANormalExit() async throws {
        let input = Pipe()
        let process = try spawn("read line; exit 3", input: input)
        let pid = process.processIdentifier
        let watch = try #require(try ParentWatch(parent: pid, currentParent: { pid }))
        try input.fileHandleForWriting.close()
        await watch.waitForExit()
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 3)
    }

    /// A pipe would stay open while the app's scripts hold an inherited copy; the exit event does not.
    @Test func noticesTheExitWhileAChildOfTheWatchedProcessLivesOn() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let childFile = directory.appending(path: "child")
        let process = try spawn("sleep 600 & echo $! > '\(childFile.path)'; exec sleep 600")
        let pid = process.processIdentifier
        defer {
            kill(pid, SIGKILL)
            process.waitUntilExit()
        }
        let watch = try #require(try ParentWatch(parent: pid, currentParent: { pid }))

        var child: pid_t?
        for _ in 0..<500 where child == nil {
            child = (try? String(contentsOf: childFile, encoding: .utf8)).flatMap {
                pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if child == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let grandchild = try #require(child)
        defer { kill(grandchild, SIGKILL) }

        kill(pid, SIGKILL)
        await watch.waitForExit()
        #expect(kill(grandchild, 0) == 0)
    }

    @Test func isNilWhenTheProcessIsNoLongerTheParent() throws {
        let process = try spawn("exec sleep 600")
        defer {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        // An orphaned guard reports launchd as its parent.
        #expect(try ParentWatch(parent: process.processIdentifier, currentParent: { 1 }) == nil)
    }

    @Test func isNilWhenTheProcessIsGone() throws {
        let process = try spawn("exit 0")
        process.waitUntilExit()
        let pid = process.processIdentifier
        #expect(try ParentWatch(parent: pid, currentParent: { pid }) == nil)
    }
}

@Suite struct CrashRestorerTests {
    private static let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 42)
    private static let snapshot = ActionSnapshot(values: ["symbolicHotKey": "64"])
    private static let applied = Date(timeIntervalSince1970: 1_797_271_200)

    private static func record(_ actions: [ActionID]) -> SessionRecord {
        SessionRecord(
            game: game,
            actions: Dictionary(uniqueKeysWithValues: actions.map { ($0, ActionRecord(snapshot: snapshot, appliedAt: applied)) })
        )
    }

    private func restorer(_ load: SessionLoadResult, action: any Action, clock: RecordingClock = RecordingClock())
        -> (CrashRestorer, FakeSessionStore)
    {
        let store = FakeSessionStore(load)
        return (CrashRestorer(store: store, action: action, clock: clock), store)
    }

    @Test func restoresTheShortcutWhenTheSessionListsIt() async {
        let action = RecordingAction()
        let (restorer, store) = restorer(.record(Self.record([SpotlightShortcutAction.id])), action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(action.calls == [.init(context: ActionContext(game: Self.game, trigger: .crashRecovery), snapshot: Self.snapshot)])
        #expect(store.writeCount == 0)
    }

    /// What the guard can find when there is no snapshot for the shortcut.
    private static let sessionsWithoutASnapshot: [SessionLoadResult] = [
        .none, .record(record([ActionID(rawValue: "hooks")])), .unreadable(reason: "schema 9"),
    ]

    @Test(arguments: zip(sessionsWithoutASnapshot, [nil, game, nil]))
    func restoresWithoutASnapshotWhenTheSessionHasNone(load: SessionLoadResult, game: GameIdentity?) async {
        let action = RecordingAction()
        let (restorer, store) = restorer(load, action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(action.calls == [.init(context: ActionContext(game: game, trigger: .crashRecovery), snapshot: nil)])
        #expect(store.writeCount == 0)
    }

    @Test func retriesAFailingUndo() async {
        let action = RecordingAction(failures: 2)
        let clock = RecordingClock()
        let (restorer, store) = restorer(.record(Self.record([SpotlightShortcutAction.id])), action: action, clock: clock)
        #expect(await restorer.restoreAfterAppExit())
        #expect(action.calls.count == 3)
        #expect(clock.recordedSleeps == [.milliseconds(250), .milliseconds(500)])
        #expect(store.writeCount == 0)
    }

    @Test func givesUpAfterTheLastRetry() async {
        let action = RecordingAction(failures: .max)
        let clock = RecordingClock()
        let (restorer, store) = restorer(.unreadable(reason: "damaged"), action: action, clock: clock)
        #expect(await restorer.restoreAfterAppExit() == false)
        #expect(action.calls.count == CrashRestorer.retryDelays.count + 1)
        #expect(clock.recordedSleeps == CrashRestorer.retryDelays)
        #expect(store.writeCount == 0)
    }

    @Test func turnsTheRealActionBackOn() async {
        let hotKeys = FakeHotKeys { $0.live[64] = false }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        let (restorer, _) = restorer(.record(Self.record([SpotlightShortcutAction.id])), action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.live64)
    }

    /// For example a session file that was deleted during the game, before the app crashed.
    @Test(arguments: sessionsWithoutASnapshot, [nil, true] as [Bool?])
    func turnsTheRealActionBackOnWithoutASnapshot(load: SessionLoadResult, saved: Bool?) async {
        let hotKeys = FakeHotKeys {
            $0.live[64] = false
            $0.saved[64] = saved
        }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        let (restorer, _) = restorer(load, action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.live64)
    }

    @Test(arguments: sessionsWithoutASnapshot)
    func leavesItOffWithoutASnapshotWhenItIsSavedAsOff(load: SessionLoadResult) async {
        let hotKeys = FakeHotKeys {
            $0.live[64] = false
            $0.saved[64] = false
        }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        let (restorer, _) = restorer(load, action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.live64 == false)
        #expect(hotKeys.state.withLock { $0.setCalls }.isEmpty)
    }

    /// The app has undone everything and removed the file, so the shortcut is on. A saved "off"
    /// that was never applied stays that way.
    @Test(arguments: [nil, true, false] as [Bool?])
    func changesNothingAfterACleanQuit(saved: Bool?) async {
        let hotKeys = FakeHotKeys { $0.saved[64] = saved }
        let before = hotKeys.state.withLock { ($0.live, $0.saved) }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        let (restorer, store) = restorer(.none, action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.state.withLock { ($0.live, $0.saved) } == before)
        #expect(store.writeCount == 0)
    }

    @Test func turnsItBackOnWhenItWasSavedAsOffBeforeTheGame() async {
        let hotKeys = FakeHotKeys {
            $0.live[64] = false
            $0.saved[64] = false
        }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        var record = Self.record([SpotlightShortcutAction.id])
        record.actions[SpotlightShortcutAction.id]?.snapshot = ActionSnapshot(values: [
            "symbolicHotKey": "64", "savedEnabled": "false",
        ])
        let (restorer, _) = restorer(.record(record), action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.live64)
    }

    @Test func leavesItOffWhenTheUserTurnedItOffMeanwhile() async {
        let hotKeys = FakeHotKeys {
            $0.live[64] = false
            $0.saved[64] = false
        }
        let action = SpotlightShortcutAction(crashGuard: FakeCrashGuard(), hotKeys: hotKeys)
        let (restorer, _) = restorer(.record(Self.record([SpotlightShortcutAction.id])), action: action)
        #expect(await restorer.restoreAfterAppExit())
        #expect(hotKeys.live64 == false)
    }
}
