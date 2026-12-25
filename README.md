# DiscordAutoMute (macOS)

Automatically mute Discord on macOS whenever a dictation or transcription app starts using your microphone, and unmute as soon as you finish — with **2–10 ms local latency**, **zero Accessibility permissions**, **zero virtual audio drivers**, and **full support across macOS Spaces, Fullscreen apps, and minimized windows**.

Works out of the box with **Wispr Flow**, **ChatGPT**, **Claude**, **T3 Code**, **Antigravity**, **Apple Dictation**, or any macOS app you add to `config.json`.

## Why it works so reliably

- **Real Discord mute icon & sound:** Calls Discord's local IPC socket (`$TMPDIR/discord-ipc-*`) directly via `SET_VOICE_SETTINGS`. You visibly see Discord mute and hear Discord's real mute/unmute chime.
- **Never unmutes a manually muted call:** Subscribes to Discord's `VOICE_SETTINGS_UPDATE` event in memory. If you were already muted before dictating, it leaves you muted when you stop.
- **Works everywhere on macOS:** Because it never touches UI windows or keyboard hooks, it works identically across Spaces/Desktops, native Fullscreen apps, hidden/minimized Discord, or closed-to-tray Discord.
- **Zero OS privilege friction:** No Accessibility permission, no Input Monitoring, no virtual HID driver, no virtual audio device, and no root daemon.
- **Native & lightweight:** Single compiled Swift LaunchAgent with a live macOS menu bar status icon (unmuted / muted / auto-muted / deafened / disconnected + quick toggles), CoreAudio push notifications (macOS 14.2+), hot-reloading config, and built-in 512 KB log rotation.

## Menu Bar

<p align="left">
  <img src="docs/assets/menubar-popup.png" alt="DiscordAutoMute macOS menu bar popup" width="210" />
</p>

- **Green mic:** Unmuted in an active Discord voice call
- **Monochrome mic:** Unmuted (idle / not in voice)
- **Orange slashed mic:** Auto-muted while dictating
- **Red slashed mic:** Manually muted
- **Red slashed speaker:** Deafened
- **Dimmed icon:** Discord RPC disconnected

Set `"showMenuBarOnlyInCall": false` in `~/.config/discord-auto-mute/config.json` to keep the icon visible even when not in a call, or `"showMenuBarIcon": false` to hide it completely.

## Requirements

- **macOS 14.2 (Sonoma) or later** (uses CoreAudio process objects `kAudioHardwarePropertyProcessObjectList` / `kAudioProcessPropertyIsRunningInput`)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **Python 3** (used only once for the OAuth2 authorization helper)
- **Discord Desktop** for macOS

## Quick Start

### 1. Create a personal Discord app (1-time, ~60 seconds)

Discord's local RPC `rpc.voice.write` scope is gated for public multi-user apps, so each user authorizes their own free personal app:

1. Open [Discord Developer Portal → Applications](https://discord.com/developers/applications) and click **New Application** (e.g. `DiscordAutoMute`).
2. Open **OAuth2** in the left sidebar.
3. Under **Redirects**, add `http://127.0.0.1` and click **Save Changes**.
4. Copy your **Client ID** and **Client Secret** (click *Reset Secret* if needed).

### 2. Build, authorize, and install

```bash
git clone https://github.com/estarossa0/discord-auto-mute.git
cd discord-auto-mute

# 1) One-time authorization (pops up Discord's native Authorize dialog)
make auth

# 2) Build DiscordAutoMute.app and install the login LaunchAgent
make install
```

Credentials and OAuth tokens are stored locally with `0600` permissions in `~/.config/discord-auto-mute/` and are refreshed automatically in the background.

### 3. Verify

```bash
make status     # Check RPC connection, mute state, and active mic apps
make test-mute  # Safe 2-second mute/restore test (refuses if already muted)
make logs       # Stream ~/Library/Logs/discord-auto-mute.log
```

## Configuration

Edit `~/.config/discord-auto-mute/config.json` — changes **hot-reload automatically** without restarting the daemon. A local [config.schema.json](config.schema.json) is installed alongside it so editors (VS Code, Cursor, Zed, JetBrains, etc.) provide full autocomplete, hover docs, and validation via `"$schema"`:

```json
{
  "$schema": "./config.schema.json",
  "showMenuBarIcon": true,
  "requireDiscordMicActive": true,
  "releaseDelayMs": 250,
  "discordBundlePrefixes": [
    "com.hnc.Discord"
  ],
  "triggerBundlePrefixes": [
    "com.electron.wispr-flow",
    "com.openai.",
    "com.anthropic.claudefordesktop",
    "com.t3tools.t3code",
    "com.google.antigravity",
    "com.apple.SpeechRecognitionCore",
    "com.apple.DictationIM",
    "com.apple.assistantd"
  ],
  "triggerProcessNames": []
}
```

### Adding another app

Run `make watch` and trigger dictation in the new app to see its exact CoreAudio bundle ID:

```bash
make watch
# [2026-12-24T19:00:00Z] MIC ACTIVE: com.hnc.Discord.helper.Renderer(pid=34271), com.example.dictation.helper(pid=51200)
```

Add the bundle ID prefix (e.g. `"com.example.dictation"`) to `triggerBundlePrefixes` in `~/.config/discord-auto-mute/config.json`.

### Config options

| Field | Default | Description |
|---|---|---|
| `showMenuBarIcon` | `true` | Show live Discord mute/deafen icon and quick-toggle menu in the macOS menu bar. |
| `showMenuBarOnlyInCall` | `true` | Only display the menu bar icon while you are in an active Discord voice channel or call (via `VOICE_CHANNEL_SELECT` RPC). |
| `requireDiscordMicActive` | `true` | Only mute when Discord itself has an active microphone stream (i.e. you're in a voice channel/call). |
| `releaseDelayMs` | `250` | Debounce delay (ms) after mic capture stops before unmuting Discord. |
| `discordBundlePrefixes` | `["com.hnc.Discord"]` | Bundle ID prefixes identifying Discord (covers both Electron `com.hnc.Discord.helper.Renderer` and native Phoenix `com.hnc.Discord`). |
| `triggerBundlePrefixes` | *(see above)* | Bundle ID prefixes of transcription/dictation apps that should mute Discord while recording. |
| `triggerProcessNames` | `[]` | Optional case-insensitive process name substrings for binaries without a bundle ID. |

## Uninstall

```bash
make uninstall
```

To also remove saved config and OAuth tokens:

```bash
rm -rf ~/.config/discord-auto-mute ~/Library/Logs/discord-auto-mute*.log
```

## Documentation

- [docs/RESEARCH.md](docs/RESEARCH.md) — Full engineering write-up of all 6 approaches we researched, built, and benchmarked (Local RPC, Virtual Microphone Gate, Accessibility `AXUIElement`, global `CGEvent`, direct `postToPid`, and Karabiner DriverKit VirtualHID) and why each succeeded or failed.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Technical details of the CoreAudio listener, Discord IPC framing, OAuth2 token refresh, mute ownership state machine, and privacy model.

## License

[MIT](LICENSE)
