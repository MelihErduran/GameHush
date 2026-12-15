import GameHushCore
import Testing

@testable import GameHushDetection

private let ownPID: Int32 = 500
private let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 101)
private let otherGame = GameIdentity(bundleIdentifier: "com.example.other", name: "Other", processIdentifier: 102)
private let java = GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 103)
private let finder = GameIdentity(bundleIdentifier: "com.apple.finder", name: "Finder", processIdentifier: 104)
private let browser = GameIdentity(bundleIdentifier: "com.example.browser", name: "Browser", processIdentifier: 105)
private let launcher = GameIdentity(bundleIdentifier: "com.example.launcher", name: "Launcher", processIdentifier: 106)
private let gameHush = GameIdentity(bundleIdentifier: AppInfo.bundleIdentifier, name: "GameHush", processIdentifier: ownPID)

/// A pretend Mac: what gamepolicyd reports, which app is in front and which processes exist.
/// Each method mirrors one way the live detector reads the state.
private struct FakeMac {
    var resolver = GameModeResolver(ownProcessIdentifier: ownPID, ownBundleIdentifier: AppInfo.bundleIdentifier)
    var notifyState: UInt64? = 0
    var frontmost: GameIdentity? = finder
    var running: Set<Int32> = [ownPID, finder.processIdentifier]
    /// Processes with a window covering a whole screen.
    var covering: Set<Int32> = []
    private(set) var windowChecks = 0
    /// Milliseconds until the second look, counted as the live detector does. Nil while none is due.
    private(set) var secondLookDue: Int?

    /// gamepolicyd posts a state, possibly the same one again.
    mutating func post(_ state: UInt64) -> GameModeState? {
        notifyState = state
        return read(.posted)
    }

    /// A read without a notification from gamepolicyd: start, wake, the timer or `refresh()`.
    mutating func recheck() -> GameModeState? {
        read(.other)
    }

    /// An app comes to the front and NSWorkspace says so.
    mutating func switchTo(_ app: GameIdentity?) -> GameModeState? {
        if let app {
            running.insert(app.processIdentifier)
        }
        frontmost = app
        return read(.appSwitch)
    }

    /// Lets time pass and returns what the second look reports, if it comes due.
    mutating func wait(_ milliseconds: Int) -> GameModeState? {
        guard let due = secondLookDue else { return nil }
        guard due <= milliseconds else {
            secondLookDue = due - milliseconds
            return nil
        }
        secondLookDue = nil
        return read(.secondLook)
    }

    mutating func launch(_ app: GameIdentity) {
        running.insert(app.processIdentifier)
        frontmost = app
    }

    /// The process ends and the detector hears of it from an app termination or the timer.
    mutating func exit(_ app: GameIdentity) -> GameModeState? {
        running.remove(app.processIdentifier)
        if frontmost == app {
            frontmost = finder
        }
        return recheck()
    }

    private mutating func read(_ trigger: ReadTrigger) -> GameModeState? {
        let front = frontmost
        let alive = running
        let covers = covering
        var checks = 0
        defer {
            windowChecks += checks
            if !resolver.awaitsSecondLook {
                secondLookDue = nil
            } else if secondLookDue == nil || trigger.restartsSecondLook {
                secondLookDue = 1000
            }
        }
        return resolver.update(
            PolicyState(notifyState: notifyState),
            trigger: trigger,
            frontmost: { front },
            coversScreen: {
                checks += 1
                return covers.contains($0)
            },
            isRunning: { alive.contains($0) }
        )
    }
}

/// A Mac where `game` is in front and full screen, and Game Mode is on for it.
private func playing(_ app: GameIdentity = game) -> FakeMac {
    var mac = FakeMac()
    _ = mac.recheck()
    mac.launch(app)
    _ = mac.post(2)
    #expect(mac.post(1) == .active(nil))
    #expect(mac.wait(1000) == .active(app))
    return mac
}

