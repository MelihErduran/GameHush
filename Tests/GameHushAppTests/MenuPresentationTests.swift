import GameHushCore
import Testing

@testable import GameHush

@Suite struct MenuPresentationTests {
    private let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 42)

    private func action(_ id: String, _ title: String, enabled: Bool = true, error: String? = nil) -> ActionStatus {
        ActionStatus(
            descriptor: ActionDescriptor(id: ActionID(rawValue: id), title: title, pauseBehavior: .undoImmediately),
            isEnabled: enabled,
            lastError: error
        )
    }

    @Test func idle() {
        let menu = MenuPresentation(EngineStatus(gameMode: .inactive))
        #expect(menu.headline == "Game Mode off")
        #expect(menu.details.isEmpty)
        #expect(menu.icon == .idle)
        #expect(menu.accessibilityLabel == "GameHush, idle")
    }

    @Test func activeWithGame() {
        let menu = MenuPresentation(EngineStatus(gameMode: .active(game)))
        #expect(menu.headline == "Game Mode on: Example")
        #expect(menu.details.isEmpty)
        #expect(menu.icon == .active)
        #expect(menu.accessibilityLabel == "GameHush, Game Mode on")
    }

    @Test func activeWithoutGame() {
        let menu = MenuPresentation(EngineStatus(gameMode: .active(nil)))
        #expect(menu.headline == "Game Mode on")
        #expect(menu.icon == .active)
    }

    @Test func gameWithoutBundleShowsItsNameAsItIs() {
        let java = GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 7)
        #expect(MenuPresentation(EngineStatus(gameMode: .active(java))).headline == "Game Mode on: java")
    }

    @Test func blankGameNameIsLeftOut() {
        let blank = GameIdentity(bundleIdentifier: nil, name: "  ", processIdentifier: 7)
        #expect(MenuPresentation(EngineStatus(gameMode: .active(blank))).headline == "Game Mode on")
    }

    @Test func pausedBecauseThePlayerSwitchedAway() {
        let menu = MenuPresentation(EngineStatus(gameMode: .paused(game)))
        #expect(menu.headline == "Game Mode paused: Example")
        #expect(menu.details == ["The game is not in front"])
        #expect(menu.icon == .paused)
        #expect(menu.accessibilityLabel == "GameHush, Game Mode paused")
    }

    @Test func pausedWithoutGame() {
        let menu = MenuPresentation(EngineStatus(gameMode: .paused(nil)))
        #expect(menu.headline == "Game Mode paused")
        #expect(menu.icon == .paused)
    }

    @Test func heldUntilTheNextGame() {
        let menu = MenuPresentation(EngineStatus(gameMode: .active(game), isHeldUntilNextGame: true))
        #expect(menu.headline == "Game Mode on: Example")
        #expect(menu.details == ["Restored until the next game"])
        #expect(menu.icon == .paused)
        #expect(menu.accessibilityLabel == "GameHush, restored until the next game")
    }

    @Test(arguments: [GameModeState.inactive, .active(nil), .paused(nil)])
    func automationPaused(gameMode: GameModeState) {
        let menu = MenuPresentation(EngineStatus(gameMode: gameMode, isAutomationPaused: true))
        #expect(menu.details.contains("Automation is paused"))
        #expect(menu.isAutomationPaused)
        #expect(menu.icon == .paused)
        #expect(menu.accessibilityLabel == "GameHush, automation paused")
    }

    @Test func automationNotPaused() {
        #expect(!MenuPresentation(EngineStatus()).isAutomationPaused)
    }

    @Test func actionRowsFollowTheEngineList() {
        let status = EngineStatus(actions: [
            action("spotlight-shortcut", "Disable Spotlight shortcut"),
            action("hooks", "Run my scripts", enabled: false),
            action("contributed", "Something new"),
        ])
        let rows = MenuPresentation(status).actions
        #expect(rows.map(\.id.rawValue) == ["spotlight-shortcut", "hooks", "contributed"])
        #expect(rows.map(\.title) == ["Disable Spotlight shortcut", "Run my scripts", "Something new"])
        #expect(rows.map(\.isEnabled) == [true, false, true])
        #expect(rows.allSatisfy { $0.error == nil })
    }

    @Test func actionWithError() {
        let status = EngineStatus(gameMode: .active(game), actions: [
            action("spotlight-shortcut", "Disable Spotlight shortcut"),
            action("hooks", "Run my scripts", error: "Script 10-chat.sh failed (exit 1)"),
        ])
        let menu = MenuPresentation(status)
        #expect(menu.actions.map(\.error) == [nil, "Script 10-chat.sh failed (exit 1)"])
        #expect(menu.icon == .attention)
        #expect(menu.accessibilityLabel == "GameHush, needs attention")
        #expect(menu.headline == "Game Mode on: Example")
    }

    @Test func errorOnADisabledActionStillShows() {
        let status = EngineStatus(actions: [action("hooks", "Run my scripts", enabled: false, error: "Could not restore")])
        #expect(MenuPresentation(status).icon == .attention)
    }

    @Test func iconsAreDistinct() {
        let icons: [MenuPresentation.Icon] = [.idle, .active, .paused, .attention]
        #expect(Set(icons.map(\.symbolName)).count == icons.count)
    }
}
