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
        // Undoing needs nothing beyond knowing the shortcut was on. The value makes session.json
        // readable in bug reports.
        return ActionSnapshot(values: ["symbolicHotKey": String(SymbolicHotKey.spotlightSearch.rawValue)])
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
            // The user switched it off in System Settings since GameHush turned it off.
            Log.actions.info("Spotlight shortcut is turned off in System Settings, so it stays off")
            return
        }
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
        Log.actions.info("Spotlight shortcut turned on (trigger \(context.trigger.rawValue, privacy: .public))")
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
