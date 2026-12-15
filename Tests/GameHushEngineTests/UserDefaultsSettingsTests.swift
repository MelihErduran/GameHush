import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

@Suite struct UserDefaultsSettingsTests {
    /// A throwaway domain of its own per test, so that parallel runs cannot disturb each other.
    ///
    /// Named by an absolute path, so that its file lives in a temporary folder instead of
    /// ~/Library/Preferences. A named domain cannot be cleaned up reliably: cfprefsd writes an empty
    /// file for it some time after `removePersistentDomain`, sometimes only when the test process
    /// exits, after the test has already deleted the file.
    private func withSettings(_ body: (UserDefaultsSettings) throws -> Void) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = directory.appending(path: "GameHushEngineTests.\(UUID().uuidString)").path
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        try body(UserDefaultsSettings(suiteName: suite))
    }

    @Test func untouchedActionsAreEnabledAndAutomationRuns() throws {
        try withSettings { settings in
            #expect(settings.isActionEnabled(ActionID(rawValue: "anything")))
            #expect(settings.isAutomationPaused() == false)
        }
    }

    @Test func remembersChoices() throws {
        try withSettings { settings in
            let id = ActionID(rawValue: "spotlight-shortcut")
            settings.setAction(id, enabled: false)
            #expect(settings.isActionEnabled(id) == false)
            #expect(settings.isActionEnabled(ActionID(rawValue: "hooks")))
            settings.setAction(id, enabled: true)
            #expect(settings.isActionEnabled(id))

            settings.setAutomationPaused(true)
            #expect(settings.isAutomationPaused())
            settings.setAutomationPaused(false)
            #expect(settings.isAutomationPaused() == false)
        }
    }
}
