# 02 — UI/UX & Frosted Glass Design System

This specification defines every visual surface, optical parameter, animation curve, and interaction state of HeyDive across macOS and Windows.

---

## 1. Floating Glass Capsule (`HeyDiveCapsuleUI`)

### 1.1 Placement, Safe Area & Window Physics
- **Default Anchor**: Top-center of the active primary display, offset **`12 pt` (configurable `Composer Top Offset`)** below the macOS menu bar / camera notch safe area (`NSScreen.visibleFrame.maxY`) or top desktop work area on Windows (`SPI_GETWORKAREA`).
- **Repositioning**: Freely draggable by background (`isMovableByWindowBackground`); remembers display-relative anchor across launches and adapts automatically on `NSApplicationDidChangeSafeVisibleFrameNotification` / `WM_DISPLAYCHANGE`.
- **Non-Activating Coexistence**:
  - In passive/voice mode, the capsule floats above standard app windows without stealing keyboard focus from the user's active editor or browser.
  - Supports two configurable focus policies:
    1. **Typing stays in HeyDive until you click elsewhere** (`Keep focus in HeyDive`)
    2. **Typing follows the active field** (yields keyboard focus back immediately after prompt submission).
- **Optical Material Parameters**:
  - Continuous rounded pill geometry (`cornerRadius: 18–22 pt`), hairline specular border (`1 px` white at `18–22%` alpha), soft ambient + key shadow layers.
  - Optical refraction & frosted blur stack (Metal / Liquid Glass on macOS 26+, `NSVisualEffectView(.hudWindow)` on macOS 14–15, DWM Acrylic on Windows 11): parameterized by `faceOpacity`, `innerRefractionAmount`, `innerRefractionHeight`, `outerRefractionAmount`, `outerRefractionHeight`, `bleedAmount`, `bleedHeight`, and `blurFillRadius`.
  - Spring-driven state transitions (`pillMaterialization` / `composerCompression`) when expanding from compact listening pill to full prompt + task platter.

### 1.2 Acoustic Aura Ring & Voice Waveform
- Real-time `48 kHz` audio stream analyzed via `vDSP` (macOS) / SIMD FFT (Windows) drives a responsive glowing waveform ring inside the capsule:
  - **DSP Parameters**: `fftWindow`, `fftHop`, `speechFrames`, `speakingThreshold`, `idleThreshold`, `meterAttack`, `meterRelease`, `noiseRise`, `noiseFall`, `noiseRiseDuringSpeech`, `fadeIn`, `fadeOut`, `automaticGain`.
  - **Response Presets**:
    - `Standard` — balanced attack and smooth decay between words.
    - `Faster Release` — dims sooner during brief speech pauses.
    - `Faster Release & Fade` — crispest visual boundary for rapid turn-taking.
    - `Custom` — developer-tunable envelope curves.

### 1.3 Reasoning & Effort Gauge
- Displays subtle visual tier indicators in the capsule (`instant`, `low`, `medium`, `high`, `extra-high`, `max`) reflecting active provider reasoning effort and session responsiveness.

---

## 2. Full-Screen Click-Through Annotation Canvas (`HeyDiveOverlayKit`)

### 2.1 Zero-Obstruction Window Semantics
- **100% Mouse Passthrough**: Every pixel of the full-screen overlay passes physical clicks, hovers, scrolls, and drags straight to underlying OS windows (`ignoresMouseEvents = true` on macOS; `WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_NOACTIVATE` on Windows).
- **Capture-Exclusion Anti-Recursion**:
  - Defaults to excluded from screen capture (`sharingType = .none` on macOS, `WDA_EXCLUDEFROMCAPTURE` on Windows) so model drawings andHeyDive's own HUD do not recursively feed back into captured frames.
  - Exposes an explicit developer toggle (**"Let the model see HeyDive's UI"**) when closed-loop visual self-inspection of drawings is desired.
