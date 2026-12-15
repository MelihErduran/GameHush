import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

@Suite struct UserDefaultsSettingsTests {
    /// A fixed name per test, emptied before and after, so repeated runs leave at most one empty
    /// file in ~/Library/Preferences rather than one per run.
    private func withSettings(suite: String, _ body: (UserDefaultsSettings) -> Void) {
        let suite = "GameHushEngineTests.\(suite)"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        body(UserDefaultsSettings(suiteName: suite))
    }

    @Test func untouchedActionsAreEnabledAndAutomationRuns() {
        withSettings(suite: "defaults") { settings in
            #expect(settings.isActionEnabled(ActionID(rawValue: "anything")))
            #expect(settings.isAutomationPaused() == false)
        }
    }

    @Test func remembersChoices() {
        withSettings(suite: "choices") { settings in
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
