# GameHush

A menu bar app that turns off the Spotlight shortcut while you play a game on your Mac and turns it back on when you stop.

![Animation: the Spotlight shortcut does nothing during a full-screen game, then works again after it](docs/demo.gif)

*Animated illustration, not a screen recording.*

## Why

macOS Game Mode gives the game priority, but it leaves Command-Space working. Press it by accident and Spotlight opens over your game. While Game Mode is on, GameHush turns that shortcut off. It can also run your own scripts when a game starts and ends.

## Requirements

- macOS 26 or later
- A Mac with Apple silicon

## Tested

Tested by hand on macOS 27.2.1 with one display:

- Installing the `v0.1.0` zip downloaded from GitHub, with the steps below
- A full-screen game: Command-Space does nothing during the game and works again after it
- Restarting the Mac during a game: Command-Space works afterwards
- Launch at login, with GameHush in the Applications folder
- Force-quitting GameHush during a game: its helper turns the shortcut back on

Not tested on macOS 26 or with a second display.

## Install

1. Download `GameHush-<version>.zip` from [Releases](https://github.com/MelihErduran/GameHush/releases). Pick that zip, not "Source code", which GitHub adds to every release. If your browser did not unzip it, double-click it.
2. Drag GameHush into your Applications folder.
3. Open GameHush. It is not notarized by Apple, so the first time, macOS will not open it and says it cannot check the app. Click Done, not Move to Trash.
4. Choose Apple menu > System Settings, click Privacy & Security, and scroll down to Security. Click Open Anyway for GameHush, enter your login password, and click OK. The button is only there for about an hour after you tried to open the app.

After that, GameHush opens normally. These steps follow [Apple's guide](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unknown-developer-mh40616/mac). Since macOS 15, Control-clicking the app and choosing Open no longer gets you past this check.

GameHush has no window and no Dock icon. Look for a game controller in the menu bar.

Each release also has a `.sha256` file. To check the zip, put both files in one folder. In Terminal, go to that folder, for example with `cd ~/Downloads`, and run `shasum -a 256 -c GameHush-<version>.zip.sha256`. It should print `OK`. If your browser unzipped the download and kept no zip, turn that off in the browser first (in Safari: Settings > General > Open "safe" files after downloading) and download it again.

Releases after v0.1.0 also come with a build attestation from GitHub. To check it, install the [GitHub CLI](https://cli.github.com), sign in with `gh auth login`, and run this in the folder with the zip:

```sh
gh attestation verify GameHush-<version>.zip --repo MelihErduran/GameHush \
    --signer-workflow MelihErduran/GameHush/.github/workflows/release.yml
```

It succeeds only if the zip was built on GitHub by this repository's release workflow. v0.1.0 has no attestation, so this check has not been run on a GameHush release yet.

### Update

Choose **Quit GameHush** from the menu, replace the app in Applications with the new one, and open it. While the old one is still running, a second copy quits without a message. macOS will probably ask you to repeat step 4, because each version is a new app to it. Your settings and hooks stay.

### Build it yourself

You need Xcode 26, or the Command Line Tools (`xcode-select --install`), with Swift 6.2 or later.

```sh
git clone https://github.com/MelihErduran/GameHush.git
cd GameHush
scripts/build-app.sh
```

This makes `dist/GameHush.app` and a zip. Move the app to Applications.

## Using it

Open GameHush before you start a game, or turn on Launch at login. Then play as usual.

The menu bar icon shows the state:

| Icon | Meaning |
|---|---|
| Game controller outline | Waiting for a game |
| Filled game controller | Game Mode is on |
| Pause symbol | The game is not in front, automation is paused, or you restored everything during this game |
| Warning triangle | Something failed. The menu says what |

The menu:

- **First line**: whether Game Mode is on, and the game's name as macOS reports it. A Java game may show up as `java`.
- **Disable Spotlight shortcut**: on by default. Turn it off and the shortcut comes back at once, even in the middle of a game.
- **Run my scripts**: on by default. Runs your [hooks](#hooks).
- **Pause automation**: undoes everything GameHush changed and does nothing until you turn it off again. GameHush remembers this setting the next time it starts.
- **Restore everything now**: puts everything back at once. During a game, GameHush then leaves that game alone and starts again with the next one. It also clears old error messages.
- **Open hooks folder**: creates the hooks folders if needed and shows them in Finder.
- **Launch at login**: opens GameHush when you log in. If macOS wants your approval first, an "Allow in Login Items Settings…" item appears. Tested with GameHush in the Applications folder.
- **Quit GameHush** (Command-Q): puts everything back, then quits.

### During a game

- When the game goes full screen and macOS turns Game Mode on, the shortcut goes off. In testing, that took about a tenth of a second. Your "on" scripts run about a second later, once GameHush knows which game it is.
- When you switch away from the game, macOS pauses Game Mode. Switching away means Command-Tab, or opening the Game Mode controls over the game. The shortcut comes back at once, so Spotlight works in other apps, and it goes off again when you return. Your "off" scripts wait 15 seconds. If you return sooner, they don't run. If you are away longer, they run, and your "on" scripts run again when you return.
- When you quit the game, the shortcut comes back at once and your "off" scripts run.
- When you turn Game Mode off yourself, the shortcut comes back too, even if you stay in the game. When your "off" scripts run in that case has not been checked.
- If you switch straight from one open game to another, GameHush may treat both as one session. Your "on" scripts then don't run again, and the "off" scripts get the first game's name. Quitting the first game before you start the second avoids this.

GameHush turns off only the shortcut for Show Spotlight search, which is Command-Space unless you changed it. The Finder search window shortcut stays on. If you turned the Spotlight shortcut off yourself in System Settings, GameHush leaves it off. That includes turning it off during a game.

## Hooks

Hooks are your own scripts. GameHush runs them when a game starts and ends. Choose **Open hooks folder** in the menu to find them:

- `~/Library/Application Support/GameHush/hooks/on.d`: run when Game Mode turns on for a game, as soon as GameHush knows which game it is. When a game starts, that takes about a second.
- `~/Library/Application Support/GameHush/hooks/off.d`: run when the game ends. They also run after 15 seconds away from the game, when you turn off Run my scripts or pause automation, when you choose Restore everything now, and when you quit GameHush. They run only if the "on" scripts ran first. If GameHush crashed, they run the next time it starts.

Rules:

- **Make each script executable.** In Terminal, `chmod +x ~/Library/Application\ Support/GameHush/hooks/*/*` does it for every file in both folders. GameHush skips files that are not executable and notes that in its log.
- **Start each script with a `#!` line**, such as `#!/bin/sh`. Without one, the script does not start.
- **Order**: scripts run one at a time, sorted by name character by character, so `10-a` runs before `9-b`. Start names with two digits. `off.d` follows its own name order and is not reversed. A script that fails does not stop the rest.
- **Plain text only.** TextEdit saves formatted text unless you choose Format > Make Plain Text first.
- Hidden files (names starting with `.`) and folders are skipped.
- **10 second limit** per script. After that, the script and anything it started are stopped. Longer work has to go into the background, as in the second example below. If the game ends while the "on" scripts are still running, the running one is stopped, the rest are skipped, and the "off" scripts run.
- **No input**: standard input is `/dev/null`.
- **Short PATH**: when GameHush is opened from Finder or at login, `PATH` is only `/usr/bin:/bin:/usr/sbin:/sbin`. Use full paths for anything else, such as `/opt/homebrew/bin/…`.

Environment variables:

| Variable | Value |
|---|---|
| `GAMEHUSH_EVENT` | `on` or `off` |
| `GAMEHUSH_GAME_NAME` | The game's name as macOS reports it, such as `java` for a Java game. Empty if unknown. |
| `GAMEHUSH_GAME_BUNDLE_ID` | The game's bundle ID, such as `com.example.game`. Empty if unknown, and for games that are not app bundles, such as Java games. |

Both game variables are always set, but either can be empty. Scripts also get GameHush's own environment, such as `HOME`.

**Output**: what a script prints, up to 8 KB, goes to the macOS log. [Reporting a bug](#reporting-a-bug) shows how to read it. Failures appear only in the log, not in the menu. Any administrator on this Mac can read the log, so never print passwords, tokens or other secrets.

### Example: a play log

This writes one line to `play-log.txt` in the hooks folder each time a game starts or ends. Save it as `10-play-log.sh` in both `on.d` and `off.d`.

```sh
#!/bin/sh
# Adds a line to play-log.txt in the hooks folder each time a game starts or ends.
# Put a copy in both on.d and off.d.
log="$(dirname "$0")/../play-log.txt"
printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$GAMEHUSH_EVENT" \
    "${GAMEHUSH_GAME_NAME:-unknown game}" "${GAMEHUSH_GAME_BUNDLE_ID:-no bundle ID}" >> "$log"
```

The log also shows each game's bundle ID, which the next example needs.

### Example: back up a game's saves

This zips a game's save folder after you play it. Save it as `off.d/20-back-up-saves.sh` and change the first two settings to match your game.

```sh
#!/bin/sh
# Zips a game's saves after you play it. Change the next two lines for your game.
game_id="com.example.game"
saves="$HOME/Library/Application Support/Example Game/Saves"

# For a game with no bundle ID, compare "$GAMEHUSH_GAME_NAME" instead.
[ "$GAMEHUSH_GAME_BUNDLE_ID" = "$game_id" ] || exit 0
[ -d "$saves" ] || exit 0
backups="$HOME/Game save backups"
mkdir -p "$backups"
# A large folder can take longer than the 10 second limit, so the zip is made in the background.
ditto -c -k --keepParent "$saves" "$backups/$(date '+%Y-%m-%d %H.%M.%S').zip" </dev/null >/dev/null 2>&1 &
echo "Backing up the saves in the background"
```

"Off" scripts also run after you have been away from a game for 15 seconds, so a backup can happen while the game is still open. The script never deletes old backups, so clear out the folder now and then.

Both examples were run with GameHush's own script runner under the same conditions GameHush uses: only the short `PATH` above, no input, and with a known game, a game with no bundle ID, and an unknown game. With a 300 MB save folder, the backup script returned in about a tenth of a second, and the zip was complete a few seconds later.

## How detection works

macOS has no public way to ask whether Game Mode is on. GameHush listens for a notification that macOS sends when Game Mode changes. Apple does not document this notification, so a macOS update could change or remove it. If the notification is removed, GameHush sees Game Mode as always off and does nothing. When Game Mode turns on, GameHush takes the app in front as the game. At that moment macOS may still report the app you came from, such as a launcher or a browser. So GameHush looks again about a second later and takes the app in front then. Your scripts wait until GameHush knows which game it is. When the game quits, GameHush treats Game Mode as off, even if macOS does not say so.

- **Open GameHush before the game.** Open it during a native full-screen game on a display with a notch, and it does nothing until you leave the game and come back. With a borderless full-screen game, it worked at once.
- Tested only on macOS 27.2.1 with one display. Not tested on macOS 26 or with a second display.

## Safety

GameHush is built so that it does not leave your Mac changed:

- The shortcut change is live only. GameHush never writes it to your saved settings.
- Before it turns the shortcut off, GameHush saves what it needs to undo it in `~/Library/Application Support/GameHush/session.json`. It also starts a small helper, `gamehush-guard`, that watches the app. If the helper cannot start, the shortcut stays on, and the menu says why.
- **Quit**: GameHush puts everything back before it quits, whether you quit from the menu or press Command-Q. It waits up to 15 seconds for your "off" scripts. If they need longer in total, GameHush quits anyway and runs them again the next time it starts. Logging out or shutting down with GameHush open takes the same path in the code. Restarting the Mac during a game was tested: the shortcut worked afterwards. Logging out was not tested.
- **Crash or force quit**: as soon as GameHush is gone, the helper turns the shortcut back on. The next time GameHush starts, it runs the "off" scripts it still owed. Both were tested by force-killing GameHush during a game.
- If the helper itself dies, GameHush starts a new one. If that fails too, it turns the shortcut back on and says so in the menu.
- **The known gap**: if GameHush and the helper are both killed at about the same time, for example with `killall -9`, the shortcut stays off until GameHush starts again or you restore it by hand.

## Restoring by hand

If Command-Space still does nothing after a game, try these in order:

1. If GameHush is running, choose **Restore everything now**. This works even if GameHush has no record of turning the shortcut off. If the shortcut is turned off in your keyboard settings, GameHush leaves it off.
2. If GameHush is not running, open it. While starting, it undoes anything left over from its last run.
3. Log out and back in, or restart. GameHush never saves the change to disk, so this should bring the shortcut back. That is expected but has not been tested.
4. In Terminal, run:

   ```sh
   /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u
   ```

   This applies your saved keyboard settings again. In testing, it turned the shortcut back on when the shortcut's saved setting existed and was on. When macOS had no saved setting for the shortcut, it did nothing.

## Uninstall

1. In the GameHush menu, turn off **Launch at login**.
2. Choose **Quit GameHush**.
3. Drag GameHush from Applications to the Trash.
4. Delete the support folder, which holds your hooks, so copy any scripts you want to keep first. Delete the preferences too. In Finder, choose Go > Go to Folder and enter `~/Library/Application Support`, then move the `GameHush` folder to the Trash. Do the same in `~/Library/Preferences` with `io.github.meliherduran.GameHush.plist`. Or run these in Terminal:

   ```sh
   rm -rf ~/Library/Application\ Support/GameHush
   defaults delete io.github.meliherduran.GameHush
   rm -f ~/Library/Preferences/io.github.meliherduran.GameHush.plist
   ```

   `defaults delete` leaves an empty file behind, which the last line removes.

## Reporting a bug

Open an issue at <https://github.com/MelihErduran/GameHush/issues>. Say what you did, what happened, your macOS version, and the game. Attach GameHush's log.

In Terminal, run:

```sh
/usr/bin/log show --last 1h --info --predicate 'subsystem == "io.github.meliherduran.GameHush"' > ~/GameHush-log.txt
```

Change `1h` to go back further, for example `--last 1d`. macOS keeps the main events, such as each time the shortcut was turned off or back on. Finer detail, including your scripts' output, is gone within minutes. If you can make the problem happen again, start this first, reproduce the problem, then press Control-C:

```sh
/usr/bin/log stream --level info --predicate 'subsystem == "io.github.meliherduran.GameHush"' > ~/GameHush-log.txt
```

Either way, the log ends up in `GameHush-log.txt` in your home folder. It contains the names of the games you played and your scripts' output, so read it before you attach it. Type `/usr/bin/log` in full, because zsh, the shell Terminal uses by default, has a different command called `log`.

## Spotlight indexing

GameHush does not pause Spotlight indexing. In tests on a disk image, `mdutil -i off` erased the index instead of pausing it, so macOS would have to rebuild it after every game.

## Privacy

GameHush makes no network connections and sends no telemetry. The code contains no networking. The scripts you add yourself can do whatever you write in them. To spot a game, GameHush reads which app is in front and the size and position of its windows, but no window titles or screen contents. It writes only to its support folder and its preferences. Its only other changes are the live change to the Spotlight shortcut and, if you turn on Launch at login, a login item.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains how it works inside.

## License

[MIT](LICENSE)
