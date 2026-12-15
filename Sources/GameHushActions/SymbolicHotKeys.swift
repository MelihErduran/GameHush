import CoreFoundation
import Darwin
import Foundation

/// The system-wide shortcuts GameHush may switch. Only Spotlight search for now; Finder's search
/// window (65) is deliberately absent so that nothing can touch it by mistake.
enum SymbolicHotKey: Int32, Sendable {
    /// "Show Spotlight search", Command-Space unless the user changed it.
    case spotlightSearch = 64
}

/// The macOS calls behind `SpotlightShortcutAction`. Tests replace them, so that running the test
/// suite can never change a machine's real shortcut.
protocol SymbolicHotKeySystem: Sendable {
    /// The live state that WindowServer applies right now.
    func isEnabled(_ hotKey: SymbolicHotKey) throws -> Bool
    /// Changes the live state only; nothing is written to disk. Returns the CGError code, which
    /// callers treat as a hint: only reading the state back tells whether the change took effect.
    func setEnabled(_ hotKey: SymbolicHotKey, _ enabled: Bool) throws -> Int32
    /// The `enabled` flag the user saved in System Settings, read fresh rather than from this
    /// process's cache. Nil when there is no saved entry, or the entry has no such flag.
    func savedEnabledSetting(for hotKey: SymbolicHotKey) -> Bool?
}

/// SkyLight's private symbolic hot key calls. They are looked up at run time, so that a macOS
/// without them makes the action unavailable instead of stopping the app from launching.
struct SkyLightHotKeys: SymbolicHotKeySystem {
    private typealias SetEnabledFunction = @convention(c) (Int32, Bool) -> Int32
    private typealias IsEnabledFunction = @convention(c) (Int32) -> Bool

    private struct Functions: Sendable {
        let setEnabled: SetEnabledFunction
        let isEnabled: IsEnabledFunction
    }

    private static let functions: Result<Functions, SpotlightShortcutError> = {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        // Never closed: the functions are used for the life of the process.
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            return .failure(.unavailable(detail: "SkyLight could not be loaded"))
        }
        guard let setEnabled = dlsym(handle, "CGSSetSymbolicHotKeyEnabled"),
            let isEnabled = dlsym(handle, "CGSIsSymbolicHotKeyEnabled")
        else {
            return .failure(.unavailable(detail: "SkyLight has no symbolic hot key switch"))
        }
        return .success(
            Functions(
                setEnabled: unsafeBitCast(setEnabled, to: SetEnabledFunction.self),
                isEnabled: unsafeBitCast(isEnabled, to: IsEnabledFunction.self)
            ))
    }()

    private let preferences: SymbolicHotKeyPreferences

    init(preferences: SymbolicHotKeyPreferences = .system) {
        self.preferences = preferences
    }

    /// Throws `SpotlightShortcutError.unavailable` when this macOS lacks the calls.
    static func checkAvailable() throws {
        _ = try functions.get()
    }

    func isEnabled(_ hotKey: SymbolicHotKey) throws -> Bool {
        try Self.functions.get().isEnabled(hotKey.rawValue)
    }

    func setEnabled(_ hotKey: SymbolicHotKey, _ enabled: Bool) throws -> Int32 {
        try Self.functions.get().setEnabled(hotKey.rawValue, enabled)
    }

    func savedEnabledSetting(for hotKey: SymbolicHotKey) -> Bool? {
        preferences.savedEnabledSetting(for: hotKey)
    }
}

/// Reads, and never writes, the domain where System Settings saves keyboard shortcuts.
struct SymbolicHotKeyPreferences: Sendable {
    static let system = SymbolicHotKeyPreferences(domain: "com.apple.symbolichotkeys")

    /// Tests pass a throwaway domain.
    let domain: String

    func savedEnabledSetting(for hotKey: SymbolicHotKey) -> Bool? {
        let domain = domain as CFString
        // The app runs for days and must see a change made in System Settings since its last read.
        // On macOS 27 a plain read already does (SymbolicHotKeyPreferencesTests checks it), but
        // synchronizing is the documented way to get the latest values. It has nothing to write:
        // GameHush never sets anything in this domain.
        CFPreferencesAppSynchronize(domain)
        guard let all = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain) as? [String: Any],
            let entry = all[String(hotKey.rawValue)] as? [String: Any]
        else { return nil }
        return (entry["enabled"] as? NSNumber)?.boolValue
    }
}
