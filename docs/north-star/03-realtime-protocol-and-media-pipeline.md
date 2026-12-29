# 03 — Realtime Protocol & Media Pipeline

This document specifies HeyDive's real-time media pipeline, WebRTC transport parameters, latency telemetry clocks, and complete DataChannel event/command grammar.

---

## 1. WebRTC Full-Duplex Media & Signaling

### 1.1 Signaling Handshake
Exact endpoint paths and failover order live in the client transports: `apps/macos/Sources/HeyDiveMediaTransport/RealtimeSessionTransport.swift` and `apps/windows/src/transport.rs`.

1. **ICE Server Discovery**: an authenticated `GET` (`Authorization: Bearer <API_KEY>`) returns STUN/TURN server descriptors for optimal NAT traversal and direct relay routing.
2. **Offer Generation**:
   - Video transceiver: `H.264` (`packetization-mode=1`, `level-asymmetry-allowed=1`, hardware `profile-level-id`), adaptive resolution up to display native or `1440p` cap, default `30 FPS` (configurable fixed or dynamic frame rate, quality multiplier `1.00` default).
   - Audio transceiver: `48 kHz` stereo PCM encoded to Opus (`opusPacketMilliseconds` configurable; supports `sendrecv` when mic is active or `recvonly` when muted).
   - DataChannel: Negotiated ordered SCTP channel (`dcid: 0`, label `"oai-events"` / `"heydive-events"`).
3. **Transport Tuning Flags**:
   - Enforces DTLS 1.3 (`WebRTC-ForceDtls13/Enabled`), SCTP Snap (`WebRTC-Sctp-Snap/Enabled`), ICE handshake DTLS (`WebRTC-IceHandshakeDtls/Enabled`), screenshare bandwidth probing (`WebRTC-ProbingScreenshareBwe`), and silence packet pacing (`WebRTC-Pacer-PadInSilence/Enabled`).
4. **Session Creation & Heartbeat**:
   - A `POST` exchanges the SDP Offer (`<= 10 MiB`) for the SDP Answer and `session_id`.
   - Client sends heartbeats at the server-specified interval (default `10s`) and a clean hangup on disconnect; a heartbeat answered with `HTTP 401/402/403/404` triggers graceful local media teardown and user notification.

### 1.2 Seamless Display Switch & Stream Recovery
- Switching target monitors updates the capture filter on the existing video track (or requests an immediate encoder keyframe) **without** tearing down the WebRTC signaling session.
- Outbound frames optionally composite a high-contrast cursor indicator (`Composite Cursor`) plus monotonic frame metadata (`frame_time`, `rtt_s`, `held_modifiers`).

### 1.3 Keeping Picture, Speech, Captions and Actions Together
Rules both clients follow; the tests named below guard them.

- **Screen**: only the newest frame is ever kept, and the last change before the screen goes still is always sent. macOS pushes raw NV12 frames into the media engine (`FrameChannel`), with no image codec, polling or fixed capture tick in between. Windows keeps a skipped change pending until the next frame slot (`FrameGate`), and paces packets faster only while the receiver reports a loss-free path.
- **Speech**: never dropped. After a network stall the playout buffer catches up by skipping silence and splicing out single pitch periods (`VoiceTimelineCore.swift`, `playout.rs`: same rules, keep them in step).
- **Captions**: an assistant caption belongs to the audio position reached when its text arrived, and is shown when playback gets there. The provider sends no finer timing. When speech arrives over WebRTC the jitter buffer delay is used instead.
- **Interruption**: speech stops, captions are cleared, late frames and texts of the interrupted reply are ignored, and annotations that have not started are dropped. Mouse and keyboard steps go on unless the provider cancels them.
- **Commands**: batches run strictly in arrival order (`CommandSequencer`). An emergency stop or `computer.stop` interrupts even a running wait, drag or typing, and held keys are released last.
- **Annotations are not delayed to match speech**: commands carry no timestamp that ties them to a word, so any added delay would be a guess.

Local logs carry `session.latency` / `video.stats` (numbers only) every 10 seconds and `queued_ms` / `done_ms` per command batch. Benches: see `AGENTS.md`.

### 1.4 End-to-End Latency Telemetry
Every session tracks monotonic and NTP-aligned milestones:
- `observed_at_ntp_ms` & `input_video_capture_ntp_ms`
- `offer_to_data_channel_open_ms`
- `data_channel_open_to_session_created_ms`
- `capture_to_ready_ms` & `ready_to_start_ms`
- `capture_to_first_accepted_token_ms` & `prompt_send_to_first_accepted_token_ms`

---

## 2. Protocol Limits & Wire Framing

