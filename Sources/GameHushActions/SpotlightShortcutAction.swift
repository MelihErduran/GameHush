import Foundation
import GameHushCore

/// Turns the Spotlight keyboard shortcut off during a game.
///
/// It flips the live switch for symbolic hot key 64 in WindowServer. That change is never written
/// to disk and outlives the process that made it, so it is only made while `gamehush-guard` is
/// confirmed to be watching, and every change is read back. The Finder search window shortcut (65)
/// is left alone.
public struct SpotlightShortcutAction: Action {
    public static let id = ActionID(rawValue: "spotlight-shortcut")

    public let descriptor = ActionDescriptor(
        id: Self.id,
        title: "Disable Spotlight shortcut",
        pauseBehavior: .undoImmediately
    )
    private let crashGuard: any CrashGuarding
    private let hotKeys: any SymbolicHotKeySystem

    private static let hotKeyKey = "symbolicHotKey"
    /// The user's saved `enabled` flag at capture: "true", "false" or "missing".
    static let savedEnabledKey = "savedEnabled"
    static let noSavedSetting = "missing"
    static let guardLostMessage = "The Spotlight shortcut was turned back on because the safety helper stopped."

    public init(crashGuard: any CrashGuarding) {
        self.init(crashGuard: crashGuard, hotKeys: SkyLightHotKeys())
    }

    init(crashGuard: any CrashGuarding, hotKeys: any SymbolicHotKeySystem) {
        self.crashGuard = crashGuard
        self.hotKeys = hotKeys
    }

    public func captureState() async throws -> ActionSnapshot? {
        guard try hotKeys.isEnabled(.spotlightSearch) else {
            Log.actions.info("Spotlight shortcut is already off, so GameHush leaves it to the user")
            return nil
        }
        // The saved setting lets `deactivate` tell a choice made during the game from one that was
        // already saved, but not applied, before it.
        let saved = hotKeys.savedEnabledSetting(for: .spotlightSearch)
        return ActionSnapshot(values: [
            Self.hotKeyKey: String(SymbolicHotKey.spotlightSearch.rawValue),
            Self.savedEnabledKey: saved.map { String($0) } ?? Self.noSavedSetting,
        ])
    }

    public func activate(_ context: ActionContext) async throws {
        do {
            try await crashGuard.ensureRunning()
        } catch {
            throw SpotlightShortcutError.crashGuardNotRunning(detail: error.localizedDescription)
        }
        // The engine cancels an activation that is no longer wanted; skip the off-and-on flicker.
        try Task.checkCancellation()

        let code = try hotKeys.setEnabled(.spotlightSearch, false)
        guard try !hotKeys.isEnabled(.spotlightSearch) else {
            throw SpotlightShortcutError.didNotTurnOff(code: code)
        }
        Log.actions.info("Spotlight shortcut turned off (trigger \(context.trigger.rawValue, privacy: .public))")
    }

    public func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
        if hotKeys.savedEnabledSetting(for: .spotlightSearch) == false {
            if snapshot?.values[Self.savedEnabledKey] == "false" {
                // Saved as off while the shortcut was on, before the game: not a choice made since.
                Log.actions.notice("Spotlight shortcut was saved as off before the game too; turning it back on")
            } else {
                // The user switched it off in System Settings since GameHush turned it off. Also
                // the answer without a snapshot, or with one written before this value existed.
                Log.actions.notice("Spotlight shortcut is turned off in System Settings, so GameHush leaves it as it is")
                return
            }
        }
        // Only for the log, so a failure here must not keep the shortcut from being turned on. That is
        // done either way, in case WindowServer has yet to handle a request to turn it off that the
        // app sent just before it died.
        let wasOn = (try? hotKeys.isEnabled(.spotlightSearch)) ?? false
        let code: Int32
        do {
            code = try hotKeys.setEnabled(.spotlightSearch, true)
        } catch SpotlightShortcutError.unavailable(let detail) {
            // Without the switch, nothing in this login session can have turned the shortcut off:
            // the live state resets when the Mac restarts, which updating macOS requires.
            Log.actions.info("Nothing to restore: \(detail, privacy: .public)")
            return
        }
        guard try hotKeys.isEnabled(.spotlightSearch) else {
            throw SpotlightShortcutError.didNotTurnOn(code: code)
        }
        let change = wasOn ? "was already on" : "turned on"
        Log.actions.notice(
            "Spotlight shortcut \(change, privacy: .public) (trigger \(context.trigger.rawValue, privacy: .public))")
    }

    public func interruptions() -> AsyncStream<String> {
        let losses = crashGuard.losses()
        // The closure makes one element per call, so each call waits for the next loss.
        return AsyncStream {
            for await _ in losses { return Self.guardLostMessage }
            return nil
        }
    }
}

enum SpotlightShortcutError: LocalizedError, Equatable {
    case unavailable(detail: String)
    case crashGuardNotRunning(detail: String)
    case didNotTurnOff(code: Int32)
    case didNotTurnOn(code: Int32)

    var errorDescription: String? {
        switch self {
        case .unavailable(let detail):
            "This version of macOS does not let GameHush switch the Spotlight shortcut (\(detail))."
        case .crashGuardNotRunning(let detail):
            "The Spotlight shortcut was left on because the safety helper is not running: \(detail)"
        case .didNotTurnOff(let code):
            "macOS did not turn the Spotlight shortcut off\(Self.suffix(code))."
        case .didNotTurnOn(let code):
            "macOS did not turn the Spotlight shortcut back on\(Self.suffix(code))."
        }
    }

    private static func suffix(_ code: Int32) -> String {
        code == 0 ? "" : " (error \(code))"
    }
}
