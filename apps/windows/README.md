# HeyDive for Windows (`apps/windows`)

Native Windows client implementation for **HeyDive**, architected for **Windows 11 / Windows 10 (1903+)** with zero Electron bloat.

## Core Native Subsystems

1. **Click-Through Transparent Annotation Canvas (`src/overlay.rs`)**
   - Uses a top-most borderless Win32 layered window (`WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`) paired with Direct2D / DirectComposition per-pixel alpha rendering.
   - Calls `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (`0x00000011`) so HeyDive's own canvas annotations and floating capsule do not recursively appear inside captured desktop video frames.
2. **Zero-Copy Screen & Audio Capture (`src/capture.rs`)**
   - Captures per-monitor D3D11 textures via `Windows.Graphics.Capture` (`GraphicsCaptureSession`) and system/microphone audio via `WASAPI`, feeding Media Foundation hardware H.264 (`IMFTransform`) into the WebRTC media track.
3. **Human-Courtesy Input & Safety Engine (`src/input.rs`)**
   - Injects pointer, scroll, hotkey, and Unicode (`KEYEVENTF_UNICODE`) events via `SendInput` tagged with `dwExtraInfo = 0x48444956` (`"HDIV"`).
   - Monitors physical human HID movement via Raw Input (`WM_INPUT`) to enforce `pointerQuietPeriodMs` / `keyboardQuietPeriodMs` without self-blocking on HeyDive's own tagged `SendInput` events.
   - Enforces high-risk window guardrails (`WindowsTerminal.exe`, `powershell.exe`, `cmd.exe`, `1Password.exe`, `Bitwarden.exe`, `KeePassXC.exe`, and UAC / Credential UI secure desktop detection).
4. **Frosted Acrylic / Mica Floating Capsule**
   - Non-activating top-center HUD bar (`DwmSetWindowAttribute` `DWMWA_SYSTEMBACKDROP_TYPE`) with global emergency stop (`Ctrl+Shift+.` and double-`Esc`).

## Build, Test & Package

```powershell
cargo test --manifest-path apps/windows/Cargo.toml
.\apps\windows\scripts\package-windows.ps1 -OutDir dist
.\dist\HeyDive.exe --doctor | Out-String
.\dist\HeyDive.exe --logs | Out-String
```
