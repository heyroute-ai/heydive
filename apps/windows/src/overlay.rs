use serde::{Deserialize, Serialize};

/// Win32 extended styles required for a 100% click-through, non-activating, capture-excluded overlay:
/// `WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`
/// paired with `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (`0x11`).
pub const WDA_EXCLUDE_FROM_CAPTURE: u32 = 0x0000_0011;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CanvasPrimitive {
    Ink {
        tool: String,
        color: String,
        width: f32,
        points: Vec<(f32, f32)>,
    },
    Box {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        filled: bool,
        color: String,
        width: f32,
    },
    Line {
        from: (f32, f32),
        to: (f32, f32),
        arrow: bool,
        color: String,
        width: f32,
    },
    CalloutCard {
        origin: (f32, f32),
        text: String,
        color: String,
    },
}

#[derive(Default)]
pub struct OverlayScene {
    pub primitives: Vec<CanvasPrimitive>,
    pub exclude_from_capture: bool,
}

impl OverlayScene {
    pub fn new(exclude_from_capture: bool) -> Self {
        Self {
            primitives: Vec::new(),
            exclude_from_capture,
        }
    }

    pub fn clear(&mut self) {
        self.primitives.clear();
    }

    pub fn push(&mut self, item: CanvasPrimitive) {
        if self.primitives.len() >= 128 {
            self.primitives.remove(0);
        }
        self.primitives.push(item);
    }
}
