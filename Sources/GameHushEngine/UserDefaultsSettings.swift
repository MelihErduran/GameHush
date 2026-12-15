import Foundation
import GameHushCore

/// Settings in the app's preferences domain.
public struct UserDefaultsSettings: SettingsStoring {
    private let suiteName: String?

    /// - Parameter suiteName: Nil for the app's own domain. Tests pass a throwaway name.
    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    // STUB: owned by the engine branch.
    public func isActionEnabled(_ id: ActionID) -> Bool { true }
    public func setAction(_ id: ActionID, enabled: Bool) {}
    public func isAutomationPaused() -> Bool { false }
    public func setAutomationPaused(_ paused: Bool) {}
}
