# FocusLock

Locks your Mac for a set time: the whole screen (only Spotify's playback controls stay usable), everything except the apps and websites you choose, or just the apps and websites that distract you.

![FocusLock lock screen](screenshots/lock-screen.jpg)

## How it works

The core idea is accountability. You give your 40-digit emergency code to someone you trust, like a friend or a parent, and you don't keep a copy yourself. If you really need out, they text you the code and the lock ends. Any message containing the code, from anyone, works. The code can also be typed on the lock screen; a wrong code pauses entry for 10 seconds.

## Features

- Lock for 30 min, 1 hr, 2 hrs, a custom length, or until a set time. A lock can be up to 12 hours.
- Pomodoro mode: locked focus blocks (25 min by default) with short breaks in between. Your Mac is unlocked during a break, with a small panel in the corner showing the countdown, and locks again when the break ends. Ending or changing a session during a break still needs the code.
- Lock focus to chosen apps and websites: instead of locking the whole screen, a timer, "until" or Pomodoro lock can keep you in several apps (other apps are hidden and you're sent back if you switch) and limit Safari, Chrome, Arc, Brave, Edge or Vivaldi to a list of websites (tabs on other sites are sent back to an allowed one; subdomains count, so google.com allows all of Google). A floating timer bar shows the time left as a ring, the current track and album art, and takes your code if you need out; it collapses to a small pill. With Accessibility access, other apps' full-screen windows are taken out of full screen during focus, so you can't swipe over to them, and put back afterwards; the apps you chose keep theirs. With websites set, other browsers (such as Firefox) can't be used, since their tabs can't be checked. This mode is softer than the full lock: macOS only lets FocusLock block Cmd-Tab while its own window is in front.
- Block distractions: the opposite of the above. Everything stays open except the apps, websites and preset categories (social, video, news, shopping, games) you block, plus any page whose address contains a keyword. A website rule can be a path, such as youtube.com/shorts. Blocked tabs are never closed or reloaded, so unsaved work in them is kept: FocusLock switches you to another tab or opens a "Stay focused" page instead.
- Website blocker for every browser (optional): a small system helper that blocks the websites of a block-mode lock in every browser and app, including Firefox. It needs your password once to install (Settings in the launcher, or `focuslock netblock install`), and only blocks while a lock asks it to.
- Profiles: save a setup, such as Study or Work, from the Focus page and switch to it in one click.
- Schedules: weekly locks that start by themselves, such as weekdays 9 AM to 12 PM with the Study profile. A notification 5 minutes before a scheduled lock gives you time to save your work (macOS asks once to allow notifications).
- Add time to a running lock: "Add 15 min" on the lock screen, the menu bar item, or `focuslock extend`. No code is needed, since more time is never a way out. Timer and "until" locks only, up to 12 hours from now.
- Menu bar item (Settings > Show in the menu bar): start your next lock or a saved profile in one click without opening the window, and see the time left during an app or block lock or a Pomodoro break. FocusLock stays in the menu bar when its window is closed and opens there at login.
- Changing the Mac's clock doesn't end a lock early: setting it forward moves the lock's end, breaks and the website blocker's end along with it, and doesn't free up an emergency pass. (This is tracked from the time since the Mac started, so it can't follow a clock change made while the Mac is restarting.)
- History: focus time today and over the last 7 days, your streak, and each session with how it ended and how many times something blocked was opened.
- Emergency passes (optional): 0 to 3 a week that end a lock without the code. Lowering the number takes effect at once; raising it takes a week, so it can't be raised to get out of a lock.
- Hooks: an executable `start` or `end` file in `~/Library/Application Support/FocusLock/hooks` runs when a lock starts or ends.
- Pomodoro suggestions: presets drawn from break-taking research (classic 25/5, short 12/3 sprints, 50/10 deep work, 52/17), each labelled with how strong its evidence is. A "See research" page summarises the studies and links to each source.
- Full-screen lock on every display that blocks Cmd-Tab, Force Quit, the Dock and the menu bar.
- Spotify play, pause, skip and volume controls, with the album art as the background.
- A progress bar under the countdown and the current time in the corner. Click the timer to switch between the countdown and the clock.
- The launcher reopens when a lock ends, ready for the next one.
- Battery indicator.
- Runs as a LaunchAgent, so a lock is designed to come back after a restart or logout.
- Built-in help tutorial.

## Requirements

- macOS 14 Sonoma or later, on Apple Silicon or Intel. So far it has only been tested on a recent macOS on Apple Silicon. Older versions and Intel Macs should work, but taking other apps out of full screen relies on undocumented macOS behaviour and may not work there; the rest of the lock still does. Please open an issue if something breaks.
- The Spotify desktop app (optional, for music controls).
- An iPhone with Text Message Forwarding enabled for this Mac if you want SMS (green bubble) texts to unlock. iMessages work without it.

## Install

1. Download `FocusLock.dmg` from the Releases page.
2. Open it, open FocusLock and click "Move to Applications" (or drag it there).
3. The app isn't notarized by Apple yet, so the first time macOS will refuse to open it. Go to System Settings > Privacy & Security, scroll down and click "Open Anyway".

## One-time setup

- **Spotify control:** macOS asks for permission to control Spotify. You can also use the button on the last page of the tutorial.
- **Accessibility (optional):** for app and website locks, so FocusLock can take other apps out of full screen while you focus. The launcher asks the first time you pick that mode, or use the button in the tutorial.
- **Full Disk Access for text unlock:** go to System Settings > Privacy & Security > Full Disk Access and add FocusLock. This is needed only to read incoming messages from the local Messages database.

## Privacy

Everything stays on your Mac. FocusLock reads new messages from the local Messages database only while a lock is active, and only to look for your code. It stores only a SHA-256 hash of the code for checking, plus a copy of the code readable only by your user account, which is shown in the app. While a lock runs, that copy is moved into your login keychain and the app hides it, so it can't be looked up during a break; it comes back when the lock ends. The only network requests are downloading the current song's album art from Spotify's image server, and, when the launcher opens, asking GitHub for the latest FocusLock release (turn this off with FocusLock > Check for Updates Automatically). There are no analytics and no accounts.

## While a lock runs

During a Pomodoro break or in app and website mode you can use Finder and Terminal, so the lock doesn't trust the files in `~/Library/Application Support/FocusLock`. It keeps its own copy of the session from when it started (end time, Pomodoro and focus settings, code hashes and its LaunchAgent) and puts back any of those files that are deleted, edited or added. A copy is also kept in FocusLock's preferences, so a lock that's killed comes back with the same session, and a lock stopped with `launchctl` loads itself again. The code ends the lock the usual ways: the lock screen, the timer bar, a text, or `focuslock unlock`.

## Updates

The launcher checks GitHub for a newer release each time it opens and shows a banner when there is one; FocusLock > Check for Updates checks on demand. Download the DMG from the release page and drag FocusLock into Applications to replace the old copy (not during a lock).

## Command line

The app bundle includes a CLI at `FocusLock.app/Contents/Resources/focuslock`. `focuslock unlock` needs the code (pass it as an argument or type it when asked), so it can't be used to skip a Pomodoro break; the running lock checks the code against its own copy of the session; it also works over SSH from another machine, since Terminal is blocked while locked.

```
Usage:
  focuslock start DURATION   Lock the screen for DURATION (e.g. 60, 90m, 1h, 1h30m, 45s)
  focuslock DURATION         Shorthand for start
  focuslock until TIME       Lock until a clock time (e.g. 10pm, 10:30pm, 22:00)
  focuslock TIME             Shorthand, when TIME has am/pm or a colon
  focuslock unlock [CODE]    Emergency unlock (needs the code)
  focuslock status           Show lock status
  focuslock passcode         Generate a new 40-digit passcode
  focuslock textphrase       Set a phrase that unlocks when texted
  focuslock textphrase off   Disable text-message unlock
  focuslock pomodoro [25/5x4]  Focus/break rounds (minutes; s suffix for seconds)
  focuslock pass             End the lock with an emergency pass, if one is left
  focuslock extend [DURATION]  Add time to the running lock (default 15m; not Pomodoro)

  Options for start, until and pomodoro:
    --app APP          Stay in chosen apps (repeatable)
    --site SITE        Limit browsers to these websites (needs a browser in --app).
                       A path such as youtube.com/feed works too.
    --block            Block the --app apps and --site sites instead, and leave the rest open
    --category NAME    With --block: block a preset list (social, video, news, shopping, games)
    --keyword WORD     With --block: block pages whose address contains WORD
    --network          With --block: also block the sites in every browser and app
                       (needs the website blocker: focuslock netblock install)
    --profile NAME     Use a saved profile

  focuslock profile list|add|remove      Saved lock setups (focuslock profile add for options)
  focuslock schedule list|add|remove|on|off  Weekly locks that start by themselves
  focuslock history [--all|clear]        Focus time, streak and recent sessions
  focuslock passes [0-3]                 Emergency passes a week (raising takes a week)
  focuslock netblock status|install|uninstall  Website blocker for every browser
  focuslock setup            Run the Spotify permission setup
  focuslock help             Show this help
```

## Building from source

You need the Xcode command line tools. `tests/run.sh` runs the tests (CI runs them, plus `./build.sh`, on every push and pull request). Some logic exists twice, once in the zsh CLI and once in Swift; the tests check both copies give the same results.

- `./build.sh` builds `build/FocusLock.app`.
- `./build.sh --install` installs to `~/Applications` and the CLI to `~/.local/bin`.
- `./package.sh` makes `dist/FocusLock.dmg`.
- `tools/make_icns.sh` builds the icon.

The version shown in the app comes from the latest `v*` git tag, and the build number from the commit count.

## Releasing

Push a version tag, for example `git tag v1.1 && git push origin v1.1`. The Release workflow builds the DMG on a Mac runner, signs it with the Developer ID certificate, notarizes and staples it, and attaches it to a GitHub release for that tag. It needs these repository secrets (Settings > Secrets and variables > Actions):

- `MACOS_CERTIFICATE_P12`: your "Developer ID Application" certificate and private key, exported from Keychain Access as .p12 and base64 encoded (`base64 -i cert.p12 | pbcopy`).
- `MACOS_CERTIFICATE_PASSWORD`: the password you set when exporting the .p12.
- `APPLE_ID`: the Apple ID email of your developer account.
- `APPLE_TEAM_ID`: your 10 character Team ID (developer.apple.com > Account > Membership).
- `APPLE_APP_PASSWORD`: an app-specific password from appleid.apple.com.

Without the certificate secrets the workflow still publishes an unsigned DMG. To sign and notarize locally instead, see the comments at the top of `package.sh`.

## Uninstall

When no lock is running, run these in Terminal, then delete FocusLock from Applications:

```
~/Applications/FocusLock.app/Contents/Resources/focuslock netblock uninstall 2>/dev/null || /Applications/FocusLock.app/Contents/Resources/focuslock netblock uninstall
launchctl bootout gui/$(id -u)/com.focuslock.agent 2>/dev/null
launchctl bootout gui/$(id -u)/com.focuslock.scheduler 2>/dev/null
launchctl bootout gui/$(id -u)/com.focuslock.menubar 2>/dev/null
rm -f ~/Library/LaunchAgents/com.focuslock.agent.plist ~/Library/LaunchAgents/com.focuslock.scheduler.plist ~/Library/LaunchAgents/com.focuslock.menubar.plist
rm -rf ~/Library/Application\ Support/FocusLock
defaults delete com.focuslock.app 2>/dev/null
```

The first line removes the website blocker, if you installed it, and asks for your password. The last line also deletes your emergency code and text-unlock settings. You can then remove FocusLock from System Settings > Privacy & Security > Accessibility and Full Disk Access.

## Safety

FocusLock is designed to be hard to escape. Before you give your code away, test a short lock and test text unlock with the person holding your code. If something goes wrong, the lock still ends by itself when the timer runs out. This software is provided without warranty; see LICENSE.

## License

Copyright (C) 2026 Slydog25. Licensed under the GNU General Public License v3.0 (see LICENSE). You may use, modify and share it. If you distribute a modified version, it must also be released under GPL-3.0 with its source.

## Trademarks

FocusLock is not affiliated with or endorsed by Spotify or Apple. Spotify is a trademark of Spotify AB; Mac and macOS are trademarks of Apple Inc. If you distribute a modified version, please give it a different name and icon so it isn't confused with this project.
