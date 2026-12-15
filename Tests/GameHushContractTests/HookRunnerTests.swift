import Darwin
import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// `HookRunner` with real scripts in a temporary folder. These run real processes, so they take
/// real time; the runner has no clock to inject.
@Suite(.timeLimit(.minutes(1)))
struct HookRunnerTests {
    private let directory: TemporaryDirectory
    private let hooks: URL
    private let output: URL

    init() throws {
        directory = try TemporaryDirectory()
        hooks = try directory.folder("on.d")
        output = directory.file("output.txt")
    }

    /// A script that appends its own name to the output file.
    private func namingScript(_ name: String, before: String = "") throws {
        try directory.script(name, in: hooks, """
            #!/bin/sh
            \(before)
            echo "\(name)" >> \(shellQuoted(output))
            """)
    }

    @Test func runsScriptsOneAtATimeInByteOrderOfTheirNames() async throws {
        // Localized or numeric sorting would put 9-b first; bytes put 10-a first and
        // uppercase before underscore before lowercase.
        let names = ["b-lower", "9-b", "_under", "A-upper", "10-a"]
        for name in names {
            // The first script is slow, so running them in parallel would change the output order.
            try namingScript(name, before: name == "10-a" ? "/bin/sleep 0.3" : "")
        }
        let expected = ["10-a", "9-b", "A-upper", "_under", "b-lower"]

        let results = await HookRunner().run(.on, in: hooks, game: gameOne)

        #expect(results.map(\.script) == expected)
        #expect(results.allSatisfy { $0.outcome == .exited(status: 0) })
        #expect(lines(of: output) == expected)
    }

    @Test func skipsHiddenAndNonExecutableFilesAndFolders() async throws {
        try namingScript(".hidden")
        try directory.script("20-not-executable", in: hooks, "#!/bin/sh\necho no >> \(shellQuoted(output))\n", permissions: 0o644)
        let folder = hooks.appending(path: "30-folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        let elsewhere = try directory.folder("elsewhere")
        let target = try directory.script("target.sh", in: elsewhere, "#!/bin/sh\necho 40-link >> \(shellQuoted(output))\n")
        try FileManager.default.createSymbolicLink(
            at: hooks.appending(path: "40-link", directoryHint: .notDirectory),
            withDestinationURL: target
        )
        try namingScript("50-visible")

        let results = await HookRunner().run(.on, in: hooks, game: nil)

        #expect(results.map(\.script) == ["40-link", "50-visible"])
        #expect(results.allSatisfy { $0.outcome.isSuccess })
        #expect(lines(of: output) == ["40-link", "50-visible"])
    }

    @Test(arguments: [
        (HookEvent.on, gameOne as GameIdentity?, ["event=on", "name=Game One", "bundle=com.example.one"]),
        (HookEvent.off, gameTwo as GameIdentity?, ["event=off", "name=java", "bundle=set-but-empty"]),
        (HookEvent.off, nil as GameIdentity?, ["event=off", "name=set-but-empty", "bundle=set-but-empty"]),
    ])
    func passesTheEventAndTheGameInTheEnvironment(event: HookEvent, game: GameIdentity?, expected: [String]) async throws {
        try directory.script("env", in: hooks, """
            #!/bin/sh
            {
                echo "event=${GAMEHUSH_EVENT-unset}"
                if [ "${GAMEHUSH_GAME_NAME+set}" != set ]; then echo "name=unset"
                elif [ -z "$GAMEHUSH_GAME_NAME" ]; then echo "name=set-but-empty"
                else echo "name=$GAMEHUSH_GAME_NAME"; fi
                if [ "${GAMEHUSH_GAME_BUNDLE_ID+set}" != set ]; then echo "bundle=unset"
                elif [ -z "$GAMEHUSH_GAME_BUNDLE_ID" ]; then echo "bundle=set-but-empty"
                else echo "bundle=$GAMEHUSH_GAME_BUNDLE_ID"; fi
                echo "home=$HOME"
            } > \(shellQuoted(output))
            """)

        let results = await HookRunner().run(event, in: hooks, game: game)

        #expect(results == [HookResult(script: "env", outcome: .exited(status: 0))])
        let home = ProcessInfo.processInfo.environment["HOME"] ?? ""
        #expect(lines(of: output) == expected + ["home=\(home)"])
    }

    @Test func aFailingScriptDoesNotStopTheRest() async throws {
        try directory.script("1-exit-3", in: hooks, "#!/bin/sh\nexit 3\n")
        // SIGKILL, because the test runner blocks SIGTERM and a child may inherit that mask.
        try directory.script("2-killed", in: hooks, "#!/bin/sh\nkill -KILL $$\n/bin/sleep 5\n")
        // Executable, but not a program the system can run.
        try directory.script("3-not-a-program", in: hooks, "this is not a program\n")
        try namingScript("4-fine")

        let results = await HookRunner().run(.off, in: hooks, game: nil)

        #expect(results.map(\.script) == ["1-exit-3", "2-killed", "3-not-a-program", "4-fine"])
        #expect(results.map(\.outcome).prefix(2) == [.exited(status: 3), .killedBySignal(SIGKILL)])
        #expect(results.count == 4 && !results[2].outcome.isSuccess)
        #expect(results.last?.outcome == .exited(status: 0))
        #expect(lines(of: output) == ["4-fine"])
    }

    @Test func aScriptThatRunsTooLongIsStoppedWithItsChildrenAndTheRestStillRun() async throws {
        let childPIDFile = directory.file("child.pid")
        try directory.script("1-hangs", in: hooks, """
            #!/bin/sh
            /bin/sleep 60 &
            echo $! > \(shellQuoted(childPIDFile))
            wait
            """)
        try namingScript("2-after")
        let started = ContinuousClock.now

        // Long enough for the second script to finish on a busy machine.
        let results = await HookRunner(timeout: .seconds(5)).run(.on, in: hooks, game: nil)

        let elapsed = ContinuousClock.now - started
        let child = lines(of: childPIDFile).first.flatMap { pid_t($0) }
        defer { if let child { killIfStillOurSleep(child) } }
        #expect(results == [
            HookResult(script: "1-hangs", outcome: .timedOut),
            HookResult(script: "2-after", outcome: .exited(status: 0)),
        ])
        #expect(elapsed < .seconds(30), "took \(elapsed)")
        #expect(lines(of: output) == ["2-after"])
        let pid = try #require(child, "the hanging script never started its child")
        #expect(await processDisappears(pid), "the hanging script's child is still running")
    }

    @Test func aMissingFolderGivesNoResults() async {
        let results = await HookRunner().run(.on, in: directory.url.appending(path: "missing", directoryHint: .isDirectory), game: nil)
        #expect(results.isEmpty)
    }

    @Test func anEmptyFolderGivesNoResults() async {
        let results = await HookRunner().run(.on, in: hooks, game: nil)
        #expect(results.isEmpty)
    }
}

/// Polls until `pid` no longer exists, for at most five seconds. A killed child is reaped by
/// launchd shortly after its parent dies, so there is no event to wait for.
private func processDisappears(_ pid: pid_t) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if kill(pid, 0) != 0, errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return false
}

/// Cleans up after a runner that failed to stop the child, without risking a reused pid.
private func killIfStillOurSleep(_ pid: pid_t) {
    var name = [CChar](repeating: 0, count: 64)
    guard proc_name(pid, &name, UInt32(name.count)) > 0 else { return }
    let bytes = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    guard String(decoding: bytes, as: UTF8.self) == "sleep" else { return }
    kill(pid, SIGKILL)
}
