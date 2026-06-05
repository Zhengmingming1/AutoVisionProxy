#!/bin/zsh
set -euo pipefail

LABEL="com.autovision.proxy"
PLIST_DST="$HOME/Library/LaunchAgents/$LABEL.plist"

launchctl bootout "gui/$(id -u)" "$PLIST_DST" >/dev/null 2>&1 || true
rm -f "$PLIST_DST"

echo "Uninstalled $LABEL"
