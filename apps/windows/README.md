# HeyDive for Windows (`apps/windows`)

Native Windows client implementation for **HeyDive**, architected for **Windows 11 / Windows 10 (1903+)** with zero Electron bloat.

## Core Native Subsystems

1. **Click-Through Transparent Annotation Canvas (`src/overlay.rs`)**
   - Uses a top-most borderless Win32 layered window (`WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`) paired with Direct2D per-pixel alpha rendering (`UpdateLayeredWindow`) on the primary display.
   - Calls `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (`0x00000011`) so HeyDive's own canvas annotations and floating capsule do not recursively appear inside captured desktop video frames.
2. **Screen & Audio Pipeline (`src/capture.rs`, `src/audio.rs`, `src/transport.rs`)**
   - Captures the primary display via DXGI Desktop Duplication (GDI `BitBlt` fallback), encodes H.264 with OpenH264, and streams it over `webrtc-rs`. Microphone capture and speaker playback run through `WASAPI` (`cpal`) with Opus.
3. **Human-Courtesy Input & Safety Engine (`src/input.rs`)**
   - Injects pointer, scroll, hotkey, and Unicode (`KEYEVENTF_UNICODE`) events via `SendInput` tagged with `dwExtraInfo = 0x48444956` (`"HDIV"`).
   - Monitors physical human HID movement via Raw Input (`WM_INPUT`) to enforce pointer / keyboard quiet periods without self-blocking on HeyDive's own tagged `SendInput` events.
   - Blocks automated clicks and keystrokes into high-risk windows by default (terminals, password managers, credential UI, UAC secure desktop); the process list is `PROTECTED_WINDOWS_PROCESSES` in `src/input.rs`.
4. **Floating Capsule (`src/capsule.rs`)**
   - Non-activating top-center HUD bar drawn with Direct2D on a layered window, with global emergency stop (`Ctrl+Shift+.` and double-`Esc`).

## Build, Test & Package

```powershell
cargo test --manifest-path apps/windows/Cargo.toml
.\apps\windows\scripts\package-windows.ps1 -OutDir dist
.\dist\HeyDive.exe --doctor | Out-String
.\dist\HeyDive.exe --logs | Out-String
```
