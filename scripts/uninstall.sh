#!/usr/bin/env bash
set -euo pipefail

PLIST_LABEL="local.discord.automute"
PLIST_PATH="$HOME/Library/LaunchAgents/$PLIST_LABEL.plist"
INSTALL_DIR="$HOME/tools/discord-auto-mute"

launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || true
rm -f "$PLIST_PATH"
rm -rf "$INSTALL_DIR"

echo "Unloaded $PLIST_LABEL and removed $INSTALL_DIR."
echo "Config and tokens in ~/.config/discord-auto-mute were preserved (delete manually if desired)."
