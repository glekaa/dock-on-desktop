#!/bin/bash
# Removes everything install.sh added and restarts the Dock without the library.
set -euo pipefail
LABEL=local.dock-on-desktop
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -f "$HOME/Library/Application Support/dock-on-desktop/"{dock-on-desktop,reload}
rmdir "$HOME/Library/Application Support/dock-on-desktop" 2>/dev/null || true
osascript -e 'do shell script "launchctl bootout system/local.dock-on-desktop.loader; rm -f /Library/LaunchDaemons/local.dock-on-desktop.loader.plist \"/Library/Application Support/dock-on-desktop/dock-hold.dylib\"; rmdir \"/Library/Application Support/dock-on-desktop\"" with prompt "dock-on-desktop: remove the library and its loader." with administrator privileges'
launchctl kickstart -k "gui/$(id -u)/com.apple.Dock.agent"
echo "Removed."
