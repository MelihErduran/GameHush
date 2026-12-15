import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// `HooksAction`: "Runs `on.d` when a game starts and `off.d` when it ends."
@Suite(.timeLimit(.minutes(1)))
struct HooksActionTests {
    @Test func runsTheOnScriptsWhenAppliedAndTheOffScriptsWhenUndone() async throws {
        let directory = try TemporaryDirectory()
        let paths = AppPaths(root: directory.url.appending(path: "support", directoryHint: .isDirectory))
        try paths.createDirectories()
        let output = directory.file("output.txt")
        try directory.script("hook", in: paths.onHooksDirectory, "#!/bin/sh\necho \"$GAMEHUSH_EVENT:$GAMEHUSH_GAME_NAME\" >> \(shellQuoted(output))\n")
        try directory.script("hook", in: paths.offHooksDirectory, "#!/bin/sh\necho \"$GAMEHUSH_EVENT\" >> \(shellQuoted(output))\n")
        let action = HooksAction(paths: paths)

        // A nil snapshot would tell the engine there is nothing to do, so the scripts would never run.
        let snapshot = try await action.captureState()
        #expect(snapshot != nil)
        #expect(lines(of: output).isEmpty, "captureState() must not change anything")

        try await action.activate(ActionContext(game: gameOne, trigger: .gameStarted))
        #expect(lines(of: output) == ["on:Game One"])

        try await action.deactivate(ActionContext(game: gameOne, trigger: .gameEnded), restoring: snapshot)
        #expect(lines(of: output) == ["on:Game One", "off"])
    }
}
