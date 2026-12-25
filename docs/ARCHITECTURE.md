# Architecture

`DiscordAutoMute` is a single native macOS Swift executable packaged as a background app bundle (`LSUIElement = true`) and managed by a per-user `launchd` LaunchAgent (`local.discord.automute`).

```text
┌────────────────────────────────────────────────────────────────┐
│                     macOS CoreAudio (HAL)                      │
│  kAudioHardwarePropertyProcessObjectList                       │
│  kAudioProcessPropertyIsRunningInput (per process object)      │
└───────────────────────────────┬────────────────────────────────┘
                                │ Push notifications + 200ms active-call safety timer
                                ▼
┌────────────────────────────────────────────────────────────────┐
│                  AutoMuteController (serial queue)             │
│  • Matches Discord (com.hnc.Discord*) & trigger prefixes       │
│  • Hot-reloads ~/.config/discord-auto-mute/config.json         │
│  • Enforces mute ownership (never unmutes manual mutes)        │
│  • 250 ms release debounce + fresh CoreAudio re-check          │
│  • Resyncs listeners on NSWorkspace.didWakeNotification        │
└───────────────────────────────┬────────────────────────────────┘
                                │ Local Unix socket (2–10 ms)
                                ▼
┌────────────────────────────────────────────────────────────────┐
│                Discord Desktop ($TMPDIR/discord-ipc-0)         │
│  • SUBSCRIBE: VOICE_SETTINGS_UPDATE + VOICE_CHANNEL_SELECT     │
│  • SET_VOICE_SETTINGS: { "mute": true | false }                │
└────────────────────────────────────────────────────────────────┘
```

## Components

### 1. CoreAudio Mic Detector
- Queries `kAudioHardwarePropertyProcessObjectList` on `kAudioObjectSystemObject`.
- Attaches `AudioObjectAddPropertyListenerBlock` for `kAudioProcessPropertyIsRunningInput` to each process object as audio clients appear and removes listeners when they exit.
- Reads `kAudioProcessPropertyBundleID` (properly releasing the caller-owned `CFString` via `takeRetainedValue()`) and falls back to `proc_name(pid)` for unbundled binaries.
- Runs a 200 ms `DispatchSourceTimer` **only while Discord is actively capturing mic input or while `ownedMute == true`** to recover immediately if macOS drops a `1 -> 0` CoreAudio property callback.

### 2. Discord Local IPC Client (`DiscordRPCClient`)
- Scans `$TMPDIR/discord-ipc-0` through `discord-ipc-9` and connects over POSIX `AF_UNIX` `SOCK_STREAM` with `SO_NOSIGPIPE`.
- Uses Discord's 8-byte little-endian binary frame header: `[op: UInt32][length: UInt32][utf8 JSON payload]`.
  - `op = 0`: `HANDSHAKE` (`{"v": 1, "client_id": "..."}`)
  - `op = 1`: `FRAME` (`AUTHENTICATE`, `GET_VOICE_SETTINGS`, `SUBSCRIBE`, `SET_VOICE_SETTINGS`)
  - `op = 2`: `CLOSE`
  - `op = 3 / 4`: `PING` / `PONG`
- Maintains a dedicated background reader thread and reconnects automatically with exponential backoff (`1s` → `5s`) whenever Discord restarts.
- Proactively refreshes the OAuth2 access token via `POST https://discord.com/api/oauth2/token` (`grant_type=refresh_token`) when within 1 hour of expiry or if `AUTHENTICATE` rejects an expired token, writing `~/.config/discord-auto-mute/rpc-tokens.json` atomically with `0600` permissions.

### 3. Mute Ownership State Machine
All state transitions execute on a single serial `DispatchQueue`:

- **Already muted manually (`liveMute == true`):** Do nothing; never set `ownedMute = true`.
- **Unmuted + trigger active + Discord mic active:** Send `SET_VOICE_SETTINGS { mute: true }`; on confirmed response set `ownedMute = true`.
- **User manually unmutes during dictation:** `VOICE_SETTINGS_UPDATE` with `mute == false` immediately clears `ownedMute = false` and cancels any pending release.
- **All triggers inactive while `ownedMute == true`:** Wait `releaseDelayMs` (default 250 ms), re-read CoreAudio fresh to ensure no trigger restarted, then send `SET_VOICE_SETTINGS { mute: false }` and clear `ownedMute = false`.
- **Process shutdown (`SIGINT` / `SIGTERM`):** Synchronously sends `SET_VOICE_SETTINGS { mute: false }` if `ownedMute == true` so Discord is never left stuck muted on reload or logout.

## Security & Privacy

- **Zero UI/input privileges:** Does not request Accessibility, Input Monitoring, Screen Recording, or Microphone access.
- **Zero audio capture:** Never reads microphone samples; only queries CoreAudio boolean `isRunningInput` metadata.
- **Local secrets only:** `rpc-credentials.json` and `rpc-tokens.json` are stored under `~/.config/discord-auto-mute/` with `0600` permissions and excluded via `.gitignore`.
- **Bounded logs:** Logs to `~/Library/Logs/discord-auto-mute.log` with built-in rotation at 512 KB (`.log` + `.log.1`).