/// A Mac where the player has just come back to `game` from a pause. The second look is still due.
private func returning(to app: GameIdentity = game) -> FakeMac {
    var mac = playing(app)
    #expect(mac.switchTo(finder) == nil)
    #expect(mac.post(2) == .paused(app))
    #expect(mac.switchTo(app) == nil)
    #expect(mac.post(1) == .active(app), "named at once: it is the game settled before")
    return mac
}

@Suite("Raw notification state")
struct PolicyStateTests {
    @Test(arguments: [
        (UInt64?.some(0), PolicyState.off),
        (1, .on),
        (2, .paused),
        (3, .off),
        (UInt64.max, .off),
        (nil, .off),
    ])
    func onlyOneIsOnAndOnlyTwoIsPaused(raw: UInt64?, expected: PolicyState) {
        #expect(PolicyState(notifyState: raw) == expected)
    }
}

@Suite("Game Mode decisions")
struct GameModeResolverTests {
    @Test func yieldsTheCurrentStateFirstThenOnlyChanges() {
        var mac = FakeMac()
        #expect(mac.recheck() == .inactive)
        #expect(mac.recheck() == nil)
        #expect(mac.post(0) == nil)
    }

    // MARK: An "on" that was not just posted

    @Test func aStaleOnAtStartWithAnOrdinaryAppInFrontStaysInactive() {
        var mac = FakeMac()
        mac.notifyState = 1
        #expect(mac.recheck() == .inactive, "Finder never exits, so it must not be taken for the game")
        mac.launch(otherGame)
        #expect(mac.recheck() == nil, "an app switch to a windowed app confirms nothing")
        mac.frontmost = gameHush
        mac.covering = [ownPID]
        #expect(mac.recheck() == nil, "GameHush itself never counts")
        #expect(mac.resolver.needsPolling == false)
    }

    @Test func anOnAtStartWithAWindowCoveringTheScreenIsActive() {
        var mac = FakeMac()
        mac.launch(game)
        mac.covering = [game.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(game))
        #expect(mac.recheck() == nil)
        mac.frontmost = finder
        #expect(mac.post(2) == .paused(game))
    }

    /// At start the game may still be moving to its full-screen Space.
    @Test func anOnAtStartIsConfirmedByALaterRecheck() {
        var mac = FakeMac()
        mac.launch(game)
        mac.notifyState = 1
        #expect(mac.recheck() == .inactive)
        mac.covering = [game.processIdentifier]
        #expect(mac.recheck() == .active(game))
    }

    @Test func anOnThatWasOnlyReadEndsWhenTheAppInFrontNoLongerCoversAScreen() {
        var mac = FakeMac()
        mac.launch(browser)
        mac.covering = [browser.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(browser))
        mac.covering = []
        #expect(mac.recheck() == .inactive, "the browser left full screen but is still running")
        #expect(mac.resolver.needsPolling == false)
        #expect(mac.secondLookDue == nil)
    }

    @Test(arguments: [finder, otherGame, gameHush, nil])
    func anOnThatWasOnlyReadEndsWhenTheAppCoveringTheScreenIsNotInFront(next: GameIdentity?) {
        var mac = FakeMac()
        mac.launch(browser)
        mac.covering = [browser.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(browser))
        #expect(mac.switchTo(next) == .inactive)
        #expect(mac.switchTo(browser) == .active(browser))
    }

    @Test func anOnThatWasOnlyReadFollowsTheAppCoveringTheScreen() {
        var mac = FakeMac()
        mac.launch(browser)
        mac.covering = [browser.processIdentifier, game.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(browser))
        #expect(mac.switchTo(game) == .active(game))
        #expect(mac.exit(game) == .inactive)
        #expect(mac.switchTo(browser) == nil, "the exit shows that the reading is stale")
    }

