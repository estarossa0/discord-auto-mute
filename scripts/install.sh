#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_SRC="$REPO_ROOT/build/DiscordAutoMute.app"
INSTALL_DIR="$HOME/tools/discord-auto-mute"
INSTALL_APP="$INSTALL_DIR/DiscordAutoMute.app"
CONFIG_DIR="$HOME/.config/discord-auto-mute"
CONFIG_FILE="$CONFIG_DIR/config.ts"
DEFINE_CONFIG_FILE="$CONFIG_DIR/define-config.ts"
LOG_DIR="$HOME/Library/Logs"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_LABEL="local.discord.automute"
PLIST_PATH="$PLIST_DIR/$PLIST_LABEL.plist"

if [ ! -d "$APP_SRC" ]; then
  echo "ERROR: $APP_SRC not found. Run 'make build' first." >&2
  exit 1
fi

mkdir -p "$INSTALL_DIR" "$CONFIG_DIR" "$LOG_DIR" "$PLIST_DIR"
rm -rf "$INSTALL_APP"
cp -R "$APP_SRC" "$INSTALL_APP"
cp "$REPO_ROOT/config/define-config.ts" "$DEFINE_CONFIG_FILE"

if [ ! -f "$CONFIG_FILE" ]; then
  cp "$REPO_ROOT/config.example.ts" "$CONFIG_FILE"
  echo "Installed default config at $CONFIG_FILE"
else
  echo "Preserved existing config at $CONFIG_FILE"
fi

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$PLIST_LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$INSTALL_APP/Contents/MacOS/DiscordAutoMute</string>
		<string>--log-file</string>
		<string>$LOG_DIR/discord-auto-mute.log</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>StandardErrorPath</key>
	<string>$LOG_DIR/discord-auto-mute.err.log</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST_PATH"
launchctl bootout "gui/$(id -u)/$PLIST_LABEL" 2>/dev/null || true
sleep 0.3
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"

echo "Installed and started $PLIST_LABEL."
if [ ! -f "$CONFIG_DIR/rpc-tokens.json" ]; then
  echo "Next step: run 'make auth' to authorize Discord Local RPC."
fi
