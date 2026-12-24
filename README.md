# dock-on-desktop

Keeps the macOS Dock on screen until a window needs its place, and auto-hides it only then.

- **No window reaches the Dock's place:** the Dock stays on screen. This includes an empty desktop and windows beside or above the Dock.
- **A window overlaps it:** the Dock is hidden and appears on hover, as with regular auto-hide.

Auto-hide stays on the whole time. Simply switching it off while there is room makes the Dock claim screen space, so macOS shrinks hidden windows and they visibly jump back to full size when you reopen them. Here the Dock is only kept revealed, so windows are never resized.

## Before you install

> [!WARNING]
> This project loads a library into the Dock process, which macOS allows only while **System Integrity Protection (SIP) is disabled**. Turning SIP off removes a protection of the whole system, not just of the Dock. Install this only if you understand and accept that.

Requirements:

- Apple silicon Mac
- SIP disabled: in macOS Recovery, open Terminal, run `csrutil disable` and restart
- Xcode or the Command Line Tools (`xcode-select --install`)
- An administrator account

It relies on private macOS APIs, so a macOS update can stop it from working. See [After a macOS update](#after-a-macos-update).

## Install

Turn on auto-hide first; without it the library does nothing. The last two settings are optional and make the Dock appear without a delay and with a faster animation:

```bash
defaults write com.apple.dock autohide -bool true
defaults write com.apple.dock autohide-delay -float 0
defaults write com.apple.dock autohide-time-modifier -float 0.45
killall Dock
```

Then build and install:

```bash
./install.sh
```

The script asks for an administrator password once and restarts the Dock. After that, everything starts at login. To update, run `./install.sh` again.

It installs:

| Path | Purpose |
| --- | --- |
| `~/Library/Application Support/dock-on-desktop/` | The agent and the `reload` file it uses to request a library load |
| `~/Library/LaunchAgents/local.dock-on-desktop.plist` | Starts the agent at login |
| `/Library/Application Support/dock-on-desktop/dock-hold.dylib` | The library loaded into the Dock, owned by root |
| `/Library/LaunchDaemons/local.dock-on-desktop.loader.plist` | Root job that restarts the Dock with the library |

## Uninstall

```bash
./uninstall.sh
```

This removes the files above and restarts the Dock without the library. Your Dock settings and SIP stay as they are. To turn SIP back on, run `csrutil enable` in macOS Recovery.

## How it works

**The agent** ([main.swift](main.swift)) runs as the logged-in user and decides whether a window covers the Dock's place. It listens to WindowServer events (window shown, hidden, created, destroyed, moved, resized) and to app, Space, wake, display and Dock size changes. There is no polling. After an event it checks the window list immediately, again 10 ms later for the rest of the burst, and once more 250 ms after the last event. While a window is being dragged or resized, the agent looks at that window alone and does the full check only when it reaches or leaves the Dock.

A window counts if it is on the normal window level, is not transparent, is at least 40 × 40 points, and overlaps the rectangle the Dock takes when shown. Windows on other displays and in the corners beside the Dock don't.

**The library** ([dock-hold.m](dock-hold.m)) runs inside the Dock. While the agent asks for it, the library:

- reveals the Dock and blocks `startAutoHide`, so the Dock stays in the same state as under the pointer
- skips the repeated reveal that would otherwise cut the magnification animation short when the pointer enters the Dock

It also tells the agent how far a shown Dock reaches into the screen. With auto-hide on, macOS itself reports only the Dock's position and length along the edge.

The two talk through Darwin notifications named `user.uid.<uid>.dock-on-desktop.hold`, `.ready` and `.inset`.

**The loader** is a root `launchd` job, because only root may start the Dock with an extra library. When the agent touches the `reload` file, the loader runs `launchctl debug` with `DYLD_INSERT_LIBRARIES` and restarts the Dock.

### If something goes wrong

- The library is loaded for a single Dock start. If the Dock quits or crashes, macOS brings it back clean, and the agent then requests the library again.
- If the Dock quits within 30 seconds of loading the library, the agent stops instead of retrying, so a crash cannot repeat in a loop.
- If the agent quits, the library notices and returns the Dock to regular auto-hide.

After the agent has stopped itself, it starts again at the next login or when you run `./install.sh`.

## Performance

Measured on an M3 Pro:

| | |
| --- | --- |
| Window moved off the Dock's place, or hidden → Dock starts to appear | 10–31 ms |
| Agent CPU while a window is being dragged | about 0.7% of one core |
| Agent memory | about 29 MB |

The reveal animation comes on top of that; `autohide-time-modifier` sets its length. A minimized window counts until its animation ends.

## Troubleshooting

Check that the running Dock has the library. Both commands should print the same process ID:

```bash
pgrep -x Dock
notifyutil -g user.uid.$(id -u).dock-on-desktop.ready
```

Look for messages from the library:

```bash
/usr/bin/log show --last 10m --predicate 'process == "Dock" AND eventMessage CONTAINS "dock-on-desktop"'
```

To watch the agent's decisions, stop the installed copy and run it in a terminal:

```bash
launchctl bootout gui/$(id -u)/local.dock-on-desktop
~/Library/Application\ Support/dock-on-desktop/dock-on-desktop --log
```

Press Ctrl-C to stop it, then start the installed copy again:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.dock-on-desktop.plist
```

### After a macOS update

Before changing anything, the library checks that the Dock methods it needs still exist with the expected signatures. If they don't, it leaves the Dock untouched and logs `this version of the Dock is not supported`. The agent likewise exits if a private function it needs is missing. In both cases you get regular auto-hide.

An update can also turn SIP back on. Check with `csrutil status`.

## Limitations

- Replacing a window that covers the Dock with another one can make the Dock appear for a moment if the gap between them is noticeable.
- Developed and tested on one machine: macOS 27.3 beta (26C5047e), M3 Pro, with one and two displays, Dock at the bottom.
- Not tested yet: the Dock on the left or right edge, moving the Dock to another display, a full restart of the Mac, `uninstall.sh`, other macOS versions.
