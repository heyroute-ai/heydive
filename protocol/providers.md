# Multi-Model Provider Adapter Specification (`HeyDiveProviderCore`)

HeyDive decouples **desktop capture, transparent canvas rendering, and human-courtesy input execution** from the upstream AI model transport. Any multimodal model can drive HeyDive by implementing the `RealtimeDesktopProvider` contract.

## Canonical Runtime Contract

```text
Desktop Capture (Video Frames + 48kHz PCM Audio + User Text + Command Receipts)
                                      │
                                      ▼
                     ┌─────────────────────────────────┐
                     │     RealtimeDesktopProvider     │
                     └─────────────────────────────────┘
                                      │
       ┌──────────────────────┬───────┴───────────────┬──────────────────────┐
       ▼                      ▼                       ▼                      ▼
HeyRoute Realtime v1    Gemini Live WS         Anthropic / OpenAI      Local Open VLM
 (WebRTC Full-Duplex)  (1-5 FPS JPEG + PCM)     (Turn/Stream CUA)     (UI-TARS / Qwen-VL)
```

## Supported & Planned Provider Adapters

### 1. `HeyRouteRealtimeV1Provider` (Primary Default — Shipping in `v0.1`)
- **Transport**: Full-duplex WebRTC (`H.264` screen track + `48 kHz Opus` audio track + negotiated SCTP `DataChannel` id `0`).
- **Signaling**: `POST /v1/realtime/sessions` (with gateway fallback to `POST /v1/realtime/sd`), `GET /v1/realtime/ice-servers`, `POST /v1/realtime/sessions/:id/heartbeat`, and `POST /v1/realtime/sessions/:id/hangup`.
- **Capabilities**: Sub-200ms end-to-end voice + screen latency, live streaming ink/geometry annotations, stateful drag/modifier holds, and server-coordinated session heartbeats.

### 2. `GeminiLiveProvider` (Planned `v0.2`)
- **Transport**: Bidirectional WebSocket (`BidiGenerateContent`, compatible with HeyRoute's Gemini Live proxy endpoint).
- **Media Mapping**: Streams adaptive `1–3 FPS` JPEG frames from `HeyDiveMediaTransport` (`realtimeInput.mediaChunks` `image/jpeg`) alongside `16 kHz / 24 kHz` PCM voice audio.
- **Action & Canvas Mapping**: Exposes HeyDive's desktop actions (`click`, `move`, `drag`, `scroll`, `type`, `hotkey`) and `HeyDiveOverlayKit` canvas primitives (`draw_ink`, `draw_box`, `draw_arrow`, `show_callout`, `clear_canvas`) as structured Live Function Declarations, translating tool calls directly into `HeyDiveCore` command batches.

### 3. `OpenAIRealtimeCUAProvider` & `AnthropicComputerUseProvider` (Planned `v0.2–v0.3`)
- **Transport**: OpenAI Responses / Realtime WebSocket (`computer_use_preview`) and Anthropic Messages Streaming (`computer_20250124`).
- **Media Mapping**: On-demand high-DPI keyframe snapshots triggered automatically after each settled command batch or physical quiet-period completion, plus optional voice synthesis/transcription overlay.

### 4. `LocalVLMProvider` (`UI-TARS` / `Qwen2.5-VL` — Planned `v0.3`)
- **Transport**: OpenAI-compatible `/v1/chat/completions` streaming endpoint (works with local vLLM / Ollama / LM Studio or HeyRoute cloud endpoints).
- **Action Mapping**: Parses normalized `[0, 1000]` or pixel bounding-box action grammars into native `HeyDiveInputEngine` actions and `HeyDiveOverlayKit` visual pre-click indicators so users always see where a local model intends to click before execution.
