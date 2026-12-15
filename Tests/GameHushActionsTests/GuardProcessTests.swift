import Foundation
import Testing

@testable import GameHushActions

/// Runs `GuardProcess` against small shell scripts that stand in for `gamehush-guard`. Every
/// script records its PID, and every test stops supervision and kills what it started.
@Suite(.timeLimit(.minutes(1))) struct GuardProcessTests {
    private let directory: URL
    private let sessionFile: URL

    init() throws {
        directory = try makeTemporaryDirectory()
        sessionFile = directory.appending(path: "session.json")
    }

    /// A guard that reports ready and stays until killed.
    private static let readyGuard = """
        echo ready
        exec sleep 600
        """

    private func makeGuard(_ body: String) throws -> URL {
        let script = directory.appending(path: "guard-\(UUID().uuidString).sh")
        let text = """
            #!/bin/sh
            cd '\(directory.path)' || exit 99
            echo $$ >> pids
            printf '%s\\n' "$@" > "args.$$"
            \(body)

            """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    /// Runs `test` with a `GuardProcess` for a script with `body`. By default restarts wait no real
    /// time and the ready timeout never fires.
    private func withGuard(
        _ body: String,
        timeout: Duration = .seconds(30),
        clock: RecordingClock = RecordingClock(neverEndingFrom: .seconds(30)),
        _ test: (GuardProcess) async throws -> Void
    ) async throws {
        let guardProcess = GuardProcess(
            executableURL: try makeGuard(body), sessionFile: sessionFile, readyTimeout: timeout, clock: clock)
        do {
            try await test(guardProcess)
        } catch {
            await cleanUp(guardProcess)
            throw error
        }
        await cleanUp(guardProcess)
    }

    private var startedPIDs: [pid_t] {
        let text = (try? String(contentsOf: directory.appending(path: "pids"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { pid_t($0) }
    }

    private func cleanUp(_ guardProcess: GuardProcess) async {
        await guardProcess.stopSupervising()
        for pid in startedPIDs where kill(pid, 0) == 0 {
            killAndCollect(pid)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    private func newGuard(after old: pid_t, in guardProcess: GuardProcess) async throws -> pid_t {
        let found = await eventually {
            let pid = await guardProcess.runningGuardPID
            return pid != nil && pid != old
        }
        try #require(found, "no new guard after \(old)")
        return try #require(await guardProcess.runningGuardPID)
    }

    // MARK: Starting

    @Test func startsOneGuardThatWatchesThisProcess() async throws {
        try await withGuard(Self.readyGuard) { guardProcess in
            try await guardProcess.ensureRunning()
            try await guardProcess.ensureRunning()

            #expect(startedPIDs.count == 1)
            let pid = try #require(startedPIDs.first)
            #expect(await guardProcess.runningGuardPID == pid)
            let arguments = try String(contentsOf: directory.appending(path: "args.\(pid)"), encoding: .utf8)
            #expect(arguments == "--parent-pid\n\(getpid())\n--session-file\n\(sessionFile.path)\n")
        }
    }

    @Test func theGuardHasASessionAndProcessGroupOfItsOwn() async throws {
        try await withGuard(Self.readyGuard) { guardProcess in
            try await guardProcess.ensureRunning()
            let pid = try #require(await guardProcess.runningGuardPID)
            #expect(getsid(pid) == pid)
            #expect(getpgid(pid) == pid)
            #expect(getpgid(pid) != getpgrp())
        }
    }

    @Test func concurrentCallsStartOneGuard() async throws {
        try await withGuard("sleep 0.3\n" + Self.readyGuard) { guardProcess in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<10 {
                    group.addTask { try await guardProcess.ensureRunning() }
                }
                try await group.waitForAll()
            }
            #expect(startedPIDs.count == 1)
        }
    }

    @Test func throwsAndKillsAGuardThatIsNotReadyInTime() async throws {
        let clock = RecordingClock()
        try await withGuard("exec sleep 600", timeout: .seconds(5), clock: clock) { guardProcess in
            await #expect(throws: GuardLaunchError.notReady(timeout: .seconds(5))) {
                try await guardProcess.ensureRunning()
            }
            #expect(clock.recordedSleeps == [.seconds(5)])
            #expect(await guardProcess.runningGuardPID == nil)
            // The script may have been killed before it could record itself.
            for pid in startedPIDs {
                #expect(kill(pid, 0) == -1 && errno == ESRCH)
            }
        }
    }

    @Test func throwsWhenTheGuardQuitsBeforeItIsReady() async throws {
        try await withGuard("echo 'cannot restore'\nexit 69") { guardProcess in
            await #expect(throws: GuardLaunchError.quit(status: "exited with status 69")) {
                try await guardProcess.ensureRunning()
            }
            // A guard that never reported ready is not restarted: the caller has the error.
            #expect(await guardProcess.supervision.isRestarting == false)
            #expect(startedPIDs.count == 1)
        }
    }

    @Test func throwsWhenTheGuardCannotBeStarted() async throws {
        let guardProcess = GuardProcess(
            executableURL: directory.appending(path: "missing"), sessionFile: sessionFile,
            readyTimeout: .seconds(30), clock: RecordingClock())
        let error = await #expect(throws: GuardLaunchError.couldNotStart(errno: ENOENT)) {
            try await guardProcess.ensureRunning()
        }
        #expect(error?.localizedDescription.contains("No such file") == true)
        await cleanUp(guardProcess)
    }

    @Test func triesAgainAfterAFailedStart() async throws {
        let body = """
            if [ ! -e failed-once ]; then touch failed-once; exit 1; fi
            \(Self.readyGuard)
            """
        try await withGuard(body) { guardProcess in
            await #expect(throws: GuardLaunchError.quit(status: "exited with status 1")) {
                try await guardProcess.ensureRunning()
            }
            try await guardProcess.ensureRunning()
            #expect(startedPIDs.count == 2)
        }
    }

    /// For example the instance lock, which must not stay held by the guard after the app died.
    @Test func theGuardInheritsNoOtherFileDescriptors() async throws {
        // A number nothing else uses: open() hands out the lowest free one.
        try #require(fcntl(123, F_GETFD) == -1)
        let file = open(directory.appending(path: "held").path, O_CREAT | O_RDWR, 0o600)
        let inheritable = dup2(file, 123)
        close(file)
        defer { close(inheritable) }
        #expect(fcntl(inheritable, F_GETFD) & FD_CLOEXEC == 0)

        let body = """
            if [ -e /dev/fd/123 ]; then echo leaked > fd; else echo clean > fd; fi
            \(Self.readyGuard)
            """
        try await withGuard(body) { guardProcess in
            try await guardProcess.ensureRunning()
            let result = try String(contentsOf: directory.appending(path: "fd"), encoding: .utf8)
            #expect(result == "clean\n")
        }
    }

    // MARK: Supervision

    @Test func replacesAGuardThatDiesWhileTheAppRuns() async throws {
        try await withGuard(Self.readyGuard) { guardProcess in
            try await guardProcess.ensureRunning()
            let first = try #require(await guardProcess.runningGuardPID)
            kill(first, SIGKILL)

            let second = try await newGuard(after: first, in: guardProcess)
            #expect(startedPIDs == [first, second])
            #expect(kill(second, 0) == 0)
            // Collected straight away: no zombie is left.
            var status: Int32 = 0
            #expect(waitpid(first, &status, WNOHANG) == -1 && errno == ECHILD)
            let arguments = try String(contentsOf: directory.appending(path: "args.\(second)"), encoding: .utf8)
            #expect(arguments.hasPrefix("--parent-pid\n\(getpid())\n"))
        }
    }

    @Test func waitsLongerWhileGuardsKeepDyingSoonAfterStarting() async throws {
        let clock = RecordingClock(neverEndingFrom: .seconds(30))
        try await withGuard(Self.readyGuard, clock: clock) { guardProcess in
            try await guardProcess.ensureRunning()
            let first = try #require(await guardProcess.runningGuardPID)

            kill(first, SIGKILL)
            let second = try await newGuard(after: first, in: guardProcess)
            #expect(clock.recordedSleeps == [])
            #expect(await guardProcess.supervision.quickFailures == 1)

            kill(second, SIGKILL)
            let third = try await newGuard(after: second, in: guardProcess)
            #expect(clock.recordedSleeps == [.seconds(1)])
            #expect(await guardProcess.supervision.quickFailures == 2)

            // A guard that lived past the window starts a new row: restarted at once.
            clock.advance(by: GuardProcess.quickExitWindow)
            kill(third, SIGKILL)
            _ = try await newGuard(after: third, in: guardProcess)
            #expect(clock.recordedSleeps == [.seconds(1)])
            #expect(await guardProcess.supervision.quickFailures == 1)
        }
    }

    @Test func stopsRestartingAGuardThatKeepsDying() async throws {
        let clock = RecordingClock(neverEndingFrom: .seconds(30))
        try await withGuard("echo ready\nexit 0", clock: clock) { guardProcess in
            try await guardProcess.ensureRunning()
            let gaveUp = await eventually {
                let state = await guardProcess.supervision
                return state.quickFailures == 4 && !state.isRestarting
            }
            try #require(gaveUp)
            #expect(startedPIDs.count == 4)
            #expect(clock.recordedSleeps == [.seconds(1), .seconds(5)])
            #expect(await guardProcess.runningGuardPID == nil)

            // The app asking again starts a guard, and a new row of restarts.
            try await guardProcess.ensureRunning()
            let gaveUpAgain = await eventually {
                let state = await guardProcess.supervision
                return state.quickFailures == 4 && !state.isRestarting && startedPIDs.count == 8
            }
            #expect(gaveUpAgain)
            for pid in startedPIDs {
                #expect(kill(pid, 0) == -1 && errno == ESRCH)
            }
        }
    }

    @Test func aRestartAndEnsureRunningAtOnceStartOneGuard() async throws {
        try await withGuard("sleep 0.2\n" + Self.readyGuard) { guardProcess in
            try await guardProcess.ensureRunning()
            let first = try #require(await guardProcess.runningGuardPID)
            kill(first, SIGKILL)
            waitForExitWithoutCollecting(first)

            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<5 {
                    group.addTask { try await guardProcess.ensureRunning() }
                }
                try await group.waitForAll()
            }
            let settled = await eventually {
                let pid = await guardProcess.runningGuardPID
                let isRestarting = await guardProcess.supervision.isRestarting
                return pid != nil && pid != first && !isRestarting
            }
            #expect(settled)
            #expect(startedPIDs.count == 2)
        }
    }

    /// `GuardProcess` relies on this for a guard that exits before its exit source is set up.
    @Test func dispatchReportsAChildThatExitedBeforeTheSourceWasMade() async throws {
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { argv.forEach { free($0) } }
        try #require(posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, envp) == 0)
        waitForExitWithoutCollecting(pid)
        defer { killAndCollect(pid) }

        let (exits, continuation) = AsyncStream<Void>.makeStream()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { continuation.yield() }
        source.resume()
        defer { source.cancel() }
        var iterator = exits.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }
}
