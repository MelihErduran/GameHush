# Architecture

GameHush watches macOS Game Mode. While it is on, every enabled *action* is applied; when it ends, each one is undone. Version 1 has two actions: turning off the Spotlight shortcut and running the user's scripts.

## Safety rule

**GameHush must never leave a Mac changed.** Everything below serves that rule, and it wins over speed, features and tidiness. In practice:

1. What is needed to undo a change is on disk before the change is made. If it cannot be saved, the change is not made.
2. The shortcut is only turned off while the guard process is confirmed to be running.
3. The record on disk is removed only after the undo has succeeded.
4. When the state is unknown, treat Game Mode as off and undo.
5. A choice the user made is not ours to undo. If the shortcut was already off, leave it off.

## Modules

| Folder | Contents |
|---|---|
| `Sources/GameHushCore` | Contracts: protocols, the state model, the session format, paths and loggers |
| `Sources/GameHushDetection` | `NotifyGameModeDetector` |
| `Sources/GameHushActions` | `SpotlightShortcutAction`, `GuardProcess`, the private hotkey calls |
| `Sources/GameHushEngine` | `AutomationEngine`, session file, settings, hook runner, instance lock |
| `Sources/GameHushGuard` | The `gamehush-guard` helper |
| `Sources/GameHush` | Menu bar app. `Composition.swift` chooses the concrete types |

Everything depends on `GameHushCore`. The engine knows actions only through the `Action` protocol.

## Engine behavior

**When an action should be applied.** All of these hold: automation is not paused, the action is enabled, the engine is not held, and Game Mode is `.active`. During `.paused`, an action that is already applied stays applied if its behavior is `.undoAfterGracePeriod` and the grace period (15 s) has not run out. The period starts when the pause starts and is cancelled by `.active`. A pause never applies anything new. `.inactive` ends the grace period at once.

**Applying.** `captureState()`, save the record, `activate`. A nil snapshot means nothing is recorded and the action is not applied. If `activate` throws, undo it with the snapshot and report the error. After a nil snapshot or any failure on the way, do not try to apply the action again until the next `.active`.

**Undoing.** `deactivate`, then remove that action from the record. When the last one is gone, the file is deleted. If `deactivate` throws, keep the record, report the error, and try again: wait 1, 5 and 30 seconds between attempts, then 60 seconds each time, until it succeeds. An action that still has to be undone is never applied on top of that. If it is wanted again, the undo is tried at once and has to succeed first, so a recorded snapshot is never replaced by a newer one.

**Concurrency.** Calls to one action never overlap, and the latest wanted state wins. Different actions do not wait for each other, so a slow script cannot delay the shortcut. If an action is no longer wanted while `activate` is running, the engine cancels that task and then undoes it.

**Start.** Before listening to the detector, undo everything in a leftover record with the trigger `.crashRecovery` and the recorded game, whatever the settings say. If the record is unreadable, undo every known action with a nil snapshot, and keep the file and apply nothing new until that has worked. Entries for unknown actions are logged and dropped.

**Restore everything.** Undo every action, passing a nil snapshot for those that have no record. If a game is running, hold until the next `.inactive`.

**Shutdown.** Stop listening, undo everything, return. Anything that failed stays in the record for the guard or the next launch.

**Change of game.** Going straight from one game to another keeps the actions applied and the original game in the record.

## Detector

gamepolicyd says whether Game Mode is on, but not for which process, and it can miss an "off". So `NotifyGameModeDetector` takes the app in front as the game when gamepolicyd *posts* "on", and reports `.inactive` as soon as that process is gone, whatever gamepolicyd says.

An "on" that is only *read*, for example at launch, may be left over from a missed "off". It counts only if the app in front has a window covering a whole display, menu bar included. Native full screen on a display with a notch does not qualify, because its window has the same frame as a maximized one. So if GameHush starts in the middle of such a game, it does nothing until the player leaves the game and comes back.

## Guard process

The app starts `gamehush-guard` before it first turns the shortcut off, and starts a new one at once if the guard dies. After four quick failures in a row it stops trying until the shortcut is next turned off. If the app dies for any reason, the guard reads the session file. It undoes the shortcut action if the file lists it, or if the file is unreadable, and then exits. It never writes to the session file, so the next launch still runs the "off" scripts. After a clean quit the file is gone and the guard does nothing.

If the app and the guard are both killed, the shortcut stays off until GameHush next starts.

## Session file

`~/Library/Application Support/GameHush/session.json` exists only while something is applied or about to be. Dates are ISO 8601.

```json
{
  "schemaVersion": 1,
  "game": { "bundleIdentifier": "com.example.game", "name": "Example", "processIdentifier": 42 },
  "actions": {
    "spotlight-shortcut": { "appliedAt": "2026-12-14T18:00:00Z", "snapshot": { "values": {} } }
  }
}
```

`game` and `bundleIdentifier` may be missing. A higher `schemaVersion` than the app knows counts as unreadable.

## Observed macOS behavior

Measured on macOS 27.2.1 (26B131), Apple silicon. None of it is documented by Apple.

- gamepolicyd posts the Darwin notification `com.apple.system.game_mode_status_changed` with a state of 0 (off), 1 (on) or 2 (paused: a game is running but not in front and full screen). It arrived about 50 ms after the full-screen transition. It also went to 1 for a game in a maximized or borderless window.
- Registering for a notification that does not exist also succeeds and reads 0, so an unsupported system looks the same as "off".
- In one real session, gamepolicyd logged a pause and the game's exit but never logged "off". Hence the process check in the detector.
- `CGSSetSymbolicHotKeyEnabled` (SkyLight) changes the live shortcut in about 30 ms, is not written to disk, and **outlives the process that called it**.
- With the preference approach (`com.apple.symbolichotkeys` plus `activateSettings -u`), the disabled state is written to disk, and a shortcut with no saved entry is not turned back on. GameHush does not use it.
- `mdutil -i off` erases the Spotlight index instead of pausing it. GameHush does not touch indexing.
