# Research & Evaluated Approaches

Before settling on **CoreAudio Process Monitoring + Discord Local RPC**, we researched, prototyped, and experimentally tested six distinct macOS architectures against four non-negotiable requirements:

1. **Visible & audible mute confirmation:** Discord must show its real red mute icon and play its real mute/unmute chime (no silent audio tricks where a bug could silently leak speech).
2. **Rock-solid across macOS Spaces & Fullscreen:** Must work identically when dictating in another macOS Desktop/Space, a native Fullscreen app, or while Discord is minimized or closed to tray.
3. **Never unmute a manually muted call:** If you are already muted in Discord, starting and stopping transcription must leave you muted.
4. **Low open-source user friction:** No kernel extensions, no disabling SIP/Gatekeeper, no root daemons, and minimal setup.

---

## Summary Comparison Matrix

| Approach | Real Discord mute icon & sound | Works across Spaces / Fullscreen / minimized | Never unmutes if already muted | OS privileges / drivers needed | Verdict |
|---|---|---|---|---|---|
| **1. Discord Local RPC (`discord-ipc`)** | **Yes** | **Yes** | **Yes** (`VOICE_SETTINGS_UPDATE`) | **None** (1-time personal Discord app) | **Winner (shipped)** |
| **2. Virtual Microphone Gate (`BlackHole 2ch` + CoreAudio AUHAL)** | No (friends hear silence; icon stays unmuted) | **Yes** | **Yes** (independent of Discord mute) | Signed HAL audio driver (`BlackHole 2ch`) + Mic permission | Best pure-audio alternative; rejected because user wanted real mute icon/sound |
| **3. macOS Accessibility (`AXUIElement` `AXPress`)** | **Yes** | **No** (breaks across Spaces/Fullscreen/minimized) | **Yes** (reads `AXValue`) | Accessibility permission | Built & tested; rejected due to Space/window fragility |
| **4. Software Global Keybinds (`CGEvent` → `.cghidEventTap`)** | N/A | **No** | Yes (if Push-to-Mute worked) | Accessibility + Discord Input Monitoring | Built & tested; Discord's hardware HID hook ignored all software `CGEvent`s |
| **5. Direct PID Events (`CGEvent.postToPid` → `Cmd+Shift+M`)** | **Yes** | **Yes** | **No** (blind toggle; cannot read mute state across Spaces) | Accessibility permission | Built & tested; works across Spaces, rejected due to toggle-desync risk |
| **6. Karabiner DriverKit VirtualHID + Push-to-Mute** | **Yes** (theoretically; unverified) | **Yes** (theoretically) | **Yes** (hold-based Push-to-Mute) | DriverKit System Extension + root daemon + Discord keybind | Rejected for high open-source install friction |

---

## Part A: Detailed Findings on Each Muting Mechanism

### 1. Discord Local RPC (`$TMPDIR/discord-ipc-*`) — **Winner**

Discord Desktop exposes a local Unix domain socket (`discord-ipc-0`..`9`) implementing binary-framed JSON-RPC (`<uint32 op, uint32 len, utf8 json>`).

- **Verified live results:**
  - `GET_VOICE_SETTINGS`, `SET_VOICE_SETTINGS`, and `SUBSCRIBE(VOICE_SETTINGS_UPDATE)` all work on a free personal Discord Developer application (`rpc`, `rpc.voice.read`, `rpc.voice.write` scopes) after a single native in-app **Authorize** click.
  - Measured round-trip mute/unmute latency in live calls: **2.4–6.9 ms** (100% local Unix socket; zero internet traffic during mute/unmute).
  - Works identically across all macOS Spaces, Fullscreen desktops, minimized windows, and closed-to-tray states.
  - Live `VOICE_SETTINGS_UPDATE` events keep mute state in memory (`0 ms` read latency), guaranteeing we never unmute a manually muted call and immediately release ownership if the user manually unmutes during dictation.
- **Trade-offs:**
  - Discord marks `rpc.voice.write` as a partner-approved scope for public multi-user apps, so self-hosted/open-source users create their own free personal app in the Discord Developer Portal (~60 seconds once).
  - Rapid repeated `AUTHENTICATE` calls from separate short-lived CLI invocations can trigger a brief local rate-limit (~25s); the persistent daemon authenticates once and stays connected.

---

