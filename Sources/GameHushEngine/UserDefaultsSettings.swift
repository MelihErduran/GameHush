import Foundation
import GameHushCore

/// Settings in the app's preferences domain.
public struct UserDefaultsSettings: SettingsStoring {
    private let suiteName: String?

    /// - Parameter suiteName: Nil for the app's own domain. Tests pass a throwaway name.
    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    static let automationPausedKey = "automationPaused"

    static func enabledKey(for id: ActionID) -> String {
        "actionEnabled.\(id.rawValue)"
    }

    public func isActionEnabled(_ id: ActionID) -> Bool {
        // A missing value means the user never touched it.
        defaults.object(forKey: Self.enabledKey(for: id)) as? Bool ?? true
    }

    public func setAction(_ id: ActionID, enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey(for: id))
    }

    public func isAutomationPaused() -> Bool {
        defaults.bool(forKey: Self.automationPausedKey)
    }

    public func setAutomationPaused(_ paused: Bool) {
        defaults.set(paused, forKey: Self.automationPausedKey)
    }

    /// Looked up on each use rather than stored, because `UserDefaults` is not `Sendable`.
    private var defaults: UserDefaults {
        guard let suiteName else { return .standard }
        // Nil only for names UserDefaults refuses, such as the global domain.
        return UserDefaults(suiteName: suiteName) ?? .standard
    }
}
