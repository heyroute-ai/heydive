# 05 — Roadmap & Engineering Milestones

Milestones are scopes, not release numbers. The current version is in `apps/macos/Sources/HeyDiveCore/ConfigStore.swift` and `apps/windows/Cargo.toml`.

## Milestone 1 (Foundation & macOS Native Client)
- [x] Establish clean-room cross-platform repository layout (`apps/macos`, `apps/windows`, `protocol/`, `docs/north-star/`).
- [x] Modularize macOS native client into 6 SwiftPM targets (`HeyDiveCore`, `HeyDiveOverlayKit`, `HeyDiveInputEngine`, `HeyDiveMediaTransport`, `HeyDiveCapsuleUI`, `HeyDiveApp`).
- [x] Ship full-screen click-through transparent annotation canvas (`pen`, `highlighter`, `eraser`, `box`, `fill`, `line`, `arc`, `polyline`, frosted `text1` callout cards, click ripples, capture-exclusion `sharingType = .none`).
- [x] Ship physical HID human-courtesy quiet periods (`0x48444956` synthetic event tagging), high-risk terminal/password-manager safety guardrails, and `Cmd+Shift+.` / double-`Esc` emergency kill switches.
- [x] Ship zero-echo `0600` credential store (`~/.config/heydive/credential.key` + HeyRoute CLI config compatibility) and `--doctor` JSON preflight CLI.
- [x] Establish Windows native Rust + Win32/WinRT workspace (`apps/windows`) and GitHub Actions CI for both macOS and Windows.

## Milestone 2 (Pure Native WebRTC Engine & Acoustic Glass Polish)
- [ ] Replace hidden `WKWebView` WebRTC bridge on macOS with direct native `LiveKit/webrtc-xcframework` (`VideoToolbox` zero-copy `CVPixelBuffer` → `H.264` RTP track + `AVAudioEngine` `48 kHz` Opus + native SCTP DataChannel).
- [ ] Add `vDSP` FFT live voice aura ring animation and collapsible mini-capsule mode (`Option+Space` summon, non-activating focus borrow).
- [ ] Add multi-display selector + automatic canvas tracking across external monitors.
- [ ] Add Apple Developer ID code signing, notarization, `.dmg` installer, and Homebrew Cask (`brew install --cask heyroute-ai/tap/heydive`).

## Milestone 3 (Windows Native Client Full Parity)
- [x] Media transport in `apps/windows`: DXGI Desktop Duplication (primary display) → OpenH264 `H.264` → `webrtc-rs`, with `WASAPI` mic and speaker audio.
- [x] Direct2D per-pixel alpha click-through annotation overlay with `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)`.
- [x] Win32 `SendInput` Unicode/pointer executor + `WM_INPUT` Raw Input human-courtesy monitor + floating capsule HUD.
- [ ] Hardware `H.264` encoding and DWM Acrylic capsule material.
- [ ] Publish signed Windows `.msi` / `.exe` installer and `winget` manifest.

## Milestone 4 (Multi-Model Provider Ecosystem)
- [ ] Implement `GeminiLiveProvider` (WebSocket `BidiGenerateContent` real-time screen + voice + tool-driven canvas annotations, compatible with HeyRoute Gemini Live endpoints).
- [ ] Implement `AnthropicComputerUseProvider` & `OpenAICUAProvider` (high-DPI settled-frame snapshots + voice synthesis overlay).
- [ ] Implement `LocalVLMProvider` (`UI-TARS` / `Qwen2.5-VL` OpenAI-compatible local & cloud endpoints with pre-click canvas preview).
- [ ] Add in-capsule model switcher powered by a single unified HeyRoute API Key.

## Milestone 5 (SQLite Task/Notes VFS, Recorder & Cross-Device RemoteScreen)
- [ ] Implement SQLite WAL multi-task persistence, VFS Markdown notes (`memory.md`, `preferences.md`, `taskN/notes.md`), and floating Notes Inspector window.
- [ ] Implement opt-in local MP4 session + prompt/action log recorder with keyframe-aligned file rotation.
- [ ] Implement `RemoteScreen v2` TLS 1.3 paired `fMP4` remote desktop controller across macOS, Windows, Linux, and cloud VMs.
