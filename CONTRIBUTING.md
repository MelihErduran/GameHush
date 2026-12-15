# Contributing

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) first. It explains how the parts fit together, and its safety rule comes before everything else.

## Building

You need macOS 26 or later on Apple silicon, and Xcode 26 or the Command Line Tools with Swift 6.2 or later. There are no third-party dependencies.

```sh
swift build                # debug build of everything
scripts/build-app.sh       # dist/GameHush.app and dist/GameHush-<version>.zip, signed ad hoc
```

`scripts/build-app.sh 1.2.3` sets the version. Without an argument, it uses the version in `Support/Info.plist`.

## Testing

```sh
scripts/test.sh
```

The script runs `swift test` and passes any arguments through, for example `scripts/test.sh --filter HookRunnerTests`. It exists because on a Mac with only the Command Line Tools, SwiftPM sometimes compiles a test module without the Swift Testing macro plugin. The build then fails with "plugin for module 'TestingMacros' not found". The script points the compiler at the plugin. With full Xcode, plain `swift test` works too, and that is what CI runs.

Tests use Swift Testing (`import Testing`). They must not need real Game Mode, and must not wait in real time where a clock can be injected. They must never touch the real Spotlight shortcut, `~/Library/Application Support/GameHush`, or the app's preferences. Use fakes, temporary folders and throwaway preference domains, as the existing tests do. CI runs build, test and packaging on every pull request. With only the Command Line Tools, the linker also warns about missing search paths. That is harmless.

## Trying the app without changing your Mac

A debug build can run the real menu and app lifecycle against `FakeAutomationEngine`. The fake changes nothing on the Mac:

```sh
swift build
GAMEHUSH_DEBUG_SUPPORT_DIR="$(mktemp -d)" GAMEHUSH_DEBUG_STATE=active swift run GameHush
```

Run `swift build` first each time: `swift run GameHush` alone does not build the `gamehush-guard` helper, which the real engine needs.

- `GAMEHUSH_DEBUG_SUPPORT_DIR` (required): used instead of Application Support. The fake writes every call it gets to `fake-engine.log` in it.
- `GAMEHUSH_DEBUG_STATE`: `idle` (the default), `active`, `unnamed`, `background`, `held`, `paused` or `error`.
- `GAMEHUSH_DEBUG_SHUTDOWN_SECONDS`: how long the fake takes to shut down, for trying out quitting.

Press Control-C in Terminal, or choose Quit GameHush, to stop it. Release builds ignore these variables. Without `GAMEHUSH_DEBUG_SUPPORT_DIR`, a debug build runs the real engine. It then uses your real support folder and turns your real shortcut off during games. Its settings are separate from the installed app's, because a debug build has no bundle ID.

## The safety rule

GameHush must never leave a Mac changed. In short:

1. What is needed to undo a change is on disk before the change is made.
2. The shortcut is only turned off while `gamehush-guard` is confirmed to be running, and comes back on if the guard is lost.
3. The record is removed only after the undo has succeeded.
4. When the state is unknown, treat Game Mode as off and undo.
5. A choice the user made is not ours to undo.

The rule outranks speed, features and tidiness.

## Adding an action

An action is something GameHush does while Game Mode is on and undoes afterwards. The engine knows actions only through the `Action` protocol in `Sources/GameHushCore/Action.swift`. Read its comments before you start.

1. Add a file to `Sources/GameHushActions`, or add a target in `Package.swift` if the action needs other dependencies.
2. Implement `Action`. This minimal example compiles and logs instead of changing anything:

   ```swift
   import GameHushCore

   /// Logs instead of changing anything. Replace the three function bodies with your own.
   public struct ExampleAction: Action {
       /// Stored in session.json and in the settings. Never rename it once it has shipped.
       public static let id = ActionID(rawValue: "example")

       public let descriptor = ActionDescriptor(
           id: Self.id,
           title: "Do the example thing",
           pauseBehavior: .undoAfterGracePeriod
       )

       public init() {}

       public func captureState() async throws -> ActionSnapshot? {
           // Read what `activate` is about to change, without changing it. Return nil if it is
           // already the way `activate` would leave it: that was the user's choice, not ours.
           ActionSnapshot(values: ["before": "on"])
       }

       public func activate(_ context: ActionContext) async throws {
           Log.actions.info("Example: on for \(context.game?.name ?? "an unknown game", privacy: .public)")
       }

       public func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
           // Can run twice, after a half-finished activate, or in a later launch of the app.
           // A nil snapshot means the saved state is lost: restore the user's setting, or do nothing.
           guard let before = snapshot?.values["before"] else { return }
           Log.actions.info("Example: back to \(before, privacy: .public)")
       }
   }
   ```

3. Register it in `Sources/GameHush/Composition.swift`. The order of the list is the order in the menu:

   ```swift
   actions: [
       SpotlightShortcutAction(crashGuard: GuardProcess(sessionFile: paths.sessionFile)),
       HooksAction(paths: paths),
       ExampleAction(),
   ],
   ```

4. Test it. Put the system calls behind a small protocol, as `SymbolicHotKeySystem` does for the shortcut, so that tests can use a fake. Tests for actions go in `Tests/GameHushActionsTests`. At least check that undoing twice, and undoing without a snapshot, are safe:

   ```swift
   import GameHushCore
   import Testing

   @testable import GameHushActions

   struct ExampleActionTests {
       @Test func undoesWhatItApplied() async throws {
           let action = ExampleAction()
           let snapshot = try #require(try await action.captureState())
           try await action.activate(ActionContext(game: nil, trigger: .gameStarted))
           try await action.deactivate(ActionContext(game: nil, trigger: .gameEnded), restoring: snapshot)
           // Undoing again, and undoing with no saved state, must both be safe.
           try await action.deactivate(ActionContext(game: nil, trigger: .gameEnded), restoring: snapshot)
           try await action.deactivate(ActionContext(game: nil, trigger: .crashRecovery), restoring: nil)
       }
   }
   ```

Things to know:

- A new action is on for everyone, including people who update, until they switch it off in the menu.
- `pauseBehavior` decides what happens when the player switches away from the game. `.undoImmediately` suits anything the user would miss at once. `.undoAfterGracePeriod` waits 15 seconds and suits anything slow or noisy.
- If your action can become unsafe to keep while it is applied, report that through `interruptions()`. Most actions don't need it.
- After a crash, `gamehush-guard` restores only the Spotlight shortcut. Your action is undone the next time the app starts. If waiting that long would be a problem, open an issue before you write the code.
- Log through `Log` in `GameHushCore`. Mark a value `privacy: .public` only if a bug report needs it and it contains no file paths in the home folder.

## Commits and pull requests

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/): a type, an optional scope, then a short lowercase summary in the imperative, with no full stop. For example:

```
feat(actions): turn the Spotlight shortcut off through SkyLight
fix(detection): do not trust an "on" that gamepolicyd did not just post
test: cover session file, hook runner, hooks action, settings and lock
```

Types in use: `feat`, `fix`, `test`, `docs`, `build`, `ci`, `refactor`, `chore`. Scopes in use: `app`, `engine`, `actions`, `detection`, `guard`, `core`. If the reason for a change is not obvious, explain it in the body. Keep each commit to one change, and run `scripts/test.sh` before you open a pull request.
