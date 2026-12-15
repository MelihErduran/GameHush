import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

/// The engine with the real session file and hooks action.
@Suite struct EngineIntegrationTests {
    private let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example Game", processIdentifier: 1)

    @Test func sessionFileExistsOnlyWhileSomethingIsApplied() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let file = folder.root.appending(path: "support/session.json")
        let detector = FakeDetector()
        let action = FakeAction("spotlight-shortcut")
        let engine = AutomationEngine(
            detector: detector,
            actions: [action],
            store: FileSessionStore(fileURL: file),
            settings: MemorySettings(),
            clock: ManualClock()
        )
        await engine.start()
        detector.send(.active(game))
        try await eventually("applied") { action.finished.count == 2 }
        guard case .record(let record) = FileSessionStore(fileURL: file).load() else {
            Issue.record("no record on disk while applied")
            return
        }
        #expect(record.game == game)
        #expect(record.actions[action.id]?.snapshot == ActionSnapshot(values: ["state": "original"]))

        detector.send(.inactive)
        try await eventually("undone") { action.finished.count == 3 }
        try await eventually("file removed") { !FileManager.default.fileExists(atPath: file.path) }
        await engine.shutdown()
    }

    @Test func clearsAnEmptyLeftoverSession() async throws {
        let store = MemoryStore(.record(SessionRecord(game: nil)))
        let engine = AutomationEngine(
            detector: FakeDetector(),
            actions: [FakeAction("quick")],
            store: store,
            settings: MemorySettings(),
            clock: ManualClock()
        )
        await engine.start()
        #expect(store.contents == .none)
        await engine.shutdown()
    }

    @Test func gameEndingStopsRunningOnScriptsAndRunsOffScripts() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let paths = AppPaths(root: folder.root.appending(path: "support", directoryHint: .isDirectory))
        try paths.createDirectories()
        try folder.add("1-slow", #"sleep 60 & echo $$ > "$OUT/on"; wait"#, in: paths.onHooksDirectory)
        try folder.add("2-never", #"touch "$OUT/never""#, in: paths.onHooksDirectory)
        try folder.add("off", #"echo "$GAMEHUSH_GAME_NAME" > "$OUT/off""#, in: paths.offHooksDirectory)

        let detector = FakeDetector()
        let engine = AutomationEngine(
            detector: detector,
            actions: [HooksAction(paths: paths, runner: HookRunner(timeout: .seconds(60), killGracePeriod: .seconds(5)))],
            store: FileSessionStore(fileURL: paths.sessionFile),
            settings: MemorySettings(),
            clock: ManualClock()
        )
        await engine.start()
        detector.send(.active(game))
        try await eventually("the on script runs") { folder.pid("on") != nil }

        let start = ContinuousClock.now
        detector.send(.inactive)
        try await eventually("the off script ran") { folder.evidence("off") == "Example Game\n" }
        #expect(ContinuousClock.now - start < .seconds(4), "stopped with SIGTERM, without waiting for the timeout")
        #expect(folder.evidence("never") == nil)
        try await eventually("file removed") { !FileManager.default.fileExists(atPath: paths.sessionFile.path) }
        await engine.shutdown()
    }
}
