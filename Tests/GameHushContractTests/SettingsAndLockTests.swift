import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// `UserDefaultsSettings` in throwaway preferences domains, never the app's own.
@Suite struct UserDefaultsSettingsTests {
    @Test func anUntouchedActionIsEnabledAndAutomationIsNotPaused() {
        withThrowawayDomain { domain in
            let settings = UserDefaultsSettings(suiteName: domain)
            #expect(settings.isActionEnabled(.shortcut))
            #expect(settings.isActionEnabled(ActionID(rawValue: "never-seen")))
            #expect(!settings.isAutomationPaused())
        }
    }

    @Test func choicesAreKeptPerActionAndOutliveTheInstance() {
        withThrowawayDomain { domain in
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

    @Test func differentDomainsDoNotShareChoices() {
        withThrowawayDomain { first in
            withThrowawayDomain { second in
                UserDefaultsSettings(suiteName: first).setAction(.scripts, enabled: false)
                #expect(UserDefaultsSettings(suiteName: second).isActionEnabled(.scripts))
            }
        }
    }
}

/// Runs `body` with a new domain name, then deletes the domain and its file in
/// ~/Library/Preferences, also when the test fails. `removePersistentDomain` alone empties a
/// domain but leaves the file, and so does `defaults delete`.
private func withThrowawayDomain(_ body: (String) -> Void) {
    let domain = "GameHushContractTests.\(UUID().uuidString)"
    defer {
        let defaults = Process()
        defaults.executableURL = URL(filePath: "/usr/bin/defaults")
        defaults.arguments = ["delete", domain]
        defaults.standardError = FileHandle.nullDevice
        if (try? defaults.run()) != nil { defaults.waitUntilExit() }
        try? FileManager.default.removeItem(at: URL.libraryDirectory.appending(path: "Preferences/\(domain).plist"))
    }
    body(domain)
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
