import Foundation
import Testing

@testable import GameHushActions

/// Runs the real preference reader against a throwaway domain, written by `/usr/bin/defaults` in
/// another process the way System Settings would. The real shortcut domain is never touched.
@Suite struct SymbolicHotKeyPreferencesTests {
    private let domain = "io.github.meliherduran.GameHush.tests.\(UUID().uuidString)"
    private var preferences: SymbolicHotKeyPreferences { SymbolicHotKeyPreferences(domain: domain) }

    /// Replaces the whole domain from another process.
    private func importDomain(_ contents: [String: Any]) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "domain.plist")
        try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0).write(to: file)
        try runDefaults(["import", domain, file.path])
    }

    private func runDefaults(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/defaults")
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "defaults \(arguments.joined(separator: " "))")
    }

    private func withThrowawayDomain(_ body: () throws -> Void) throws {
        defer { try? runDefaults(["delete", domain]) }
        try body()
    }

    private static func hotKeys(_ entry64: [String: Any]?) -> [String: Any] {
        var all: [String: Any] = ["65": ["enabled": false]]
        all["64"] = entry64
        return ["AppleSymbolicHotKeys": all]
    }

    @Test func noDomainMeansNoSavedSetting() {
        #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == nil)
    }

    @Test func readsTheSavedFlag() throws {
        try withThrowawayDomain {
            try importDomain(Self.hotKeys(["enabled": false, "value": ["type": "standard"]]))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == false)
        }
    }

    @Test func missingEntryOrFlagMeansNoSavedSetting() throws {
        try withThrowawayDomain {
            try importDomain(Self.hotKeys(nil))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == nil)
            try importDomain(Self.hotKeys(["value": ["type": "standard"]]))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == nil)
        }
    }

    @Test func integerZeroCountsAsOff() throws {
        try withThrowawayDomain {
            try importDomain(Self.hotKeys(["enabled": 0]))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == false)
        }
    }

    /// The app runs for days; a value cached at an earlier read must not hide a later change.
    @Test func seesChangesMadeByAnotherProcessAfterAnEarlierRead() throws {
        try withThrowawayDomain {
            try importDomain(Self.hotKeys(["enabled": true]))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == true)
            try importDomain(Self.hotKeys(["enabled": false]))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == false)
            try importDomain(Self.hotKeys(nil))
            #expect(preferences.savedEnabledSetting(for: .spotlightSearch) == nil)
        }
    }
}
