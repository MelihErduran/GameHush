import GameHushActions
import GameHushCore
import GameHushDetection
import GameHushEngine

/// The one place where concrete types are chosen. Add a new Action to this list.
enum Composition {
    static func makeEngine(paths: AppPaths) -> any AutomationControlling {
        AutomationEngine(
            detector: NotifyGameModeDetector(),
            actions: [
                SpotlightShortcutAction(crashGuard: GuardProcess(sessionFile: paths.sessionFile)),
                HooksAction(paths: paths),
            ],
            store: FileSessionStore(fileURL: paths.sessionFile),
            settings: UserDefaultsSettings()
        )
    }
}
