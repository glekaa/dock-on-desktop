#!/bin/bash
# Builds and installs dock-on-desktop. Asks for the administrator password once:
# macOS lets only root start the Dock with an extra library (and only while SIP is off).
set -euo pipefail

LABEL=local.dock-on-desktop
SYSTEM_DIR="/Library/Application Support/dock-on-desktop"
DAEMON="/Library/LaunchDaemons/$LABEL.loader.plist"

if [ "${1:-}" = --root ]; then
    library=$2 user=$3 request=$4
    install -d -o root -g wheel -m 755 "$SYSTEM_DIR"
    install -o root -g wheel -m 644 "$library" "$SYSTEM_DIR/dock-hold.dylib"
    dock="gui/$user/com.apple.Dock.agent"
    # `launchctl debug` applies to a single start, so a crashing Dock always comes back clean.
    command="/bin/launchctl debug $dock --environment 'DYLD_INSERT_LIBRARIES=$SYSTEM_DIR/dock-hold.dylib' && /bin/launchctl kickstart -k $dock"
    rm -f "$DAEMON"
    plutil -create xml1 "$DAEMON"
    plutil -insert Label -string "$LABEL.loader" "$DAEMON"
    plutil -insert ProgramArguments -array "$DAEMON"
    plutil -insert ProgramArguments.0 -string /bin/sh "$DAEMON"
    plutil -insert ProgramArguments.1 -string -c "$DAEMON"
    plutil -insert ProgramArguments.2 -string "$command" "$DAEMON"
    plutil -insert WatchPaths -array "$DAEMON"
    plutil -insert WatchPaths.0 -string "$request" "$DAEMON"
    chown root:wheel "$DAEMON"
    chmod 644 "$DAEMON"
    launchctl bootout "system/$LABEL.loader" 2>/dev/null || true
    launchctl bootstrap system "$DAEMON"
    exit
fi

cd "$(dirname "$0")"
csrutil status | grep -q disabled || { echo "SIP is on: the Dock would refuse the library." >&2; exit 1; }

DIR="$HOME/Library/Application Support/dock-on-desktop"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

swiftc -O -swift-version 5 -o "$BUILD/dock-on-desktop" main.swift
clang -arch arm64e -dynamiclib -O2 -Wall -Wextra -fno-objc-arc -framework Foundation -o "$BUILD/dock-hold.dylib" dock-hold.m

mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
[ -e "$DIR/reload" ] || : > "$DIR/reload"
osascript -e 'on run argv' \
    -e 'do shell script "/bin/bash " & quoted form of item 1 of argv & " --root " & quoted form of item 2 of argv & " " & quoted form of item 3 of argv & " " & quoted form of item 4 of argv with prompt "dock-on-desktop: install the job that loads the library into the Dock." with administrator privileges' \
    -e 'end run' "$PWD/install.sh" "$BUILD/dock-hold.dylib" "$(id -u)" "$DIR/reload"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# A Dock that already runs an older copy of the library has to start clean.
if [ "$(notifyutil -g "user.uid.$(id -u).dock-on-desktop.ready" | awk '{print $2}')" != 0 ]; then
    launchctl kickstart -k "gui/$(id -u)/com.apple.Dock.agent"
    sleep 1
fi
install -m 755 "$BUILD/dock-on-desktop" "$DIR/dock-on-desktop"

rm -f "$AGENT"
plutil -create xml1 "$AGENT"
plutil -insert Label -string "$LABEL" "$AGENT"
plutil -insert ProgramArguments -array "$AGENT"
plutil -insert ProgramArguments.0 -string "$DIR/dock-on-desktop" "$AGENT"
plutil -insert RunAtLoad -bool true "$AGENT"
plutil -insert KeepAlive -dictionary "$AGENT"
plutil -insert KeepAlive.SuccessfulExit -bool false "$AGENT"
plutil -insert LimitLoadToSessionType -string Aqua "$AGENT"
plutil -insert ProcessType -string Interactive "$AGENT"
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed."
