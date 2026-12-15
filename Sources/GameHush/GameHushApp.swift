import SwiftUI

// STUB: owned by the UI branch.
@main
struct GameHushApp: App {
    var body: some Scene {
        MenuBarExtra("GameHush", systemImage: "gamecontroller") {
            Button("Quit GameHush") { NSApplication.shared.terminate(nil) }
        }
    }
}
