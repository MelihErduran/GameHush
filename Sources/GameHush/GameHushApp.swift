import SwiftUI

@main
struct GameHushApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        // A plain menu rather than a window: every control here is a command or an on/off choice,
        // which a menu shows as items and checkmarks with keyboard navigation, VoiceOver and
        // closing on click built in. The only longer text is an error, which the engine keeps short.
        MenuBarExtra {
            switch appDelegate.launch {
            case .running(let model):
                MenuContent(model: model)
            case .failed(let reason):
                StartupFailedMenu(reason: reason)
            }
        } label: {
            switch appDelegate.launch {
            case .running(let model):
                MenuBarIcon(model: model)
            case .failed:
                Label("GameHush could not start", systemImage: MenuPresentation.Icon.attention.symbolName)
            }
        }
        .menuBarExtraStyle(.menu)
    }
}