    @Test func aPostedOnMakesASessionThatNeedsNoWindow() {
        var mac = FakeMac()
        mac.launch(game)
        mac.covering = [game.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(game))
        #expect(mac.post(1) == nil)
        mac.covering = []
        #expect(mac.recheck() == nil)
        #expect(mac.wait(1000) == nil)
        #expect(mac.recheck() == nil)
    }

    @Test func aPauseAfterAnOnThatWasOnlyReadStaysAPause() {
        var mac = FakeMac()
        mac.launch(game)
        mac.covering = [game.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(game))
        #expect(mac.post(2) == .paused(game))
        mac.covering = []
        #expect(mac.switchTo(finder) == nil)
        #expect(mac.recheck() == nil)
        mac.frontmost = game
        #expect(mac.post(1) == .active(game))
        #expect(mac.exit(game) == .inactive)
    }

    @Test func theAppSwitchMayBeReadBeforeThePauseThatFollowsIt() {
        var mac = FakeMac()
        mac.launch(game)
        mac.covering = [game.processIdentifier]
        mac.notifyState = 1
        #expect(mac.recheck() == .active(game))
        #expect(mac.switchTo(finder) == .inactive)
        #expect(mac.post(2) == .paused(nil))
        #expect(mac.switchTo(game) == nil)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))
    }

