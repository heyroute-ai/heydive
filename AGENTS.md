# AGENTS.md — HeyDive Contributor & Agent Guide

HeyDive is an open-source, cross-platform native desktop co-pilot featuring a full-screen click-through annotation canvas, frosted glass floating capsule, human-courtesy input engine, low-latency WebRTC media pipeline, and multi-model provider architecture.

## Repository Layout

- `apps/macos/` — Native macOS application & modular Swift Package (`HeyDiveCore`, `HeyDiveOverlayKit`, `HeyDiveInputEngine`, `HeyDiveMediaTransport`, `HeyDiveCapsuleUI`, `HeyDiveApp`).
- `apps/windows/` — Native Windows workspace (Rust + Win32: `DXGI Desktop Duplication` capture, `Direct2D` click-through canvas, `SendInput` + Raw Input courtesy engine).
- `protocol/` — Canonical `HeyDive Realtime Protocol v1` JSON Schema and multi-model Provider adapter contracts.
- `docs/north-star/` — Product vision, UI/UX glass design system, wire protocol, input safety/courtesy specifications, and milestone roadmap.

## Engineering Guardrails

1. **Clean-Room Native Implementation**: Use only documented OS frameworks (Apple `ScreenCaptureKit`, `CoreGraphics`, `Metal`, `AppKit`, `AVFoundation`; Microsoft `DXGI`, `Direct2D`, `SendInput`, `WASAPI`) and open-source libraries. Never commit proprietary binaries, scraped third-party assets, or private keys.
2. **Zero-Echo Credential Hygiene**: Credentials must be stored with `0600` POSIX permissions (or current-user-only Windows ACLs) and never echoed to stdout, logs, telemetry, or CLI arguments.
3. **Human-First Input Safety**: All input executors must honor physical human input quiet periods, emergency kill switches (`Cmd+Shift+.` / `Ctrl+Shift+.` and double-`Esc`), and high-risk target guardrails (terminals, password managers, OS security prompts).
4. **Verification Before Commit**:
   - macOS: run `./apps/macos/scripts/build-app.sh --verify-only` to ensure all Swift modules compile cleanly and `--doctor` outputs valid JSON.
   - macOS behavior: `swift run --package-path apps/macos HeyDiveSelfTest` (command order, emergency stop, speech and caption timing on simulated networks).
   - macOS media path: `swift run -c release --package-path apps/macos HeyDiveLatencyBench` and the same with `voice`. With `paths` it cuts the network paths of a running session one by one. With `multipath` it repeats the default run through the path layer; compare the two back to back, because results on one machine vary by about 20 ms between runs. They run the real engine page against a local fake upstream; compare with a build of `main` on the same machine, since absolute numbers vary with load.
   - With Command Line Tools only (no Xcode), SDK 27 lacks the SwiftUI macro plugin; build with `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`.
   - Windows / Rust: run `cargo check --manifest-path apps/windows/Cargo.toml` when modifying Windows modules.
   - Running `cargo test --manifest-path apps/windows/Cargo.toml` on macOS without autotools/pkg-config requires pointing `OPUS_LIB_DIR` and `LIBOPUS_LIB_DIR` (with `OPUS_NO_PKG_CONFIG=1`) to a local stub `libopus.a` for the host architecture so `audiopus_sys` skips building Opus from source.
   - Windows UI code (`capsule.rs`) only compiles on Windows. A local check on another OS does not cover it; wait for CI.
   - One-click update: `./apps/macos/scripts/test-update.sh` and, on Windows, `./apps/windows/scripts/test-update.ps1`. They update a throwaway copy of the real app from a local server, including a new version that cannot start.
5. **Cross-Platform Parity & Testable Core**: Keep platform-agnostic state machines, config sanitization (strip BOM, quotes, and whitespace), and copy formatting in pure Rust/Swift testable modules rather than growing `apps/windows/src/capsule.rs`; verify feature parity across macOS and Windows and pass Windows CI (`cargo check`) before tagging a `v*` release.
6. **Embedded JS & User-Facing Copy Hygiene**: Validate embedded `WKWebView` JavaScript for undefined symbols before shipping, classify upstream non-fatal warnings so they do not tear down active sessions, and never surface raw engineering jargon (`STT`, `builder error`, `SQLSTATE`) in user-facing UI prompts.
7. **Bare-Network Connectivity Verification**: Validate direct/relay connectivity claims on a bare network with system proxies and virtual TUN interfaces disabled, and probe UDP paths with `>= 1300B` payloads rather than 64-byte STUN packets alone to catch tunnel MTU blackholes.

## Releases

Push a tag `vX.Y.Z` that matches both version numbers. `ci.yml` builds and tests both apps, then one job publishes the packages, `SHA256SUMS.txt` and the signed `latest.json` together.

- The apps install only what `latest.json` names, and only if it is signed with the key whose public half is built into them (`updatePublicKey` in `ConfigStore.swift`, `PUBLIC_KEY` in `update.rs`). The private half is the `UPDATE_SIGNING_KEY` secret. Losing it means installed apps can never update themselves again, so keep an offline backup.
- Every macOS release must be signed with the same certificate (`MACOS_CODESIGN_P12`, `MACOS_CODESIGN_PASSWORD`). macOS ties the Accessibility, Screen Recording and Microphone permissions to it; with another certificate every user has to grant them again.
- Updates only go up. To withdraw a bad release, publish a higher version.
