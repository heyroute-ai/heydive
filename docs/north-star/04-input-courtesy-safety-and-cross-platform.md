# 04 — Input Courtesy, Safety Guardrails & Cross-Platform Parity

A desktop agent that fights the user's hand or types blindly into a root terminal is unusable in daily work. HeyDive enforces **hardware-level human courtesy** and **defense-in-depth safety guardrails** on every supported OS.

---

## 1. Human-First Input Courtesy ("Quiet Periods")

### 1.1 Synthetic vs. Physical HID Event Discrimination
- Every synthetic mouse or keyboard event injected by HeyDive carries a platform-native magic stamp:
  - **macOS**: `CGEventField.eventSourceUserData = 0x48444956` (`"HDIV"`).
  - **Windows**: `MOUSEINPUT.dwExtraInfo` / `KEYBDINPUT.dwExtraInfo = 0x48444956`.
- A parallel physical input observer (`NSEvent` global monitor / `IOHID` on macOS; `WM_INPUT` Raw Input on Windows) watches all incoming HID activity and ignores events carrying `0x48444956`.

### 1.2 Three Tunable Quiet Periods
Whenever genuine human activity is detected, HeyDive suspends pending synthetic input for the corresponding quiet window:
1. **Pointer Quiet Period** (`default 650 ms`): Pause before clicks and drag starts resume after the user moves the physical mouse.
2. **Keyboard Quiet Period** (`default 900 ms`): Pause before keyboard commands, clicks, or drags resume after any physical key or modifier press.
3. **Click Quiet Period** (`default 800 ms`): Pause before automated commands resume after the user physically clicks, drags, or scrolls.

### 1.3 Clean State Recovery & OS Input Quirks
- **Automatic Modifier/Button Teardown**: Any emergency stop, disconnect, display switch, or unhandled error immediately releases all held mouse buttons, virtual keycodes, and modifier flags so the user's OS is never left with a stuck `Shift` or `Command`/`Ctrl` key.
- **Inter-Keystroke Cadence**: Configurable `Text Event Delay` (default `0.25–8 ms` depending on target app compatibility; `0 ms` instant mode).
- **macOS Period Substitution Guard**: Temporarily snapshots and guards `NSAutomaticPeriodSubstitutionEnabled` during rapid synthetic typing so double spaces are not unexpectedly rewritten into periods, restoring the user's exact preference afterward.
- **Secure Input Detection**: Monitors `CGSession` `secureInputPID` on macOS and UAC / Winlogon Secure Desktop transitions on Windows; surfaces an optional `Virtual Input Debug HUD` showing Secure Input owner PID and borrowed focus state.

---

## 2. Defense-in-Depth Safety Guardrails

### 2.1 Protected Application Catalog
Automated keyboard and destructive click injection is gated whenever focus enters high-risk surfaces:

- **Password Managers & Credential Prompts**:
  - macOS: `com.apple.keychainaccess`, `com.apple.Passwords`, `com.apple.SecurityAgent`, `com.apple.LocalAuthenticationRemoteService`, `com.1password.*`, `com.bitwarden.desktop`, `com.dashlane.*`, `com.lastpass.LastPass`, `com.nordsec.nordpass`, `me.proton.pass.*`.
  - Windows: `1Password.exe`, `Bitwarden.exe`, `KeePassXC.exe`, `Dashlane.exe`, `CredentialUIBroker.exe`.
- **Terminal Emulators**:
  - macOS: `com.apple.Terminal`, `com.googlecode.iterm2`, `dev.warp.Warp-Stable`, `net.kovidgoyal.kitty`, `com.github.wez.wezterm`, `com.mitchellh.ghostty`, `com.raphaelamorim.rio`, `dev.commandline.waveterm`.
  - Windows: `WindowsTerminal.exe`, `powershell.exe`, `pwsh.exe`, `cmd.exe`, `wezterm-gui.exe`, `alacritty.exe`.
- **Private / Incognito Browser Windows**:
  - Multi-locale window title detection (`Incognito`, `Private Browsing`, `InPrivate`, `Navigation privée`, ` Inkognito`, `无痕`, `隐私浏览`) prevents accidental capture or persistence of private browsing sessions into task history.

### 2.2 Dual Hardware Emergency Kill Switches
Users can halt HeyDive instantaneously from any application at any moment:
1. **`Cmd + Shift + .`** (macOS) / **`Ctrl + Shift + .`** (Windows)
2. **Double-press `Esc`** within `450 ms`

Both immediately release all held input states, clear the transparent canvas, stop screen/mic capture, and close the active realtime session.

---

## 3. Local SQLite WAL Persistence & Cross-Device RemoteScreen v2

### 3.1 Local SQLite WAL Task & Memory Schema
Per-account local state uses SQLite in `WAL` mode (`PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;`) with writer-epoch fencing (`writer_pid`, `writer_epoch`) to prevent multi-instance corruption:
- `tasks` & `task_meta`: Persistent task roster (`id`, `title`, `state`, `reason`, `hidden`, `origin_cursor`, `created`, `changed`, `activated`, `deactivated`, `generation`).
- `note_files`: Virtual filesystem backing `memory.md`, `preferences.md`, and per-task notes (`task_id`, `path`, `contents`, `touched`).
- `context_inputs`, `context_windows`, `context_items`: Windowed session replay and media decoder keyframe indexing.
- `history_sessions`, `history_entries`, `history_blobs`: Optional sealed history store with automatic retention cleanup (`taskRetentionDays`).
- `activity.sqlite3` (`LocalInputStatistics`): Privacy-preserving local-only hourly aggregate counters (`millimeters`, `clicks`, `drags`, `scrolls`, `keyPresses`) never uploaded without explicit user consent.

### 3.2 Cross-Device `RemoteScreen v2` Protocol (Controlling Secondary Devices & VMs)
HeyDive's architecture separates the **Controller UI** from the **Target Execution Surface**, enabling a single HeyDive instance on your primary laptop to view and control a secondary Windows PC, Mac mini, Linux workstation, or cloud VM over LAN/WAN:
- **Cryptographic Pairing**: Mutual TLS 1.3 handshake bound via RFC 8446 exporter label `EXPORTER-RemoteScreen-pair-v1` + 6-digit visual pairing confirmation on both screens.
- **Media Stream**: Low-latency fragmented MP4 (`fMP4` `moov`/`moof`/`mdat` boxes with single `H.264` or `H.265` video track + optional audio track, keyframe-aligned recovery).
- **Remote Input & Canvas**: Renders the remote display inside a dedicated `RemoteDesktopWindow` (`Keep Remote Window on Top`, `Mute/Unmute Remote Playback`) while projecting HeyDive's annotation canvas and input commands over the encrypted channel.