### 2. Virtual Microphone Gate (`BlackHole 2ch` / Custom `AudioServerPlugIn` + CoreAudio Gate)

**Design:** Set Discord's Input Device once to a virtual microphone (`BlackHole 2ch`). All dictation apps continue using the real physical mic (System Default Input). A lightweight CoreAudio daemon captures the real mic only while Discord has active input on BlackHole (+3–5s hold-off), resamples via two `AUHAL` units + a lock-free SPSC ring buffer to 48 kHz stereo, and applies a 5 ms click-free gain ramp to digital silence (`0.0f`) whenever a transcription app activates the mic.

- **Strengths:**
  - Completely decoupled from Discord — immune to UI updates, Electron vs. native/Rust Phoenix rewrites, Spaces, Fullscreen, minimized windows, or Discord RPC policy changes.
  - Zero Accessibility permission and zero keybind/modifier collisions.
  - Fails closed for privacy (if the daemon crashes, BlackHole outputs silence).
- **Important engineering nuances identified during design:**
  - **Stock notarized `BlackHole 2ch` over custom HAL plug-in for v1:** Avoids ad-hoc `AudioServerPlugIn` signing/loading issues on modern Apple Silicon macOS without weakening security controls.
  - **On-demand capture is mandatory:** Always-on mic capture keeps macOS's orange mic indicator lit permanently and forces Bluetooth headsets (e.g. Sony WH-1000XM6 / AirPods) into 16 kHz Hands-Free Profile (HFP) call mode continuously.
  - **Clock drift:** Independent USB mic clocks and BlackHole's host clock drift by tens of ppm; re-centering the ring buffer during silence/gates prevents buffer underrun/overflow without needing an Aggregate Device (which behaves poorly with Bluetooth hot-swaps).
  - **Mic priority list:** Preferring USB/built-in mics (`DJI MIC MINI` → `MacBook Pro Microphone`) avoids macOS auto-switching input to a Bluetooth headset mic on connect.
- **Why we did not ship it:**
  - Discord's own mute icon never turns red and Discord never plays its mute/unmute chime. If the user accidentally changes Discord's input device back to the physical mic, dictation leaks with no obvious Discord-side indicator.

---

### 3. macOS Accessibility (`AXUIElement` + `AXPress`) — **Built & Tested, Then Replaced**

**Design:** Enable `AXManualAccessibility` on Discord's main process, locate the self-mute `AXCheckBox` (`AXSubrole = AXSwitch`, `AXDescription = "Mute"`) anchored by proximity to its sibling `"Deafen"` control, read `AXValue` (`0` = unmuted, `1` = muted), and trigger `kAXPressAction`.

- **What worked:**
  - Reliably found the exact Mute switch and toggled Discord in the background without stealing focus **when Discord was on the same macOS Space**.
  - Correctly read `AXValue` (`0 -> 1 -> 0`) so manually muted calls were never unmuted.
- **Why it failed in real multi-Space workflows:**
  - **Space-scoped `AXWindows`:** macOS `kAXWindowsAttribute` only returns windows on the currently active Space. Switching to another Desktop or Fullscreen app caused `findMuteButton()` to return empty.
  - **Stale cached handles:** Caching the `AXUIElement` handle helped briefly across Spaces, but Electron/React re-renders periodically invalidated the handle, forcing the user to manually switch back to Discord's Space to "re-warm" it.
  - **Scan budget vs. large DOMs:** Adding a 150 ms traversal budget caused scans to time out inside Discord's chat message pane before reaching the bottom-left user bar.
  - **Additional open-source drawbacks:** English-only label matching (`"Mute"` / `"Deafen"`), broken when Discord is minimized or has Settings open, Electron `AXManualAccessibility` runtime overhead, and Accessibility TCC invalidation on every ad-hoc rebuild.

---

### 4. Software Global Keybinds (`CGEvent` → `.cghidEventTap`) — **Built & Tested, Failed**

