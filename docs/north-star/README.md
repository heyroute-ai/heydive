# HeyDive North Star Engineering Specifications

This directory defines the **North Star product, UI/UX, protocol, safety, and cross-platform architecture blueprints** for **HeyDive**—our long-term engineering reference for building a flagship, native, real-time desktop co-pilot across **macOS**, **Windows**, and future device form factors.

Specs 01–04 describe the target design, not the current build. What is actually shipped is tracked in the [roadmap](./05-roadmap-and-milestones.md) and in the code.

## Document Index

| Spec | Title | Scope |
|---|---|---|
| [01](./01-product-vision-and-architecture.md) | **Product Vision & Cross-Platform Architecture** | Core paradigm, 5-module native decomposition, macOS / Windows / Linux / Remote capability matrix, and multi-model provider architecture |
| [02](./02-ui-ux-and-glass-design-system.md) | **UI/UX & Frosted Glass Design System** | Floating glass capsule optics & spring physics, FFT voice aura waveform, multi-display click-through annotation canvas, onboarding choreography, task platter, notes inspector & session recorder |
| [03](./03-realtime-protocol-and-media-pipeline.md) | **Realtime Protocol & Media Pipeline** | Full-duplex WebRTC (`H.264` + `48 kHz Opus` + `SCTP DataChannel`), BWE tuning, NTP latency telemetry, and complete command/canvas/task/VFS patch grammar |
| [04](./04-input-courtesy-safety-and-cross-platform.md) | **Input Courtesy, Safety Guardrails & Cross-Platform Parity** | Physical HID quiet periods, virtual vs takeover cursor modes, Secure Input handling, protected app blocklists, SQLite WAL task/history schema, and RemoteScreen v2 pairing |
| [05](./05-roadmap-and-milestones.md) | **Roadmap & Engineering Milestones** | Phased execution plan from the foundation through Windows parity, multi-model providers, and cross-device remote control, with shipped status |
