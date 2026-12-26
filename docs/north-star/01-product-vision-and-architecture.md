# 01 — Product Vision & Cross-Platform Architecture

## 1. Product Vision

**HeyDive** is a native, real-time, human-in-the-loop desktop co-pilot that sees your screen at interactive frame rates, converses with sub-200ms bidirectional voice, sketches live visual explanations on a **100% click-through transparent screen canvas**, and executes mouse and keyboard workflows politely alongside you.

### Why Native Realtime Co-Presence Beats Screenshot Loops

| Dimension | Legacy Screenshot-Loop Agents | HeyDive North Star |
|---|---|---|
| **Perception Latency** | Static PNG every 3–6 seconds over REST | Continuous `12–30 FPS` hardware-encoded video stream (`H.264` / adaptive frame stream) |
| **Voice & Interruption** | Text-only or half-duplex TTS | Full-duplex `48 kHz` stereo PCM / Opus voice with instant barge-in (`audio_clear`) |
| **Visual Co-Creation** | Blind pointer jumps without explanation | Full-screen click-through transparent canvas (`pen`, `highlighter`, `box`, `arrow`, `arc`, `callout`) |
| **Human-AI Coexistence** | Fights the user for mouse & focus | Physical HID quiet periods, non-activating glass HUD, virtual pointer option, `Cmd/Ctrl+Shift+.` instant stop |
| **Runtime Footprint** | 400–800 MB Electron Chromium shell | Pure native OS frameworks (`~40–90 MB` RSS on macOS Swift/Metal and Windows Rust/DirectComposition) |
| **Model Ecosystem** | Locked to a single vendor subscription | Pluggable `RealtimeDesktopProvider` (HeyRoute Realtime Gateway, Gemini Live, OpenAI CUA, Claude CU, Local VLMs) |

---

## 2. Five-Component Modular Architecture

Every platform implementation of HeyDive decomposes into the same five decoupled subsystems plus a local persistence engine:

```text
┌───────────────────────────────────────────────────────────────────────────┐
│                              HeyDive App Shell                            │
├───────────────────────┬───────────────────────────┬───────────────────────┤
│   HeyDiveCapsuleUI    │    HeyDiveOverlayKit      │   HeyDiveTaskMemory   │
│ • Frosted Glass HUD   │ • Click-Through Canvas    │ • SQLite WAL Tasks    │
│ • FFT Voice Waveform  │ • Pen/Marker/Shapes/Cards │ • VFS Markdown Notes  │
│ • Permission Wizard   │ • Capture-Excluded Layer  │ • Session MP4 Logger  │
│ • Safety Review Bar   │ • Virtual Cursor & Ripple │ • Encrypted History   │
├───────────────────────┴─────────────┬─────────────┴───────────────────────┤
│         HeyDiveInputEngine          │        HeyDiveMediaTransport        │
│ • Mouse/Drag/Scroll/Hotkey/Unicode  │ • Zero-Copy Display & Audio Capture │
│ • Physical HID Quiet-Period Yield   │ • Hardware H.264 + 48kHz Opus       │
│ • Terminal & Password App Shield    │ • WebRTC SCTP DataChannel & BWE     │
│ • Secure Input & Focus Borrowing    │ • Adaptive Frame-Stream Fallback    │
├─────────────────────────────────────┴─────────────────────────────────────┤
│                            HeyDiveProviderCore                            │
│  HeyRoute Realtime v1  │  Gemini Live  │  Anthropic / OpenAI  │ Local VLM │
└───────────────────────────────────────────────────────────────────────────┘
```

---

## 3. Cross-Platform Native Technology Matrix

HeyDive targets **macOS** and **Windows** in Phase 1–2, with clean architectural seams for **Linux** and **Cross-Device Remote / Mobile** surfaces in Phase 3–4:

| Subsystem | macOS (`14.0+`) | Windows (`10 1903+ / 11`) | Linux (`Wayland / X11`, Future) | Remote Device (`RemoteScreen v2`) |
|---|---|---|---|---|
| **Display Capture** | `ScreenCaptureKit` (`SCStream`, `IOSurface`) | `Windows.Graphics.Capture` (`Direct3D11CaptureFramePool`) | PipeWire `xdg-desktop-portal` | TLS-paired `fMP4` (`H.264`/`H.265`) |
| **Audio Capture** | `AVFoundation` / `SCStream` System Audio | `WASAPI` Loopback + Mic Capture | PipeWire Audio | Multiplexed `fMP4` / Opus track |
| **Hardware Video Encode** | `VideoToolbox` (`VTCompressionSession`) | Media Foundation (`IMFTransform` H.264) | VA-API / NVENC / OpenH264 | Hardware encoder on target host |
| **Click-Through Canvas** | Borderless `NSPanel` (`ignoresMouseEvents = true`, `sharingType = .none`) | Win32 `WS_EX_LAYERED \| WS_EX_TRANSPARENT \| WS_EX_NOACTIVATE` + `WDA_EXCLUDEFROMCAPTURE` | Layer-Shell / XFixes empty input region | Rendered locally in Remote Player window |
| **Canvas GPU Renderer** | Metal / CoreAnimation (`CAShapeLayer`) | Direct2D / DirectComposition | WGPU / Skia / Vulkan | Metal / Direct2D on controller |
| **Floating Glass Capsule** | `NSVisualEffectView` / Liquid Glass | Win32 DWM Acrylic / Mica (`DWMWA_SYSTEMBACKDROP_TYPE`) | GTK4 / Layer-Shell blur | Controller host HUD |
| **Input Injection** | `CGEvent` (`0x48444956` userData tag) | `SendInput` (`KEYEVENTF_UNICODE`, `dwExtraInfo = 0x48444956`) | `libei` / `uinput` | Encrypted remote input channel |
| **Physical Courtesy Monitor** | `NSEvent` Global Monitor / `IOHIDManager` | Win32 Raw Input (`WM_INPUT`) | `libinput` / Portal | Local controller event filter |
| **Credential Storage** | `~/.config/heydive/credential.key` (`0600`) / Keychain | `%APPDATA%\HeyDive\credential.key` (User-only DACL) / DPAPI | `~/.config/heydive/` (`0600`) / Secret Service | Ephemeral TLS exporter pairing token |