- **Multi-Display Awareness**:
  - Spawns one synchronized canvas per connected display (`displayUUID` tracking).
  - Outbound multi-display composite mode supports a top-left active view plus display thumbnails (with a subtle indicator outlining the display currently holding the mouse pointer, allowing the model to "peek" at secondary displays without moving the user's physical cursor).

### 2.2 Drawing Primitives & GPU Raster Smoothing
All coordinates map deterministically from captured video frame dimensions (`vw × vh`) to desktop logical points (`left, top, right, bottom`):

1. **Freehand Architect Pen (`pen`, `pen3`, `pen5`, `pen7`)**:
   - Quadratic Bezier / Catmull-Rom path smoothing (`rasterSmoothingAmount` configurable) with a dark contrast halo (`+2.8 pt`, `38%` black alpha) so strokes remain legible over both pure white documents and dark IDEs.
   - Animated stroke travel speed (`rasterSpeedMultiplier`, default `4x`) for natural live sketching feel.
2. **Background Highlighter Marker (`bg`)**:
   - Explicit stateful (`bg on [COLOR]`, `move`, `down`, `lift`, `bg off`) or batch stroke paths rendered below pen strokes at `<= 38%` alpha blend.
3. **Proximity Eraser & Selection Clipboard**:
   - Spatial radius hit-testing (`erase` near points) removing intersecting pen strokes, highlighters, and callout cards; selection region `copy` / `cut` / `paste` support.
4. **Geometric Shapes (`box`, `fill`, `line`, `arc`, `polyline`, `angle`)**:
   - Crisp rounded highlight rectangles (`box` / translucent `fill`), directional arrows (`line`), partial/full circular callouts (`arc` with `start_degrees`..`end_degrees`), multi-segment paths (`polyline`), and angle indicators.
5. **Frosted Floating Callout Cards (`text1` / `label`)**:
   - Streaming-capable (`append: true`) dark-glass rounded cards (`cornerRadius: 14 pt`, colored accent border, word-wrapped semibold typography) clamped automatically within screen safe margins.
6. **Cursor Visual Modes & Click Ripples**:
   - **Click Effects**: Expanding translucent ring ripple at every automated click target.
   - **Cursor Presentation Styles**:
     - *System Cursor Takeover*: Moves the native OS cursor directly.
     - *Shared-Control Angled Virtual Cursor*: Renders a distinct angled AI cursor on the overlay canvas while keeping the user's physical pointer parked.

---

## 3. Guided Onboarding & Permission Choreography

First-launch onboarding follows a friction-free, observable state machine:

1. **Welcome**: Concise disclosure explaining live screen viewing, cross-app input control, and microphone privacy (including multi-person room courtesy notice).
2. **Permissions Guide (Live Window Tracking)**:
   - Guides the user through **Screen & System Audio Recording** and **Accessibility / Input Control**.
   - Observes the OS System Settings window position in real time and renders a gentle floating guide card / hint arrow pointing toward the toggle row, advancing automatically the moment OS authorization flips to `authorized`.
3. **Global Shortcut Setup**:
   - Lets the user bind a global summon shortcut and emergency stop shortcut (`Cmd/Ctrl+Shift+.` + double-`Esc`).
   - Detects shortcut conflicts (e.g., Spotlight, Raycast, Input Source switcher) and cleanly restores any borrowed shortcut when HeyDive quits or clears the binding.
4. **Provider & Zero-Echo Credential Check**:
   - Verifies gateway reachability and `0600` API key readiness without initiating a billed media session.
5. **Interactive Sandbox Exercises (Optional Practice)**:
   - Built-in safe practice cards so first-time users can watch HeyDive collaborate live without touching real personal files:
     - *Expense Form Fill* (structured table & currency entry)
     - *Duplicate Charge Triage* (scanning and unchecking duplicates)
     - *Podcast Rough-Cut Trim* (waveform silent-edge trimming)
     - *Team Calendar Slot Finder* (scrolling across days to pick a shared 30-minute window)

---

## 4. Concurrent Task Platter, VFS Notes & Session Recorder

- **Multi-Task Platter**: Supports concurrent named tasks (`active`, `paused`, `inactive`, `done`). Users can speak or type new requests while an existing task runs, pause a task without losing context, or archive it for later resumption.
- **Persistent Notes Inspector**: Optional floating Markdown viewer (`Keep Notes Window on Top`) inspecting the active task's scratchpad (`taskN/notes.md`) and long-term preferences (`memory.md`, `preferences.md`).
- **Session Movie & Action Log Recorder**: Opt-in local diagnostics recorder (`Save task recordings`, optional microphone track, keyframe-aligned file splitting every `N` minutes, configurable trailing seconds after task completion).