**Design:** Bind an unused bare key (e.g. `F19`, `F13`, `Numpad *`, or `\`) to Discord's **Push to Mute** global keybind so holding `keyDown` during transcription mutes Discord with zero desync even if already muted.

- **Experimental results on macOS:**
  - **Keybind recorder test:** Synthetic `CGEvent` presses for `F19`, `F13`, `F14`, `F15`, `Numpad =`, `Numpad *`, and `F12` caused Discord's recorder to exit with `No Keybind Set`, whereas a physical keypress (`Caps Lock` or `\`) recorded immediately.
  - **Runtime Push-to-Mute test:** Even after physically binding `\` to **Push to Mute**, sending `\` via `.hidSystemState` → `.cghidEventTap` (and via `postToPid`) did **not** trigger Discord's Push-to-Mute.
- **Root cause:** Discord's macOS global keybind engine (`discord_utils`) hooks low-level hardware HID input (`IOHIDManager`), which ignores Quartz WindowServer `CGEvent`s.
- **Secondary problem with modifier combos (e.g. `Cmd+Ctrl+Shift+Opt+X`):** Holding modifiers down for Push-to-Mute during dictation breaks mouse clicks, scrolling, and clipboard paste (`Cmd+V`) used by tools like Wispr Flow.

---

### 5. Direct PID Events (`CGEvent.postToPid` → `Cmd+Shift+M`) — **Built & Tested, Works Cross-Space**

**Surprising finding:** Unlike custom Push-to-Mute keybinds, sending Discord's built-in **`Cmd+Shift+M`** directly to Discord's process ID via `CGEvent.postToPid(discordPid)` **did** toggle Discord mute across macOS Spaces, playing Discord's real mute sound and flipping the red icon without touching the frontmost app or global modifiers.

- **Why it works:** `Cmd+Shift+M` is handled by Electron/Chromium's in-app web keyboard listener rather than `discord_utils`'s hardware HID hook.
- **Why we rejected it:** It is a blind toggle. Because Discord exposes no cross-Space mute state without Local RPC, sending `Cmd+Shift+M` when you are already manually muted on another Space would unmute you.

---

### 6. Karabiner-DriverKit-VirtualHIDDevice + Push-to-Mute

**Design:** Install Karabiner's DriverKit virtual keyboard extension to emit hardware-level HID reports (`F19` down/up) that `IOHIDManager` sees like a real USB keyboard, driving Discord's Push-to-Mute across all Spaces with zero toggle desync.

- **Why we rejected it:**
  - High friction for open-source users: requires installing a third-party DriverKit `.pkg`, approving a macOS System Extension, running a privileged root client, and manually binding a key in Discord.
  - Direct `IOHIDUserDeviceCreateWithProperties` in a standalone app is restricted by Apple's `com.apple.developer.hid.virtual.device` entitlement.
  - Still unverified whether Discord's `discord_utils` accepts Karabiner virtual HID reports across Fullscreen Spaces without colliding with held physical dictation hotkeys.

---

## Part B: Detecting Transcription Start & Stop

### What we shipped: CoreAudio `kAudioProcessPropertyIsRunningInput` + Active-Call Safety Timer

macOS 14.2+ CoreAudio process objects (`kAudioHardwarePropertyProcessObjectList`) expose `kAudioProcessPropertyIsRunningInput` per PID/bundle ID with **zero special permissions**.

- **Important macOS quirk discovered live:** Some Chromium/Electron audio helpers reliably fire the `kAudioProcessPropertyIsRunningInput` listener on `0 -> 1` (mic start) but occasionally drop the `1 -> 0` (mic stop) notification.
- **Our fix:** Keep pure event-driven listeners when idle (zero polling when not in a Discord call), and enable a lightweight **200 ms safety timer** only while Discord has active mic input or while we own an active mute. This keeps CPU negligible while guaranteeing mute never sticks.
- **Conservative error handling:** Failed CoreAudio reads are treated as `unknown` (holding current mute state) rather than `inactive`, avoiding premature unmuting during audio device switches or transient HAL hiccups.

### Known limitation & future improvement: Warm Microphones

`kAudioProcessPropertyIsRunningInput` measures active audio capture, not transcription intent:
- **Wispr Flow (`com.electron.wispr-flow.helper`)** and **T3 Code (`com.t3tools.t3code.helper`)** open and close capture tightly around dictation (~1–3s cycles).
- **ChatGPT (`com.openai.codex.helper`)** closes quickly (~2s) in short dictation mode, but can keep its mic stream warm for up to ~45 seconds in certain voice sessions.
- **Future hybrid enhancement (optional):** Because the app you are actively dictating into is always the **frontmost window on the active Space**, an optional per-app recording-UI observer + warm-session suppression state machine could end ChatGPT's mute early once its recording UI disappears while safely re-arming if a second dictation starts inside the same warm session.
