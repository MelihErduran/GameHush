import Darwin
import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

/// A temporary hook folder plus a folder where scripts leave evidence.
struct ScriptFolder {
    let root: URL
    let hooks: URL
    let out: URL

    init() throws {
        root = try makeTemporaryDirectory()
        hooks = root.appending(path: "hooks", directoryHint: .isDirectory)
        out = root.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    /// `$OUT` in the script is the evidence folder.
    @discardableResult
    func add(_ name: String, _ body: String, shebang: String? = "#!/bin/sh", mode: Int = 0o755, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? hooks).appending(path: name, directoryHint: .notDirectory)
        var text = ""
        if let shebang { text += shebang + "\n" + "OUT='\(out.path)'\n" }
        text += body + "\n"
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    func evidence(_ name: String) -> String? {
        try? String(contentsOf: out.appending(path: name), encoding: .utf8)
    }

    func pid(_ name: String) -> pid_t? {
        evidence(name).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private func isGone(_ pid: pid_t) -> Bool {
    // A zombie waiting for launchd counts as gone: it no longer runs.
    kill(pid, 0) != 0
}

private let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example Game", processIdentifier: 1)

@Suite struct HookRunnerTests {
    /// For scripts that are meant to time out. Long enough for a shell to start on a busy machine;
    /// otherwise the script is stopped before it has set up what the test checks.
    private static let shortTimeout: Duration = .seconds(3)
    private let fast = HookRunner(timeout: .seconds(10), killGracePeriod: .milliseconds(300))

    @Test func runsExecutableFilesInByteOrderOfTheirNames() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        for name in ["9-b", "10-a", "a", "B", "Z"] {
            try folder.add(name, #"echo "$(basename "$0")" >> "$OUT/order""#)
        }
        let results = await fast.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.script) == ["10-a", "9-b", "B", "Z", "a"])
        #expect(results.allSatisfy { $0.outcome == .exited(status: 0) })
        #expect(folder.evidence("order") == "10-a\n9-b\nB\nZ\na\n")
    }

    @Test func skipsHiddenNonExecutableAndNonRegularFilesAndFollowsSymlinks() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let elsewhere = folder.root.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let target = try folder.add("target", #"echo "$(basename "$0")" >> "$OUT/ran""#, in: elsewhere)

        try folder.add(".dotfile", #"echo dotfile >> "$OUT/ran""#)
        var flagged = try folder.add("flagged", #"echo flagged >> "$OUT/ran""#)
        var hidden = URLResourceValues()
        hidden.isHidden = true
        try flagged.setResourceValues(hidden)
        try folder.add("plain", #"echo plain >> "$OUT/ran""#, mode: 0o644)
        try FileManager.default.createDirectory(at: folder.hooks.appending(path: "folder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.hooks.appending(path: "broken"), withDestinationURL: folder.root.appending(path: "nothing"))
        try FileManager.default.createSymbolicLink(at: folder.hooks.appending(path: "link"), withDestinationURL: target)

        let results = await fast.run(.on, in: folder.hooks, game: game)
        #expect(results == [HookResult(script: "link", outcome: .exited(status: 0))])
        #expect(folder.evidence("ran") == "link\n")
    }

    @Test func missingFolderGivesNoResults() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        #expect(await fast.run(.on, in: folder.root.appending(path: "absent"), game: game).isEmpty)
    }

    @Test func passesTheEventAndTheGameOnTopOfTheAppEnvironment() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("env", #"printf '%s|%s|%s|%s' "$GAMEHUSH_EVENT" "$GAMEHUSH_GAME_NAME" "$GAMEHUSH_GAME_BUNDLE_ID" "$PATH" > "$OUT/$GAMEHUSH_EVENT""#)
        _ = await fast.run(.on, in: folder.hooks, game: game)
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        #expect(folder.evidence("on") == "on|Example Game|com.example.game|\(path)")

        _ = await fast.run(.off, in: folder.hooks, game: GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 2))
        #expect(folder.evidence("off") == "off|java||\(path)")
    }

    @Test func gameVariablesAreSetButEmptyWhenTheGameIsUnknown() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("env", #"printf '%s:%s|%s:%s' "${GAMEHUSH_GAME_NAME+set}" "$GAMEHUSH_GAME_NAME" "${GAMEHUSH_GAME_BUNDLE_ID+set}" "$GAMEHUSH_GAME_BUNDLE_ID" > "$OUT/env""#)
        _ = await fast.run(.off, in: folder.hooks, game: nil)
        #expect(folder.evidence("env") == "set:|set:")
    }

    @Test func reportsHowEachScriptEndedAndRunsTheRestAfterAFailure() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("1-fails", "exit 3")
        try folder.add("2-signals", "kill -USR1 $$; sleep 5")
        try folder.add("3-no-shebang", "echo hi", shebang: nil)
        try folder.add("4-bad-interpreter", "echo hi", shebang: "#!/nonexistent/interpreter")
        try folder.add("5-ok", #"touch "$OUT/ok""#)

        let results = await fast.run(.on, in: folder.hooks, game: game)
        try #require(results.count == 5)
        #expect(results[0] == HookResult(script: "1-fails", outcome: .exited(status: 3)))
        #expect(results[1] == HookResult(script: "2-signals", outcome: .killedBySignal(SIGUSR1)))
        guard case .failedToLaunch = results[2].outcome, case .failedToLaunch = results[3].outcome else {
            Issue.record("expected launch failures, got \(results[2].outcome) and \(results[3].outcome)")
            return
        }
        #expect(results[4] == HookResult(script: "5-ok", outcome: .exited(status: 0)))
        #expect(folder.evidence("ok") != nil)
    }

    @Test func timeoutStopsTheScriptAndItsChildren() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("1-hangs", #"sleep 60 & echo $! > "$OUT/child"; sleep 60"#)
        try folder.add("2-next", #"touch "$OUT/next""#)
        let runner = HookRunner(timeout: Self.shortTimeout, killGracePeriod: .seconds(5))

        let start = ContinuousClock.now
        let results = await runner.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.timedOut, .exited(status: 0)])
        // Everything in the group obeyed SIGTERM, so the grace period was not used up.
        #expect(ContinuousClock.now - start < Self.shortTimeout + .seconds(4))
        let child = try #require(folder.pid("child"))
        try await eventually("the child is gone") { isGone(child) }
    }

    @Test func timeoutSendsSigtermFirstSoScriptsCanCleanUp() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("tidy", #"trap 'echo cleaned > "$OUT/term"; exit 0' TERM; sleep 60"#)
        let runner = HookRunner(timeout: Self.shortTimeout, killGracePeriod: .seconds(5))
        let results = await runner.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.timedOut])
        #expect(folder.evidence("term") == "cleaned\n")
    }

    /// The app ignores SIGTERM and handles it with a dispatch source. Ignored signals survive exec,
    /// so without a reset the polite stop would do nothing. A non-interactive shell cannot even
    /// trap a signal that was ignored when it started, so the trap firing proves the reset.
    @Test func sigtermWorksEvenThoughTheAppIgnoresIt() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("tidy", #"trap 'echo cleaned > "$OUT/term"; exit 0' TERM; sleep 60"#)
        let runner = HookRunner(timeout: Self.shortTimeout, killGracePeriod: .seconds(5))

        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let start = ContinuousClock.now
        let results = await runner.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.timedOut])
        #expect(folder.evidence("term") == "cleaned\n")
        #expect(ContinuousClock.now - start < Self.shortTimeout + .seconds(4), "SIGTERM alone ended it, no SIGKILL after the grace period")
    }

    @Test func aChildIgnoringSigtermIsKilled() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("stubborn-child", #"sh -c 'trap "" TERM; echo $$ > "$1/child"; exec sleep 60' - "$OUT" & sleep 60"#)
        let runner = HookRunner(timeout: Self.shortTimeout, killGracePeriod: .milliseconds(500))

        let results = await runner.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.timedOut])
        let child = try #require(folder.pid("child"))
        try await eventually("the child is gone") { isGone(child) }
    }

    @Test func aScriptIgnoringSigtermIsKilled() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("stubborn", #"trap '' TERM; echo $$ > "$OUT/child"; sleep 60"#)
        let runner = HookRunner(timeout: Self.shortTimeout, killGracePeriod: .milliseconds(500))

        let start = ContinuousClock.now
        let results = await runner.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.timedOut])
        #expect(ContinuousClock.now - start >= Self.shortTimeout + .milliseconds(500), "waited for the grace period before SIGKILL")
        let pid = try #require(folder.pid("child"))
        #expect(isGone(pid))
    }

    @Test func aBackgroundChildHoldingTheOutputDoesNotHangTheRunner() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("daemon", #"sleep 30 & echo $! > "$OUT/child"; echo started"#)

        let start = ContinuousClock.now
        let results = await fast.run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.exited(status: 0)])
        #expect(ContinuousClock.now - start < .seconds(5))
        if let child = folder.pid("child") { kill(child, SIGKILL) }
    }

    @Test func stdinIsDevNull() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("reads", #"cat > "$OUT/stdin""#)
        let results = await HookRunner(timeout: .seconds(5), killGracePeriod: .milliseconds(100)).run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.exited(status: 0)])
        #expect(folder.evidence("stdin") == "")
    }

    @Test func inheritsNoOtherFileDescriptors() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let marker = folder.root.appending(path: "marker")
        try Data().write(to: marker)
        // Deliberately without O_CLOEXEC, and at a number the shell does not use for itself.
        let opened = open(marker.path, O_RDONLY)
        try #require(opened >= 0)
        let fd = fcntl(opened, F_DUPFD, 200)
        close(opened)
        try #require(fd >= 200)
        defer { close(fd) }
        // Compares inodes, since /dev/fd entries report a device of their own. Descriptor 9,
        // opened by the script itself, shows that the check can see an open descriptor.
        try folder.add(
            "fds",
            #"""
            check() { if [ "$(stat -f %i /dev/fd/$1 2>/dev/null)" = "$(stat -f %i "$2")" ]; then echo open; else echo closed; fi; }
            exec 9<'\#(marker.path)'
            echo "9:$(check 9 '\#(marker.path)') \#(fd):$(check \#(fd) '\#(marker.path)')" > "$OUT/fds"
            """#,
            shebang: "#!/bin/bash"
        )
        _ = await fast.run(.on, in: folder.hooks, game: game)
        #expect(folder.evidence("fds") == "9:open \(fd):closed\n")
    }

    @Test func aChattyScriptDoesNotBlockOnAFullPipe() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("chatty", "head -c 2000000 /dev/zero | tr '\\0' x; echo; echo done >&2")
        let results = await HookRunner(timeout: .seconds(5), killGracePeriod: .milliseconds(100)).run(.on, in: folder.hooks, game: game)
        #expect(results.map(\.outcome) == [.exited(status: 0)])
    }

    @Test func cancellingStopsTheCurrentScriptAndSkipsTheRest() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        // The pid is written after the fork, so that SIGTERM cannot arrive while sh is forking
        // and miss the new child, which would then only go at SIGKILL.
        try folder.add("1-slow", #"sleep 60 & echo $$ > "$OUT/slow"; wait"#)
        try folder.add("2-next", #"touch "$OUT/next""#)
        let runner = HookRunner(timeout: .seconds(60), killGracePeriod: .seconds(5))

        let start = ContinuousClock.now
        let task = Task { await runner.run(.on, in: folder.hooks, game: game) }
        try await eventually("the first script runs") { folder.pid("slow") != nil }
        task.cancel()
        let results = await task.value
        #expect(results == [HookResult(script: "1-slow", outcome: .killedBySignal(SIGTERM))])
        #expect(folder.evidence("next") == nil)
        #expect(ContinuousClock.now - start < .seconds(4))
    }

    @Test func alreadyCancelledRunsNothing() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        try folder.add("1", #"touch "$OUT/ran""#)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fast.run(.on, in: folder.hooks, game: game)
        }
        #expect(await task.value.isEmpty)
        #expect(folder.evidence("ran") == nil)
    }
}

@Suite struct HooksActionTests {
    private func makeAction() throws -> (HooksAction, ScriptFolder, AppPaths) {
        let folder = try ScriptFolder()
        let paths = AppPaths(root: folder.root.appending(path: "support", directoryHint: .isDirectory))
        try paths.createDirectories()
        return (HooksAction(paths: paths, runner: HookRunner(timeout: .seconds(5), killGracePeriod: .milliseconds(100))), folder, paths)
    }

    @Test func alwaysHasASnapshot() async throws {
        let (action, folder, _) = try makeAction()
        defer { folder.remove() }
        #expect(try await action.captureState() != nil)
    }

    @Test func runsOnScriptsWhenActivatedAndOffScriptsWhenDeactivated() async throws {
        let (action, folder, paths) = try makeAction()
        defer { folder.remove() }
        try folder.add("on", #"echo "$GAMEHUSH_EVENT $GAMEHUSH_GAME_NAME" >> "$OUT/log""#, in: paths.onHooksDirectory)
        try folder.add("off", #"echo "$GAMEHUSH_EVENT $GAMEHUSH_GAME_NAME" >> "$OUT/log""#, in: paths.offHooksDirectory)

        let snapshot = try await action.captureState()
        try await action.activate(ActionContext(game: game, trigger: .gameStarted))
        try await action.deactivate(ActionContext(game: game, trigger: .gameEnded), restoring: snapshot)
        #expect(folder.evidence("log") == "on Example Game\noff Example Game\n")
    }

    @Test func doesNothingWithoutASnapshot() async throws {
        let (action, folder, paths) = try makeAction()
        defer { folder.remove() }
        try folder.add("off", #"touch "$OUT/off""#, in: paths.offHooksDirectory)
        try await action.deactivate(ActionContext(game: nil, trigger: .crashRecovery), restoring: nil)
        #expect(folder.evidence("off") == nil)
    }

    @Test func failingScriptsDoNotThrow() async throws {
        let (action, folder, paths) = try makeAction()
        defer { folder.remove() }
        try folder.add("on", "exit 1", in: paths.onHooksDirectory)
        try folder.add("off", "echo no shebang", shebang: nil, in: paths.offHooksDirectory)
        try await action.activate(ActionContext(game: nil, trigger: .gameStarted))
        try await action.deactivate(ActionContext(game: nil, trigger: .gameEnded), restoring: ActionSnapshot())
    }

    @Test func missingFoldersAreFine() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let action = HooksAction(paths: AppPaths(root: folder.root.appending(path: "never-created")))
        try await action.activate(ActionContext(game: nil, trigger: .gameStarted))
        try await action.deactivate(ActionContext(game: nil, trigger: .gameEnded), restoring: ActionSnapshot())
    }
}
