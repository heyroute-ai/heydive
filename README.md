# HeyDive

[简体中文](./README.zh-CN.md) | **English**

**HeyDive** is an open-source, native, real-time desktop co-pilot for **macOS** and **Windows**.

Unlike traditional screenshot-loop desktop agents that wait several seconds between static captures, HeyDive streams live desktop video and bidirectional voice over low-latency real-time transports (WebRTC), draws live visual annotations directly on a **full-screen click-through transparent canvas**, and collaborates politely alongside your physical mouse and keyboard.

---

## Highlights

- **Full-Screen Click-Through Annotation Canvas (`HeyDiveOverlayKit`)** — Zero-obstruction transparent overlay on the primary display (`ignoresMouseEvents` on macOS, `WS_EX_TRANSPARENT | WS_EX_LAYERED` on Windows) supporting freehand pen strokes, translucent highlighters, geometric primitives (`box`, `fill`, `line`, `arc`, `polyline`), frosted callout cards, and click ripples—excluded from screen capture by default to prevent recursive visual feedback.
- **Frosted Glass Floating Capsule (`HeyDiveCapsuleUI`)** — Lightweight, non-intrusive floating HUD bar with live voice activity feedback, instant text prompt entry, one-click permission onboarding, and global emergency stop (`Cmd+Shift+.` / `Ctrl+Shift+.` or double-`Esc`).
- **Human-First Input Courtesy & Safety Guardrails (`HeyDiveInputEngine`)** — Monitors physical HID mouse and keyboard activity in real time; the moment you move your mouse or type, HeyDive yields control automatically (`Quiet Period`). Automated clicks and keystrokes aimed at high-risk targets (terminals, password managers, OS credential prompts) are blocked by default and flagged in the capsule.
- **Low-Latency Realtime Media Pipeline (`HeyDiveMediaTransport`)** — Hardware-accelerated screen capture (`ScreenCaptureKit` on macOS, `DXGI Desktop Duplication` on Windows) paired with full-duplex WebRTC (`H.264` + `48 kHz Opus` + ordered `SCTP DataChannel`).
- **Provider Architecture** — Ships with the **HeyRoute Realtime Gateway** (BYOK, zero-VPN direct connectivity). Adapters for Gemini Multimodal Live, OpenAI Realtime / Computer Use, Anthropic Computer Use, and local open-source VLMs (UI-TARS / Qwen-VL) are planned; see [`protocol/providers.md`](./protocol/providers.md).
- **Zero-Echo Credential Hygiene** — API keys live in `0600` user-only local storage (`~/.config/heydive/credential.key`) and are never printed to terminal stdout, process argv, or logs.

---

## Architecture Overview

```text
heydive/
├── apps/
│   ├── macos/                  # Native SwiftPM modular macOS client (macOS 14+)
│   │   ├── HeyDiveCore         # Zero-echo 0600 config store, protocol models, --doctor CLI
│   │   ├── HeyDiveOverlayKit   # Click-through transparent annotation canvas
│   │   ├── HeyDiveInputEngine  # CGEvent executor, HID quiet-period courtesy, safety shield
│   │   ├── HeyDiveMediaTransport # ScreenCaptureKit + WebRTC signaling & DataChannel bridge
│   │   ├── HeyDiveCapsuleUI    # Frosted glass floating HUD & permission onboarding
│   │   └── HeyDiveApp          # Application bundle coordinator
│   └── windows/                # Native Rust + Win32 Windows client workspace
├── protocol/
│   ├── realtime-v1.schema.json # Canonical wire protocol schema (actions, canvas, tasks)
│   └── providers.md            # Multi-model provider adapter specification
└── docs/
    └── north-star/             # Complete product, UI/UX, protocol, safety & cross-platform specs
```

---

## Quick Start (macOS)

Requirements: macOS 14.0+ (Apple Silicon or Intel) with Xcode Command Line Tools (`xcode-select --install`).

```bash
# 1. Build HeyDive.app natively
./apps/macos/scripts/build-app.sh --out /Applications/HeyDive.app

# 2. Verify environment & permission status (zero-cost JSON preflight)
/Applications/HeyDive.app/Contents/MacOS/HeyDive --doctor

# 3. Launch HeyDive
open /Applications/HeyDive.app
```

The first time you connect, HeyDive opens your browser to sign in. Approve once and it stores an API key that works only for HeyDive; delete that key on the site to sign this computer out.

To pre-configure your gateway endpoint and API key without echoing secrets in terminal logs, write your key directly to `~/.config/heydive/credential.key` with `chmod 600` and set `{"endpoint": "https://heyroute.ai"}` in `~/.config/heydive/config.json`.

## Quick Start (Windows)

Requirements: Windows 10 (1903+) or Windows 11 (`x86_64`).

- **Direct Download (Latest)**: [`HeyDive-windows-x86_64.zip`](https://github.com/heyroute-ai/heydive/releases/latest/download/HeyDive-windows-x86_64.zip) — unzip and double-click `HeyDive.exe` (single self-contained native binary, zero Electron / zero external DLLs).
- **Build from Source**:

```powershell
cargo test --manifest-path apps/windows/Cargo.toml
.\apps\windows\scripts\package-windows.ps1 -OutDir dist
.\dist\HeyDive.exe --doctor | Out-String
Start-Process .\dist\HeyDive.exe
```

---

## North Star Specifications

Detailed engineering blueprints for contributors and platform authors live in [`docs/north-star/`](./docs/north-star/README.md):

1. [Product Vision & Cross-Platform Architecture](./docs/north-star/01-product-vision-and-architecture.md)
2. [UI/UX & Frosted Glass Design System](./docs/north-star/02-ui-ux-and-glass-design-system.md)
3. [Realtime Protocol & Media Pipeline](./docs/north-star/03-realtime-protocol-and-media-pipeline.md)
4. [Input Courtesy, Safety Guardrails & Cross-Platform Parity](./docs/north-star/04-input-courtesy-safety-and-cross-platform.md)
5. [Roadmap & Engineering Milestones](./docs/north-star/05-roadmap-and-milestones.md)

---

## License & Trademarks

- **Dual-Licensed Open Source (`AGPL-3.0` + Commercial)**: Licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0)](./LICENSE). For closed-source embedding or commercial OEM white-labeling, see [`COMMERCIAL-LICENSE.md`](./COMMERCIAL-LICENSE.md).
- **Brand & Trademarks**: The **HeyDive** and **HeyRoute** names, logos, and bundle identifiers are governed by [`TRADEMARK.md`](./TRADEMARK.md).
