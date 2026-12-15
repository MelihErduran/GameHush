import Darwin
import Foundation
import Testing

@testable import GameHushEngine

@Suite struct InstanceLockTests {
    @Test func onlyOneHolderAtATime() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "missing-folder/instance.lock")

        var first = try InstanceLock.acquire(at: file)
        #expect(first != nil)
        #expect(try InstanceLock.acquire(at: file) == nil)
        first = nil
        // Polls because a process that another test is spawning right now can briefly share the
        // descriptor, until its exec closes it.
        try await eventually("the lock is free again") { (try? InstanceLock.acquire(at: file)) != nil }
    }

    @Test func isNotInheritedByChildProcesses() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = try #require(try InstanceLock.acquire(at: directory.appending(path: "instance.lock")))
        #expect(fcntl(lock.fd, F_GETFD) & FD_CLOEXEC != 0)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/perl")))
    func isHeldAcrossProcessesAndReleasedWhenTheHolderExits() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "instance.lock")
        let ready = directory.appending(path: "ready")

        // Another process takes the lock, says so, and holds it until its stdin closes.
        let holder = Process()
        holder.executableURL = URL(filePath: "/usr/bin/perl")
        holder.arguments = [
            "-e",
            "use Fcntl qw(:flock); open(my $f, '>>', $ARGV[0]) or die; flock($f, LOCK_EX) or die; "
                + "open(my $r, '>', $ARGV[1]); close($r); <STDIN>;",
            file.path, ready.path,
        ]
        let stdin = Pipe()
        holder.standardInput = stdin
        try holder.run()
        defer { if holder.isRunning { holder.terminate() } }

        try await eventually("the other process holds the lock") { FileManager.default.fileExists(atPath: ready.path) }
        #expect(try InstanceLock.acquire(at: file) == nil)

        try stdin.fileHandleForWriting.close()
        holder.waitUntilExit()
        #expect(try InstanceLock.acquire(at: file) != nil)
    }
}