    @Test func aPostedOnNeedsNoWindowCheck() {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(game)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))
        #expect(mac.recheck() == nil)
        #expect(mac.windowChecks == 0)
    }

    @Test func aStaleOnAtStartGivesWayToTheNextGame() {
        var mac = FakeMac()
        mac.notifyState = 1
        #expect(mac.recheck() == .inactive)
        mac.launch(game)
        #expect(mac.post(2) == .paused(nil))
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))
    }

    @Test func aConfirmedSessionDoesNotCheckWindowsAgain() {
        var mac = playing()
        mac.frontmost = finder
        #expect(mac.recheck() == nil)
        #expect(mac.windowChecks == 0)
    }

    @Test func startingDuringAPauseDoesNotGuessTheGame() {
        var mac = FakeMac()
        mac.running.insert(game.processIdentifier)
        mac.notifyState = 2
        #expect(mac.recheck() == .paused(nil))
    }

    /// The sequence measured in the "switch" run: gamepolicyd posts a pause as soon as the game
    /// launches, "on" in full screen, a pause when the player switches away, and so on.
    @Test func followsAWholeSessionWithAPause() {
        var mac = FakeMac()
        #expect(mac.recheck() == .inactive)

        mac.launch(game)
        #expect(mac.post(2) == .paused(nil), "the app in front during a pause is never taken for the game")
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))

        mac.frontmost = finder
        #expect(mac.recheck() == nil, "the activation is read before gamepolicyd's pause arrives")
        #expect(mac.post(2) == .paused(game), "the game keeps its name while Finder is in front")

        mac.frontmost = game
        #expect(mac.recheck() == nil)
        #expect(mac.post(1) == .active(game))

        #expect(mac.post(2) == .paused(game))
        #expect(mac.exit(game) == .inactive)
        #expect(mac.post(0) == nil)
    }

    @Test func ignoresDuplicateReadingsAndPosts() {
        var mac = playing()
        #expect(mac.recheck() == nil)
        #expect(mac.post(1) == nil)
        mac.frontmost = gameHush
        #expect(mac.post(1) == nil, "GameHush in front does not replace the known game")
        mac.frontmost = finder
        #expect(mac.post(2) == .paused(game))
        #expect(mac.post(2) == nil)
        #expect(mac.recheck() == nil)
    }

    // MARK: Missed "off"

    @Test(arguments: [UInt64(1), 2])
    func theGameExitingEndsGameModeWhenGamepolicydMissesOff(stuckAt stale: UInt64) {
        var mac = playing()
        if stale == 2 {
            mac.frontmost = finder
            #expect(mac.post(2) == .paused(game))
        }
        #expect(mac.exit(game) == .inactive)
        #expect(mac.notifyState == stale)
        #expect(mac.recheck() == nil, "the stale state does not come back on its own")
        mac.frontmost = otherGame
        mac.running.insert(otherGame.processIdentifier)
        mac.covering = [otherGame.processIdentifier]
        #expect(mac.recheck() == nil, "an app switch alone is not a new game, even one covering the screen")
        #expect(mac.resolver.needsPolling == false)
    }

    @Test func theExitMayBeNoticedBeforeThePauseThatFollowsIt() {
        var mac = playing()
        #expect(mac.exit(game) == .inactive)
        #expect(mac.post(2) == nil, "the pause posted for the exit must not revive the dead game")
        #expect(mac.post(0) == nil)
    }

    @Test(arguments: [UInt64(1), 2], [true, false])
    func theNextGameIsDetectedAfterAMissedOff(stuckAt stale: UInt64, nextPostsPauseFirst: Bool) {
        var mac = playing()
        if stale == 2 {
            mac.frontmost = finder
            _ = mac.post(2)
        }
        #expect(mac.exit(game) == .inactive)

        mac.launch(otherGame)
        if nextPostsPauseFirst {
            #expect(mac.post(2) == nil, "still inactive: no game is known to be running")
        }
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(otherGame))
        mac.frontmost = finder
        #expect(mac.post(2) == .paused(otherGame))
        #expect(mac.exit(otherGame) == .inactive)
    }

    @Test func aNewOnWithNothingNameableInFrontAfterAMissedOffIsAnUnknownGame() {
        var mac = playing()
        #expect(mac.exit(game) == .inactive)
        mac.frontmost = gameHush
        #expect(mac.post(1) == .active(nil))
    }

    // MARK: Identity

    @Test func aGameWithoutABundleIdentifierIsNamedAndWatchedByPID() {
        var mac = playing(java)
        mac.frontmost = finder
        #expect(mac.post(2) == .paused(java))
        #expect(mac.exit(java) == .inactive)
    }

    @Test(arguments: [
        gameHush,
        GameIdentity(bundleIdentifier: AppInfo.bundleIdentifier, name: "GameHush", processIdentifier: 600),
        GameIdentity(bundleIdentifier: nil, name: "self", processIdentifier: ownPID),
        GameIdentity(bundleIdentifier: "com.example.broken", name: "Broken", processIdentifier: -1),
        nil,
    ])
    func anUnknownGameIsReportedWithoutAName(inFront front: GameIdentity?) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.running.insert(game.processIdentifier)
        mac.frontmost = front
        #expect(mac.post(1) == .active(nil))
        #expect(mac.post(2) == .paused(nil))
        #expect(mac.recheck() == nil)
        #expect(mac.post(0) == .inactive)
    }

    @Test func anUnknownGameIsNamedAtTheNextOnButNotByAnAppSwitch() {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.running.insert(game.processIdentifier)
        mac.frontmost = gameHush
        #expect(mac.post(1) == .active(nil))
        mac.frontmost = finder
        #expect(mac.recheck() == nil, "Finder may be in front for a moment before the pause arrives")
        #expect(mac.post(2) == .paused(nil))
        mac.frontmost = game
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))
    }

    @Test func aGameAlreadyGoneWhenNamedIsNotActive() {
        var mac = FakeMac()
        #expect(mac.recheck() == .inactive)
        mac.frontmost = game
        #expect(mac.post(1) == nil, "stays inactive")
        #expect(mac.resolver.current == .inactive)
    }

    static let partsOfTheSystem = [
        "com.apple.finder", "com.apple.dock", "com.apple.loginwindow", "com.apple.Spotlight",
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.systemuiserver",
        "com.apple.ScreenSaver.Engine",
    ]

    @Test(arguments: partsOfTheSystem)
    func aPartOfTheSystemIsNeverTheGame(bundleIdentifier: String) {
        let system = GameIdentity(bundleIdentifier: bundleIdentifier, name: "System", processIdentifier: 300)
        var mac = FakeMac()
        mac.covering = [system.processIdentifier]
        mac.notifyState = 1
        #expect(mac.switchTo(system) == .inactive)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .inactive)

        mac = playing()
        #expect(mac.post(2) == .paused(game))
        #expect(mac.switchTo(system) == nil)
        #expect(mac.post(1) == .active(game), "the known game keeps its name")
        #expect(mac.switchTo(game) == nil)
        #expect(mac.wait(1000) == nil)
    }

    // MARK: The second look

    @Test(arguments: [finder, gameHush, nil])
    func aPostedOnWithNoUsableAppEndsAtTheSecondLook(inFront front: GameIdentity?) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.frontmost = front
        #expect(mac.post(1) == .active(nil), "reported at once")
        #expect(mac.wait(999) == nil)
        #expect(mac.wait(1) == .inactive)
        #expect(mac.resolver.needsPolling == false)
        #expect(mac.secondLookDue == nil)

        #expect(mac.switchTo(browser) == nil, "the leftover reading is not trusted")
        #expect(mac.switchTo(game) == nil)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(game))
    }

    @Test(arguments: [game, java])
    func theSecondLookNamesAGameThatWasNotInFrontYet(app: GameIdentity) {
        var mac = FakeMac()
        _ = mac.recheck()
        #expect(mac.post(1) == .active(nil))
        #expect(mac.switchTo(app) == nil)
        #expect(mac.wait(1000) == .active(app))
        #expect(mac.secondLookDue == nil, "it looks only once")
        #expect(mac.exit(app) == .inactive)
    }

    @Test(arguments: [game, java])
    func theSecondLookReplacesAnAppThatWasOnlyInFrontAtThatMoment(app: GameIdentity) {
        var mac = FakeMac()
        _ = mac.switchTo(browser)
        mac.running.insert(app.processIdentifier)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.switchTo(app) == nil)
        #expect(mac.wait(1000) == .active(app))
        #expect(mac.exit(app) == .inactive, "the browser is still running")
    }

    /// Nothing that can be taken for the game is in front a second after "on", so "on" is not believed.
    @Test func aKnownGameDoesNotKeepAnOnAliveWithoutAUsableAppInFront() {
        var mac = playing()
        #expect(mac.wait(1000) == nil)
        mac.frontmost = finder
        #expect(mac.post(1) == nil)
        #expect(mac.wait(1000) == .inactive)
    }

    /// The order in which the player comes to the game and gamepolicyd posts "on".
    @Test(arguments: [true, false], [game, java])
    func comingToTheGameIsActiveAtOnceInEitherOrder(switchFirst: Bool, app: GameIdentity) {
        var mac = playing(app)
        #expect(mac.wait(1000) == nil)
        #expect(mac.switchTo(finder) == nil)
        #expect(mac.post(2) == .paused(app))
        if switchFirst {
            #expect(mac.switchTo(app) == nil)
            #expect(mac.post(1) == .active(app))
        } else {
            #expect(mac.post(1) == .active(app))
            #expect(mac.switchTo(app) == nil)
        }
        #expect(mac.wait(1000) == nil)
    }

    /// The player leaves so soon before the second look that gamepolicyd has not posted the pause yet.
    @Test(arguments: [0, 500, 980], [browser, finder])
    func leavingWithinTheSecondKeepsTheGame(after delay: Int, next: GameIdentity) {
        var mac = returning()
        #expect(mac.wait(delay) == nil)
        #expect(mac.switchTo(next) == nil)
        #expect(mac.wait(50) == nil)
        #expect(mac.post(2) == .paused(game))
        #expect(mac.secondLookDue == nil)
        #expect(mac.exit(game) == .inactive)
    }

    @Test func aPauseReadBeforeTheAppSwitchCallsOffTheSecondLook() {
        var mac = returning()
        #expect(mac.wait(500) == nil)
        #expect(mac.post(2) == .paused(game))
        #expect(mac.switchTo(browser) == nil)
        #expect(mac.secondLookDue == nil)
        #expect(mac.wait(1000) == nil)
    }

    @Test(arguments: [true, false])
    func anOffWithinTheSecondCallsOffTheSecondLook(switchFirst: Bool) {
        var mac = returning()
        if switchFirst {
            #expect(mac.switchTo(browser) == nil)
            #expect(mac.post(0) == .inactive)
        } else {
            #expect(mac.post(0) == .inactive)
            #expect(mac.switchTo(browser) == nil)
        }
        #expect(mac.secondLookDue == nil)
        #expect(mac.wait(1000) == nil)
    }

    @Test func anotherOnWithinTheSecondStartsTheWaitAgain() {
        var mac = FakeMac()
        _ = mac.switchTo(browser)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(900) == nil)
        mac.launch(game)
        #expect(mac.post(1) == nil)
        #expect(mac.secondLookDue == 1000)
        #expect(mac.wait(999) == nil)
        #expect(mac.wait(1) == .active(game))
    }

    @Test func aPauseAndAnotherOnWithinTheSecondStartTheWaitAgain() {
        var mac = FakeMac()
        _ = mac.recheck()
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(400) == nil)
        #expect(mac.post(2) == .paused(nil))
        #expect(mac.secondLookDue == nil)
        mac.notifyState = 1
        #expect(mac.recheck() == .active(nil), "read before the notification is delivered")
        #expect(mac.secondLookDue == 1000, "still not looked at a second time")
        #expect(mac.post(1) == nil)
        #expect(mac.wait(1000) == .inactive)
    }

    /// A game that crashes at once leaves the launcher in front. gamepolicyd may miss the "off".
    @Test(arguments: [true, false])
    func theAppBehindAGameThatQuitWithinTheSecondIsNotTheGame(exitNoticed: Bool) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(game)
        #expect(mac.post(1) == .active(nil))
        mac.running.insert(browser.processIdentifier)
        mac.running.remove(game.processIdentifier)
        mac.frontmost = browser
        if exitNoticed {
            #expect(mac.recheck() == .inactive)
            #expect(mac.secondLookDue == nil)
            #expect(mac.wait(1000) == nil)
        } else {
            #expect(mac.wait(1000) == .inactive)
        }
        #expect(mac.recheck() == nil)
    }

    // MARK: Naming the game

    @Test(arguments: [game, java])
    func aPostedOnNamesTheGameOnlyAtTheSecondLook(app: GameIdentity) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(app)
        #expect(mac.post(1) == .active(nil), "the app in front may still be the wrong one")
        #expect(mac.wait(999) == nil)
        #expect(mac.wait(1) == .active(app))
    }

    /// The reported bug: a launcher is in front when gamepolicyd posts "on" for the game it opened.
    @Test func aLauncherInFrontWhenGameModeTurnsOnIsNeverNamed() {
        var mac = FakeMac()
        #expect(mac.switchTo(launcher) == .inactive)
        mac.running.insert(game.processIdentifier)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.switchTo(game) == nil)
        #expect(mac.wait(1000) == .active(game))
        mac.frontmost = finder
        #expect(mac.post(2) == .paused(game))
        #expect(mac.exit(launcher) == nil, "the launcher is not watched")
        #expect(mac.exit(game) == .inactive)
    }

    /// The reported bug: the player comes back to the game from a browser, and NSWorkspace still
    /// has the browser in front when gamepolicyd posts "on".
    @Test func comingBackFromAnotherAppNeverNamesThatApp() {
        var mac = playing()
        #expect(mac.switchTo(browser) == nil)
        #expect(mac.post(2) == .paused(game))
        #expect(mac.post(1) == .active(nil), "not the browser")
        #expect(mac.switchTo(game) == nil)
        #expect(mac.wait(1000) == .active(game))
        #expect(mac.exit(browser) == nil)
    }

    @Test func aPauseNamesOnlyASettledGame() {
        var mac = playing()
        #expect(mac.switchTo(browser) == nil)
        #expect(mac.post(2) == .paused(game))
        #expect(mac.post(1) == .active(nil))
        #expect(mac.post(2) == .paused(nil), "the browser is not settled")
        #expect(mac.switchTo(game) == nil)
        #expect(mac.post(1) == .active(game), "the game settled before keeps its name")
    }

    @Test(arguments: [UInt64(0), 2])
    func aPauseOrAnOffBeforeTheSecondLookNamesNoGame(state: UInt64) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(game)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.post(state) == (state == 0 ? .inactive : .paused(nil)))
        #expect(mac.wait(1000) == nil)

        #expect(mac.post(1) == .active(nil), "still not settled")
        #expect(mac.wait(1000) == .active(game))
    }

    @Test(arguments: [finder, gameHush, nil])
    func anUnsettledGameIsDroppedWhenTheSecondLookFindsNothing(inFront front: GameIdentity?) {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(game)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.switchTo(front) == nil)
        #expect(mac.wait(1000) == .inactive)
        #expect(mac.resolver.needsPolling == false)
    }

    /// The game is named only at the second look, but its process is watched from the first.
    @Test func theAppTakenForTheGameIsWatchedBeforeItIsNamed() {
        var mac = FakeMac()
        _ = mac.recheck()
        mac.launch(game)
        #expect(mac.post(1) == .active(nil))
        #expect(mac.post(2) == .paused(nil))
        #expect(mac.exit(game) == .inactive)
        #expect(mac.resolver.needsPolling == false)
    }

    // MARK: Several games

    @Test func theNextGamesOnMayArriveBeforeItIsInFront() {
        var mac = playing()
        #expect(mac.wait(1000) == nil)
        mac.running.insert(otherGame.processIdentifier)
        #expect(mac.post(1) == nil)
        #expect(mac.switchTo(otherGame) == nil)
        #expect(mac.wait(1000) == .active(otherGame))
        #expect(mac.exit(game) == nil)
        #expect(mac.exit(otherGame) == .inactive)
    }

    @Test func switchingStraightToAnotherGameNamesTheNewOne() {
        var mac = playing()
        mac.launch(otherGame)
        #expect(mac.post(2) == .paused(game), "the new game is in front but a pause names nothing")
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(otherGame))
        #expect(mac.exit(game) == nil, "the old game's exit does not end the new one's session")
        #expect(mac.post(0) == .inactive)
    }

    @Test func theNamedGameExitingEndsGameModeEvenWithAnotherGameRunning() {
        var mac = playing()
        mac.running.insert(otherGame.processIdentifier)
        #expect(mac.exit(game) == .inactive)
        #expect(mac.post(2) == nil, "the other game's pause is not a reason to keep anything applied")

        mac.frontmost = otherGame
        #expect(mac.post(1) == .active(nil))
        #expect(mac.wait(1000) == .active(otherGame))
    }

    // MARK: Failures and polling

    @Test func aFailedReadIsInactiveAndForgetsTheGame() {
        var mac = playing()
        mac.notifyState = nil
        #expect(mac.recheck() == .inactive)
        mac.frontmost = finder
        mac.notifyState = 2
        #expect(mac.recheck() == .paused(nil))
    }

    @Test func pollsOnlyWhileNotInactive() {
        var mac = FakeMac()
        #expect(mac.resolver.needsPolling == false)
        _ = mac.recheck()
        #expect(mac.resolver.needsPolling == false)
        mac.launch(game)
        _ = mac.post(2)
        #expect(mac.resolver.needsPolling)
        _ = mac.post(1)
        #expect(mac.resolver.needsPolling)
        _ = mac.post(0)
        #expect(mac.resolver.needsPolling == false)
    }
}