| Parameter | Limit | Notes |
|---|---|---|
| Max DataChannel JSON Event | `65,536 bytes` (`64 KiB`) | Larger history/attachments use chunked transfer events |
| Max User Text Submission | `8,192 bytes` | `input.text.append` UTF-8 payload |
| Max Application Context | `32,768 bytes` | Custom instructions + display geometry metadata |
| Max Task Bootstrap Snapshot | `7 MiB` | Initial `state_snapshot` |
| Max Session Bootstrap Offer | `10 MiB` | SDP + initial bootstrap envelope |
| Max Attachment Update Batch | `32 MiB` | Chunked sealed history attachments |

---

## 3. DataChannel Event & Command Grammar

### 3.1 Session & User Input Events
- **Server → Client**:
  - `session.created`: Confirms negotiated capabilities, task state revision, and protocol mode.
  - `audio_clear`: Immediately flushes queued outbound TTS audio buffer on user voice barge-in.
  - `computer.commands`: Ordered batch of command updates (`op: "begin" | "delta" | "ready" | "cancelled"`, `command_id`, `batch_seq`, `command`).
  - `computer.input.nack`: Rejects stale or out-of-scope user input with `reason`.
  - `computer.safety.started` / `computer.safety.finished`: Triggers or clears the interactive safety approval banner in `HeyDiveCapsuleUI`.
- **Client → Server**:
  - `input.text.append`: `{ event_id, type, text, source: "typed" | "spoken_summary", submission_id }`.
  - `computer.command.results`: `{ event_id, type, results: [{ command_id, status: "succeeded" | "failed", code?, timestamp }], held_modifiers }`. `code` is `execution_failed` or `cancelled`.
  - `telemetry.report`: Periodic RTT, available TX bitrate, frame drop, and latency breakdown.

### 3.2 Desktop Execution Commands
- **Pointer**:
  - `computer.move`: `{ x, y }` supporting absolute video coordinates, relative deltas (`"+24"`, `"-10"`, `{ relative: dx }`), or normalized coordinates.
  - `computer.click`: `{ x?, y?, button: "left"|"right"|"middle", clicks: 1..3, modifiers?: [...] }`.
  - `computer.drag`: Supports **Stateful Drag** (`drag BUTTON` holds button while subsequent `computer.move` events glide the cursor until `release`) and **Path Drag** (`points: [[x0,y0], ...]`).
  - `computer.mouse_button_hold` / `computer.mouse_button_release`.
  - `computer.scroll`: `{ x?, y?, delta_x, delta_y }` pixel-accurate 2D wheel scroll.
- **Keyboard**:
  - `computer.text`: UTF-8/UTF-16 full Unicode text injection (including CJK, emoji, code symbols, `\n`, `\t`).
  - `computer.press` / `computer.hotkey`: Named virtual keys, modifier chords (`cmd`, `shift`, `alt`/`option`, `ctrl`, `fn`), and semantic desktop actions (`spotlight`, `mission_control`, `show_desktop`, `space_left`, `space_right`).
  - `computer.hold` / `computer.key_hold` / `computer.key_release` / `computer.release`: Stateful key & modifier holds with guaranteed cleanup on session stop.
- **Flow & Lifecycle**:
  - `computer.sleep` / `computer.wait` / `computer.inspect` / `computer.stop` / `computer.hangup`.

### 3.3 Canvas Annotation Commands
- `computer.ink`: `{ tool: "pen"|"pen3"|"pen5"|"pen7"|"bg"|"eraser"|"text1"|"label", color, width, points, text?, append? }`
- `computer.box` / `computer.fill`: `{ points: [[x1,y1],[x2,y2]] | origin+w+h, color, width }`
- `computer.line`: `{ from, to, arrow?: true, color, width }`
- `computer.arc`: `{ center, radius, start_degrees, end_degrees, color, width }`
- `computer.polyline`: `{ points, closed?, color, width }`
- `computer.annotations.clear`: Clears active canvas overlays.

### 3.4 Task System v2 & Virtual Filesystem (VFS) Notes
- **Task Commands**:
  - `request vN <SUMMARY>` — assigns a short alias to a newly heard spoken request (<= 512 UTF-8 bytes) before numeric task ID assignment.
  - `title <TASK> <TITLE>` — assigns or updates concise task title.
  - `activate <TASK>` / `pause <TASK>` / `deactivate <TASK>` / `dismiss <TASK>` / `task.finish`.
- **VFS Patch Grammar**:
  - Structured patches enclosed in `*** Begin Patch` ... `*** End Patch` (`*** Add File:`, `*** Update File:`, `*** Delete File:`) targeting virtual paths (`memory.md`, `preferences.md`, `task1/notes.md`), bounded by configurable `notes_per_task`, `words_per_note`, and `permanent_memory_words`.
