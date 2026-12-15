import Foundation
import Testing

@testable import GameHushActions

/// Runs `GuardProcess` against small shell scripts that stand in for `gamehush-guard`. Every
/// script records its PID, and every test kills what it started.
@Suite struct GuardProcessTests {
    private let directory: URL
    private let sessionFile: URL

    init() throws {
        directory = try makeTemporaryDirectory()
        sessionFile = directory.appending(path: "session.json")
    }

    /// A guard that records itself, reports ready and stays until killed.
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

    private func makeGuardProcess(
        _ executable: URL,
        timeout: Duration = .seconds(30),
        clock: any Clock<Duration> = ContinuousClock()
    ) -> GuardProcess {
        GuardProcess(executableURL: executable, sessionFile: sessionFile, readyTimeout: timeout, clock: clock)
    }

    private var startedPIDs: [pid_t] {
        let text = (try? String(contentsOf: directory.appending(path: "pids"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { pid_t($0) }
    }

    private func cleanUp() {
        for pid in startedPIDs where kill(pid, 0) == 0 {
            killAndCollect(pid)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func startsOneGuardThatWatchesThisProcess() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(try makeGuard(Self.readyGuard))
        try await guardProcess.ensureRunning()
        try await guardProcess.ensureRunning()

        #expect(startedPIDs.count == 1)
        let pid = try #require(startedPIDs.first)
        #expect(await guardProcess.runningGuardPID == pid)
        let arguments = try String(contentsOf: directory.appending(path: "args.\(pid)"), encoding: .utf8)
        #expect(arguments == "--parent-pid\n\(getpid())\n--session-file\n\(sessionFile.path)\n")
    }

    @Test func theGuardHasASessionAndProcessGroupOfItsOwn() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(try makeGuard(Self.readyGuard))
        try await guardProcess.ensureRunning()
        let pid = try #require(await guardProcess.runningGuardPID)
        #expect(getsid(pid) == pid)
        #expect(getpgid(pid) == pid)
        #expect(getpgid(pid) != getpgrp())
    }

    @Test func concurrentCallsStartOneGuard() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(try makeGuard("sleep 0.3\n" + Self.readyGuard))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask { try await guardProcess.ensureRunning() }
            }
            try await group.waitForAll()
        }
        #expect(startedPIDs.count == 1)
    }

    @Test func startsANewGuardWhenTheOldOneDied() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(try makeGuard(Self.readyGuard))
        try await guardProcess.ensureRunning()
        let first = try #require(await guardProcess.runningGuardPID)
        kill(first, SIGKILL)
        waitForExitWithoutCollecting(first)

        try await guardProcess.ensureRunning()
        let second = try #require(await guardProcess.runningGuardPID)
        #expect(second != first)
        #expect(startedPIDs == [first, second])
        #expect(kill(second, 0) == 0)
    }

    @Test func throwsAndKillsAGuardThatIsNotReadyInTime() async throws {
        defer { cleanUp() }
        let clock = RecordingClock()
        let guardProcess = makeGuardProcess(try makeGuard("exec sleep 600"), timeout: .seconds(5), clock: clock)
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

    @Test func throwsWhenTheGuardQuitsBeforeItIsReady() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(try makeGuard("echo 'cannot restore'\nexit 69"))
        await #expect(throws: GuardLaunchError.quit(status: "exited with status 69")) {
            try await guardProcess.ensureRunning()
        }
    }

    @Test func throwsWhenTheGuardCannotBeStarted() async throws {
        let guardProcess = makeGuardProcess(directory.appending(path: "missing"))
        let error = await #expect(throws: GuardLaunchError.couldNotStart(errno: ENOENT)) {
            try await guardProcess.ensureRunning()
        }
        #expect(error?.localizedDescription.contains("No such file") == true)
    }

    @Test func triesAgainAfterAFailedStart() async throws {
        defer { cleanUp() }
        let guardProcess = makeGuardProcess(
            try makeGuard(
                """
                if [ ! -e failed-once ]; then touch failed-once; exit 1; fi
                \(Self.readyGuard)
                """))
        await #expect(throws: GuardLaunchError.quit(status: "exited with status 1")) {
            try await guardProcess.ensureRunning()
        }
        try await guardProcess.ensureRunning()
        #expect(startedPIDs.count == 2)
    }

    /// For example the instance lock, which must not stay held by the guard after the app died.
    @Test func theGuardInheritsNoOtherFileDescriptors() async throws {
        defer { cleanUp() }
        // A number nothing else uses: open() hands out the lowest free one.
        try #require(fcntl(123, F_GETFD) == -1)
        let file = open(directory.appending(path: "held").path, O_CREAT | O_RDWR, 0o600)
        let inheritable = dup2(file, 123)
        close(file)
        defer { close(inheritable) }
        #expect(fcntl(inheritable, F_GETFD) & FD_CLOEXEC == 0)

        let guardProcess = makeGuardProcess(
            try makeGuard(
                """
                if [ -e /dev/fd/123 ]; then echo leaked > fd; else echo clean > fd; fi
                \(Self.readyGuard)
                """))
        try await guardProcess.ensureRunning()
        let result = try String(contentsOf: directory.appending(path: "fd"), encoding: .utf8)
        #expect(result == "clean\n")
    }
}
