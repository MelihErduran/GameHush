# Architecture

GameHush watches macOS Game Mode. While it is on, every enabled *action* is applied; when it ends, each one is undone. Version 1 has two actions: turning off the Spotlight shortcut and running the user's scripts.

## Safety rule

**GameHush must never leave a Mac changed.** Everything below serves that rule, and it wins over speed, features and tidiness. In practice:

1. What is needed to undo a change is on disk before the change is made. If it cannot be saved, the change is not made.
2. The shortcut is only turned off while the guard process is confirmed to be running. If the guard is lost and cannot be replaced at once, the shortcut comes back on.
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

**When an action should be applied.** All of these hold: automation is not paused, the action is enabled, the engine is not held, and Game Mode is `.active`. An action whose descriptor says it needs the game, as the scripts do, is not started while the game is not named yet (`.active(nil)`), but one that is applied or being applied stays. So the shortcut goes off at once, the scripts run when the game is named, and a return from a pause neither undoes them nor runs them again. During `.paused`, an action that is already applied stays applied if its behavior is `.undoAfterGracePeriod` and the grace period (15 s) has not run out. The period starts when the pause starts and is cancelled by `.active`. A pause never applies anything new. `.inactive` ends the grace period at once.

**Applying.** `captureState()`, save the record, `activate`. If the record does not name the game yet and the game is known now, that save adds it. A game already in the record is never replaced. A nil snapshot means nothing is recorded and the action is not applied. If `activate` throws, undo it with the snapshot and report the error. After a nil snapshot or any failure on the way, do not try to apply the action again until Game Mode next turns `.active` after a pause or `.inactive`, a different known game becomes `.active`, or the user switches the action on. The game being named is not a new start, so `.active(nil)` and then `.active` with the game try a failed action only once. A different game is a new start, also with `.active(nil)` in between.

**Undoing.** `deactivate`, then remove that action from the record. When the last one is gone, the file is deleted. If `deactivate` throws, keep the record, report the error, and try again: wait 1, 5 and 30 seconds between attempts, then 60 seconds each time, until it succeeds. An action that still has to be undone is never applied on top of that. If it is wanted again, the undo is tried at once and has to succeed first, so a recorded snapshot is never replaced by a newer one.

A `deactivate` that succeeded is never repeated in the same run because the file could not be written, for example on a full disk. The action leaves the record in memory at once, and only the write is tried again, with the same waits. Until that works, the file may list an action that is already undone. Undoing it once more at the next launch is safe.

**Interruptions.** An action can report that it can no longer stay applied, as the shortcut action does when the guard is lost. The engine undoes it at once, shows the message, and treats it like a failure to apply.

**Errors.** An error stays in the menu after the game, so that the player sees it. An error from applying is cleared by the next success, by switching the action on or off, and by "Restore everything now" once the action is undone. An error from undoing stays until the undo succeeds.

**Concurrency.** Calls to one action never overlap, and the latest wanted state wins. Different actions do not wait for each other, so a slow script cannot delay the shortcut. If an action is no longer wanted while `activate` is running, the engine cancels that task and then undoes it.

**Start.** Before listening to the detector, undo everything in a leftover record with the trigger `.crashRecovery` and the recorded game, whatever the settings say. If the record is unreadable, undo every known action with a nil snapshot, and keep the file and apply nothing new until that has worked. Entries for unknown actions are logged and dropped.

**Restore everything.** Undo every action, passing a nil snapshot for those that have no record. If a game is running, hold until the next `.inactive` or until a different known game becomes `.active`. If the game was not named yet when the hold began, the first game named after that is the held one.

**Shutdown.** Stop listening, undo everything, return. Anything that failed stays in the record for the guard or the next launch.

**Change of game.** Going straight from one game to another keeps the actions applied and the original game in the record.

## Detector

gamepolicyd says whether Game Mode is on, but not for which process, and it can miss an "off". So `NotifyGameModeDetector` takes the app in front as the game when gamepolicyd *posts* "on", and reports `.inactive` as soon as that process is gone, whatever gamepolicyd says.

The app in front can be the wrong one, or none, at the very moment "on" is posted. So the detector looks again a second after the last posted "on" or app switch and takes the app in front then. A pause or an "off" cancels that second look. If there is still no usable app, it reports `.inactive`. Finder, the Dock and other parts of the system are never taken for a game.

Until the second look, the game is not named: the detector reports `.active(nil)`, which means on, game not known yet. A game the second look has named counts as settled until the state is `.inactive`. If a later first look finds that same game, or finds no usable app while the app taken last is the settled game, the game keeps its name at once. That is the usual return from a pause. A pause never names a game that is not settled either, so a pause before the second look reports `.paused(nil)`. The app taken at the first look is still watched, and if it exits, the state is `.inactive`.

An "on" that is only *read*, for example at launch, may be left over from a missed "off". It counts only while the app in front has a window covering a whole display, menu bar included, and stops counting as soon as that is no longer so. That app is named at once, as a settled game. Native full screen on a display with a notch does not qualify, because its window has the same frame as a maximized one. So if GameHush starts in the middle of such a game, it does nothing until the player leaves the game and comes back.

## Guard process

The app starts `gamehush-guard` before it first turns the shortcut off, and starts a new one at once if the guard dies. If the new one is not ready within two seconds, or dies within a minute, the guard counts as lost: the shortcut comes back on, and no guard is started until the shortcut is next turned off.

When the app exits for any reason, the guard turns the shortcut back on and exits. It uses the snapshot in the session file if there is one. If the file is missing, unreadable or does not list the shortcut, it undoes without a snapshot, which leaves the shortcut off if the user's saved setting is off. After a clean quit this changes nothing, unless another program turned the live shortcut off without saving that. It never writes to the session file, so the next launch still runs the "off" scripts.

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
