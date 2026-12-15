import Foundation
import GameHushCore

/// What the menu and its icon show for an `EngineStatus`. Free of SwiftUI so that it can be tested.
struct MenuPresentation: Equatable {
    enum Icon: Equatable {
        case idle
        case active
        /// Game Mode is paused, automation is paused, or the engine is held until the next game.
        case paused
        /// An action reported an error. Wins over the others, because the menu bar is the only
        /// place the user looks without being asked to.
        case attention

        var symbolName: String {
            switch self {
            case .idle: "gamecontroller"
            case .active: "gamecontroller.fill"
            case .paused: "pause.circle"
            case .attention: "exclamationmark.triangle"
            }
        }
    }

    struct ActionRow: Identifiable, Equatable {
        var id: ActionID
        var title: String
        var isEnabled: Bool
        var error: String?
    }

    var icon: Icon
    var accessibilityLabel: String
    /// First line of the menu: Game Mode and the game, if any.
    var headline: String
    /// Lines under the headline, such as "Automation is paused".
    var details: [String]
    /// In the engine's order.
    var actions: [ActionRow]
    var isAutomationPaused: Bool

    init(_ status: EngineStatus) {
        var details: [String] = []
        switch status.gameMode {
        case .inactive:
            headline = "Game Mode off"
        case .active(let game):
            headline = Self.line("Game Mode on", game: game)
        case .paused(let game):
            headline = Self.line("Game Mode paused", game: game)
            details.append("The game is not in front")
        }
        if status.isAutomationPaused {
            details.append("Automation is paused")
        }
        if status.isHeldUntilNextGame {
            details.append("Restored until the next game")
        }
        self.details = details

        actions = status.actions.map {
            ActionRow(id: $0.id, title: $0.descriptor.title, isEnabled: $0.isEnabled, error: $0.lastError)
        }
        isAutomationPaused = status.isAutomationPaused

        if actions.contains(where: { $0.error != nil }) {
            icon = .attention
            accessibilityLabel = "GameHush, needs attention"
        } else if status.isAutomationPaused {
            icon = .paused
            accessibilityLabel = "GameHush, automation paused"
        } else if status.isHeldUntilNextGame {
            icon = .paused
            accessibilityLabel = "GameHush, restored until the next game"
        } else {
            switch status.gameMode {
            case .inactive:
                icon = .idle
                accessibilityLabel = "GameHush, idle"
            case .active:
                icon = .active
                accessibilityLabel = "GameHush, Game Mode on"
            case .paused:
                icon = .paused
                accessibilityLabel = "GameHush, Game Mode paused"
            }
        }
    }

    /// The game's name exactly as reported, even an unhelpful one such as `java`. Only a missing or
    /// blank name is left out.
    private static func line(_ prefix: String, game: GameIdentity?) -> String {
        guard let name = game?.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return prefix
        }
        return "\(prefix): \(name)"
    }
}
