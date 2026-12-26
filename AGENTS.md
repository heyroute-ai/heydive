# AGENTS.md — HeyDive Contributor & Agent Guide

HeyDive is an open-source, cross-platform native desktop co-pilot featuring a full-screen click-through annotation canvas, frosted glass floating capsule, human-courtesy input engine, low-latency WebRTC media pipeline, and multi-model provider architecture.

## Repository Layout

- `apps/macos/` — Native macOS application & modular Swift Package (`HeyDiveCore`, `HeyDiveOverlayKit`, `HeyDiveInputEngine`, `HeyDiveMediaTransport`, `HeyDiveCapsuleUI`, `HeyDiveApp`).
- `apps/windows/` — Native Windows workspace (Rust + Win32 / WinRT `Windows.Graphics.Capture`, `DirectComposition` click-through canvas, `SendInput` + Raw Input courtesy engine).
- `protocol/` — Canonical `HeyDive Realtime Protocol v1` JSON Schema and multi-model Provider adapter contracts.
- `docs/north-star/` — Product vision, UI/UX glass design system, wire protocol, input safety/courtesy specifications, and milestone roadmap.

## Engineering Guardrails

1. **Clean-Room Native Implementation**: Use only documented OS frameworks (Apple `ScreenCaptureKit`, `CoreGraphics`, `Metal`, `AppKit`, `AVFoundation`; Microsoft `Windows.Graphics.Capture`, `DirectComposition`, `SendInput`, `WASAPI`) and open-source libraries. Never commit proprietary binaries, scraped third-party assets, or private keys.
2. **Zero-Echo Credential Hygiene**: Credentials must be stored with `0600` POSIX permissions (or current-user-only Windows ACLs) and never echoed to stdout, logs, telemetry, or CLI arguments.
3. **Human-First Input Safety**: All input executors must honor physical human input quiet periods, emergency kill switches (`Cmd+Shift+.` / `Ctrl+Shift+.` and double-`Esc`), and high-risk target guardrails (terminals, password managers, OS security prompts).
4. **Verification Before Commit**:
   - macOS: run `./apps/macos/scripts/build-app.sh --verify-only` to ensure all Swift modules compile cleanly and `--doctor` outputs valid JSON.
   - Windows / Rust: run `cargo check --manifest-path apps/windows/Cargo.toml` when modifying Windows modules.
