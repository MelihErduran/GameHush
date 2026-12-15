import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// `UserDefaultsSettings` in throwaway preferences domains, never the app's own.
@Suite struct UserDefaultsSettingsTests {
    @Test func anUntouchedActionIsEnabledAndAutomationIsNotPaused() throws {
        try withThrowawayDomain { domain in
            let settings = UserDefaultsSettings(suiteName: domain)
            #expect(settings.isActionEnabled(.shortcut))
            #expect(settings.isActionEnabled(ActionID(rawValue: "never-seen")))
            #expect(!settings.isAutomationPaused())
        }
    }

    @Test func choicesAreKeptPerActionAndOutliveTheInstance() throws {
        try withThrowawayDomain { domain in
            let settings = UserDefaultsSettings(suiteName: domain)
            settings.setAction(.scripts, enabled: false)
            settings.setAutomationPaused(true)

            let later = UserDefaultsSettings(suiteName: domain)
            #expect(!later.isActionEnabled(.scripts))
            #expect(later.isActionEnabled(.shortcut))
            #expect(later.isAutomationPaused())

            later.setAction(.scripts, enabled: true)
            later.setAutomationPaused(false)
            #expect(settings.isActionEnabled(.scripts))
            #expect(!settings.isAutomationPaused())
        }
    }

    @Test func differentDomainsDoNotShareChoices() throws {
        try withThrowawayDomain { first in
            try withThrowawayDomain { second in
                UserDefaultsSettings(suiteName: first).setAction(.scripts, enabled: false)
                #expect(UserDefaultsSettings(suiteName: second).isActionEnabled(.scripts))
            }
        }
    }
}

/// Runs `body` with a domain named by an absolute path in a temporary folder, so that its file
/// never reaches ~/Library/Preferences. A named domain cannot be cleaned up reliably: cfprefsd
/// may write its file again after the test has deleted it.
private func withThrowawayDomain(_ body: (String) throws -> Void) throws {
    let directory = try TemporaryDirectory()
    let domain = directory.file("GameHushContractTests.\(UUID().uuidString)").path
    try withExtendedLifetime(directory) {
        defer { UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain) }
        try body(domain)
    }
}

/// `InstanceLock` against a second, real process: `/usr/bin/lockf`, which uses flock(2). On
/// macOS flock and fcntl locks exclude each other, so this works whichever the lock uses.
@Suite(.timeLimit(.minutes(1)))
struct InstanceLockTests {
    private let directory: TemporaryDirectory
    private let lockFile: URL

    init() throws {
        directory = try TemporaryDirectory()
        lockFile = directory.file("instance.lock")
    }

    @Test func aFreeLockIsAcquired() throws {
        let lock = try InstanceLock.acquire(at: lockFile)
        #expect(lock != nil)
        withExtendedLifetime(lock) {}
    }

    @Test func anotherProcessCannotTakeAHeldLock() throws {
        let lock = try #require(try InstanceLock.acquire(at: lockFile))

        let lockf = Process()
        lockf.executableURL = URL(filePath: "/usr/bin/lockf")
        lockf.arguments = ["-k", "-s", "-t", "0", lockFile.path, "/usr/bin/true"]
        try lockf.run()
        lockf.waitUntilExit()

        #expect(lockf.terminationStatus == EX_TEMPFAIL, "lockf exited with \(lockf.terminationStatus)")
        withExtendedLifetime(lock) {}
    }

    @Test func aLockHeldByAnotherProcessIsRefusedUntilThatProcessExits() throws {
        // Holds the lock until its standard input closes. Gives up after 5 s if it cannot get it.
        let holder = Process()
        let input = Pipe()
        let output = Pipe()
        holder.executableURL = URL(filePath: "/usr/bin/lockf")
        holder.arguments = ["-k", "-t", "5", lockFile.path, "/bin/sh", "-c", "echo locked; exec /bin/cat"]
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        var inputOpen = true
        defer {
            if inputOpen { try? input.fileHandleForWriting.close() }
            holder.waitUntilExit()
        }

        let greeting = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        try #require(greeting.contains("locked"), "the other process could not take the lock")

        #expect(try InstanceLock.acquire(at: lockFile) == nil)

        try input.fileHandleForWriting.close()
        inputOpen = false
        holder.waitUntilExit()

        let lock = try InstanceLock.acquire(at: lockFile)
        #expect(lock != nil, "the lock was not free after the other process exited")
        withExtendedLifetime(lock) {}
    }
}
