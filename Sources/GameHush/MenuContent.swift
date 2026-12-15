import AppKit
import SwiftUI

struct MenuBarIcon: View {
    let model: MenuModel

    var body: some View {
        let presentation = model.presentation
        // The same label `MenuBarExtra(_:systemImage:)` makes, whose title Apple documents as the
        // accessibility label. A view rather than that initializer, so that it follows the model.
        Label(presentation.accessibilityLabel, systemImage: presentation.icon.symbolName)
    }
}

struct MenuContent: View {
    let model: MenuModel

    var body: some View {
        let presentation = model.presentation

        Text(presentation.headline)
        ForEach(presentation.details, id: \.self) { Text($0) }

        Divider()

        Section("While Game Mode is on") {
            ForEach(presentation.actions) { action in
                Toggle(action.title, isOn: Binding(
                    get: { action.isEnabled },
                    set: { model.setAction(action.id, enabled: $0) }
                ))
                if let error = action.error {
                    WarningLine(error)
                }
            }
        }

        Divider()

        Toggle("Pause automation", isOn: Binding(
            get: { presentation.isAutomationPaused },
            set: { model.setAutomationPaused($0) }
        ))
        Button("Restore everything now") { model.restoreEverything() }

        Divider()

        Button("Open hooks folder") { model.openHooksFolder() }
        if let error = model.hooksFolderError {
            WarningLine(error)
        }
        LaunchAtLoginItems(model: model)

        Divider()

        QuitButton()
    }
}

private struct LaunchAtLoginItems: View {
    let model: MenuModel

    var body: some View {
        let state = model.launchAtLogin
        Toggle("Launch at login", isOn: Binding(
            get: { state.isOn },
            set: { model.setLaunchAtLogin($0) }
        ))
        .disabled(state == .unavailable)
        switch state {
        case .unavailable:
            Text("Only works from GameHush.app")
        case .needsApproval:
            Button("Allow in Login Items Settings…") { model.openLoginItemsSettings() }
        case .on, .off:
            EmptyView()
        }
        if let error = model.launchAtLoginError {
            WarningLine(error)
        }
    }
}

/// Shown instead of the usual menu when this copy could not safely start. See `AppDelegate`.
struct StartupFailedMenu: View {
    let reason: String

    var body: some View {
        Text("GameHush could not start")
        Text(reason)
        Divider()
        QuitButton()
    }
}

private struct WarningLine: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
    }
}

private struct QuitButton: View {
    var body: some View {
        // Goes through applicationShouldTerminate, which restores everything first.
        Button("Quit GameHush") { AppDelegate.quit() }
            .keyboardShortcut("q")
    }
}
