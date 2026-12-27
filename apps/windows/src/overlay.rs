use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Win32 `WDA_EXCLUDEFROMCAPTURE` flag (`0x11`) so the overlay never recursively feeds back into capture.
pub const WDA_EXCLUDE_FROM_CAPTURE: u32 = 0x0000_0011;

pub const NEW_TURN_GAP_SECS: f64 = 2.4;
pub const NEW_TURN_RETIRE_SECS: f64 = 0.35;
pub const ACTION_FADE_SECS: f64 = 0.50;
pub const CARD_PROXIMITY_DIP: f32 = 165.0;
pub const MAX_ACTIVE_CARDS: usize = 2;
pub const CARD_MAX_LIFETIME_SECS: f64 = 4.8;
pub const STROKE_MAX_LIFETIME_SECS: f64 = 5.5;
pub const RIPPLE_DURATION_SECS: f64 = 0.46;

#[derive(Debug, Clone, Copy)]
pub struct OverlayColor {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

impl OverlayColor {
    pub const fn rgba(r: f32, g: f32, b: f32, a: f32) -> Self {
        Self { r, g, b, a }
    }

    pub fn with_alpha(self, alpha: f32) -> Self {
        Self {
            a: (self.a * alpha).clamp(0.0, 1.0),
            ..self
        }
    }

    pub fn parse(raw: Option<&str>) -> Self {
        let s = raw.unwrap_or("").trim().to_ascii_lowercase();
        if let Some(hex) = s.strip_prefix('#') {
            if hex.len() == 6 || hex.len() == 8 {
                if let Ok(val) = u64::from_str_radix(hex, 16) {
                    if hex.len() == 6 {
                        return Self::rgba(
                            ((val >> 16) & 0xFF) as f32 / 255.0,
                            ((val >> 8) & 0xFF) as f32 / 255.0,
                            (val & 0xFF) as f32 / 255.0,
                            1.0,
                        );
                    }
                    return Self::rgba(
                        ((val >> 24) & 0xFF) as f32 / 255.0,
                        ((val >> 16) & 0xFF) as f32 / 255.0,
                        ((val >> 8) & 0xFF) as f32 / 255.0,
                        (val & 0xFF) as f32 / 255.0,
                    );
                }
            }
        }
        match s.as_str() {
            "red" => Self::rgba(0.98, 0.34, 0.32, 1.0),
            "orange" => Self::rgba(1.0, 0.60, 0.18, 1.0),
            "yellow" => Self::rgba(1.0, 0.84, 0.22, 1.0),
            "green" => Self::rgba(0.22, 0.86, 0.48, 1.0),
            "cyan" => Self::rgba(0.22, 0.84, 0.98, 1.0),
            "blue" => Self::rgba(0.30, 0.62, 1.0, 1.0),
            "purple" | "magenta" => Self::rgba(0.76, 0.46, 1.0, 1.0),
            "pink" => Self::rgba(1.0, 0.46, 0.70, 1.0),
            "white" | "primary" => Self::rgba(1.0, 1.0, 1.0, 1.0),
            "gray" | "grey" | "secondary" => Self::rgba(0.74, 0.74, 0.74, 1.0),
            "black" => Self::rgba(0.16, 0.16, 0.16, 1.0),
            _ => Self::rgba(0.22, 0.82, 0.98, 1.0),
        }
    }
}

#[derive(Debug, Clone)]
pub struct OverlayStroke {
    pub points: Vec<(f32, f32)>,
    pub color: OverlayColor,
    pub line_width: f32,
    pub is_highlighter: bool,
    pub created_at: Instant,
    pub draw_duration: f64,
    pub expires_at: Instant,
}

impl OverlayStroke {
    pub fn new(points: Vec<(f32, f32)>, color: OverlayColor, line_width: f32, is_highlighter: bool) -> Self {
        let now = Instant::now();
        let draw_duration = (points.len() as f64 * 0.011).clamp(0.14, 0.22);
        Self {
            points,
            color,
            line_width,
            is_highlighter,
            created_at: now,
            draw_duration,
            expires_at: now + Duration::from_secs_f64(STROKE_MAX_LIFETIME_SECS),
        }
    }
}

#[derive(Debug, Clone)]
pub enum OverlayShapeKind {
    Box {
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        filled: bool,
    },
    Line {
        from: (f32, f32),
        to: (f32, f32),
        arrow_head: bool,
    },
    Arc {
        center: (f32, f32),
        radius: f32,
        start_deg: f32,
        end_deg: f32,
    },
    Polyline {
        points: Vec<(f32, f32)>,
        closed: bool,
    },
    Ripple {
        center: (f32, f32),
        max_radius: f32,
    },
}

#[derive(Debug, Clone)]
pub struct OverlayShape {
    pub kind: OverlayShapeKind,
    pub color: OverlayColor,
    pub line_width: f32,
    pub created_at: Instant,
    pub draw_duration: f64,
    pub expires_at: Instant,
}

impl OverlayShape {
    pub fn new(kind: OverlayShapeKind, color: OverlayColor, line_width: f32, now: Instant) -> Self {
        let (draw_duration, ttl) = match kind {
            OverlayShapeKind::Ripple { .. } => (RIPPLE_DURATION_SECS, RIPPLE_DURATION_SECS),
            OverlayShapeKind::Box { .. } => (0.18, STROKE_MAX_LIFETIME_SECS),
            _ => (0.20, STROKE_MAX_LIFETIME_SECS),
        };
        Self {
            kind,
            color,
            line_width,
            created_at: now,
            draw_duration,
            expires_at: now + Duration::from_secs_f64(ttl),
        }
    }

    pub fn is_ripple(&self) -> bool {
        matches!(self.kind, OverlayShapeKind::Ripple { .. })
    }
}

#[derive(Debug, Clone)]
pub struct OverlayTextCard {
    pub point: (f32, f32),
    pub text: String,
    pub color: OverlayColor,
    pub font_size: f32,
    pub created_at: Instant,
    pub updated_at: Instant,
    pub expires_at: Instant,
    pub is_accelerating_out: bool,
}

impl OverlayTextCard {
    pub fn reading_ttl(text: &str) -> Duration {
        let chars = text.chars().count() as f64;
        let secs = (3.2 + chars * 0.09).clamp(3.6, CARD_MAX_LIFETIME_SECS);
        Duration::from_secs_f64(secs)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CardRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl CardRect {
    pub fn intersects_padded(&self, other: &CardRect, pad: f32) -> bool {
        let ax0 = self.x - pad;
        let ay0 = self.y - pad;
        let ax1 = self.x + self.w + pad;
        let ay1 = self.y + self.h + pad;
        let bx0 = other.x;
        let by0 = other.y;
        let bx1 = other.x + other.w;
        let by1 = other.y + other.h;
        ax0 < bx1 && ax1 > bx0 && ay0 < by1 && ay1 > by0
    }
}

/// Resolve vertical collision against already-placed cards, keeping cards within `[top_safe, bounds_h - 20]`.
pub fn resolve_card_placement(
    desired_x: f32,
    desired_y: f32,
    w: f32,
    h: f32,
    bounds_w: f32,
    bounds_h: f32,
    placed: &[CardRect],
) -> CardRect {
    let top_safe = 68.0f32;
    let x = desired_x.clamp(16.0, (bounds_w - w - 16.0).max(16.0));
    let mut y = desired_y.clamp(top_safe, (bounds_h - h - 20.0).max(top_safe));
    let mut cand = CardRect { x, y, w, h };

    for existing in placed {
        if existing.intersects_padded(&cand, 8.0) {
            let down_y = existing.y + existing.h + 10.0;
            let up_y = existing.y - h - 10.0;
            if down_y + h <= bounds_h - 20.0 {
                y = down_y;
            } else if up_y >= top_safe {
                y = up_y;
            }
            cand.y = y;
        }
    }
    cand
}

#[derive(Default)]
pub struct OverlaySceneState {
    pub bg_strokes: Vec<OverlayStroke>,
    pub pen_strokes: Vec<OverlayStroke>,
    pub shapes: Vec<OverlayShape>,
    pub cards: Vec<OverlayTextCard>,
    pub last_mutation_at: Option<Instant>,
}

impl OverlaySceneState {
    pub fn is_empty(&self) -> bool {
        self.bg_strokes.is_empty()
            && self.pen_strokes.is_empty()
            && self.shapes.is_empty()
            && self.cards.is_empty()
    }

    pub fn prune_expired(&mut self, now: Instant) {
        self.bg_strokes.retain(|s| now < s.expires_at);
        self.pen_strokes.retain(|s| now < s.expires_at);
        self.shapes.retain(|s| now < s.expires_at);
        self.cards.retain(|c| now < c.expires_at);
    }

    /// Layer 1: When a new annotation turn arrives after `> 2.4s`, retire previous turn in `0.35s`.
    pub fn begin_drawing_turn(&mut self, now: Instant) {
        if let Some(last) = self.last_mutation_at {
            if now.saturating_duration_since(last).as_secs_f64() > NEW_TURN_GAP_SECS {
                let retire = now + Duration::from_secs_f64(NEW_TURN_RETIRE_SECS);
                for s in &mut self.bg_strokes {
                    s.expires_at = s.expires_at.min(retire);
                }
                for s in &mut self.pen_strokes {
                    s.expires_at = s.expires_at.min(retire);
                }
                for sh in &mut self.shapes {
                    if !sh.is_ripple() {
                        sh.expires_at = sh.expires_at.min(retire);
                    }
                }
                for c in &mut self.cards {
                    c.expires_at = c.expires_at.min(retire);
                    c.is_accelerating_out = true;
                }
            }
        }
        self.last_mutation_at = Some(now);
    }

    /// Layer 2: Before AI executes click/scroll/type, fade out stale callouts & strokes in `0.50s`.
    pub fn fade_out_for_desktop_action(&mut self, now: Instant) {
        let cutoff = Duration::from_secs_f64(0.35);
        let fade_target = now + Duration::from_secs_f64(ACTION_FADE_SECS);
        for s in &mut self.bg_strokes {
            if now.saturating_duration_since(s.created_at) > cutoff && s.expires_at > fade_target {
                s.expires_at = fade_target;
            }
        }
        for s in &mut self.pen_strokes {
            if now.saturating_duration_since(s.created_at) > cutoff && s.expires_at > fade_target {
                s.expires_at = fade_target;
            }
        }
        for sh in &mut self.shapes {
            if !sh.is_ripple()
                && now.saturating_duration_since(sh.created_at) > cutoff
                && sh.expires_at > fade_target
            {
                sh.expires_at = fade_target;
            }
        }
        for c in &mut self.cards {
            if now.saturating_duration_since(c.updated_at) > cutoff && c.expires_at > fade_target {
                c.expires_at = fade_target;
                c.is_accelerating_out = true;
            }
        }
    }

    pub fn clear_all(&mut self, now: Instant) {
        let rapid = now + Duration::from_millis(220);
        for s in &mut self.bg_strokes {
            s.expires_at = s.expires_at.min(rapid);
        }
        for s in &mut self.pen_strokes {
            s.expires_at = s.expires_at.min(rapid);
        }
        for sh in &mut self.shapes {
            if !sh.is_ripple() {
                sh.expires_at = sh.expires_at.min(rapid);
            }
        }
        for c in &mut self.cards {
            c.expires_at = c.expires_at.min(rapid);
            c.is_accelerating_out = true;
        }
    }

    pub fn clear_immediately(&mut self) {
        self.bg_strokes.clear();
        self.pen_strokes.clear();
        self.shapes.clear();
        self.cards.clear();
    }

    pub fn add_stroke(&mut self, stroke: OverlayStroke) {
        self.begin_drawing_turn(stroke.created_at);
        if stroke.is_highlighter {
            if self.bg_strokes.len() >= 32 {
                self.bg_strokes.remove(0);
            }
            self.bg_strokes.push(stroke);
        } else {
            if self.pen_strokes.len() >= 48 {
                self.pen_strokes.remove(0);
            }
            self.pen_strokes.push(stroke);
        }
    }

    pub fn add_shape(&mut self, kind: OverlayShapeKind, color: OverlayColor, width: f32, now: Instant) {
        let shape = OverlayShape::new(kind, color, width, now);
        if !shape.is_ripple() {
            self.begin_drawing_turn(now);
        }
        if self.shapes.len() >= 48 {
            self.shapes.remove(0);
        }
        self.shapes.push(shape);
    }

    /// Layers 3 & 4: Proximity morph (`<= 165 DIP`), plus strict max-2 simultaneous active cards cap.
    pub fn upsert_card(
        &mut self,
        point: (f32, f32),
        text: &str,
        color: OverlayColor,
        font_size: f32,
        append: bool,
        now: Instant,
    ) {
        self.begin_drawing_turn(now);

        if append {
            if let Some(card) = self
                .cards
                .iter_mut()
                .rev()
                .find(|c| !c.is_accelerating_out && c.expires_at > now)
            {
                card.text.push_str(text);
                card.updated_at = now;
                card.expires_at = now + OverlayTextCard::reading_ttl(&card.text);
                return;
            }
        }

        let clean = text.trim();
        if clean.is_empty() {
            return;
        }

        // Layer 3: Morph nearby active card (<= 165 DIP) or identical text in place
        let prox_sq = CARD_PROXIMITY_DIP * CARD_PROXIMITY_DIP;
        if let Some(card) = self.cards.iter_mut().rev().find(|c| {
            if c.is_accelerating_out || c.expires_at <= now + Duration::from_millis(300) {
                return false;
            }
            if c.text == clean {
                return true;
            }
            let dx = c.point.0 - point.0;
            let dy = c.point.1 - point.1;
            dx * dx + dy * dy <= prox_sq
        }) {
            card.point = point;
            card.text = clean.to_string();
            card.color = color;
            card.font_size = font_size;
            card.updated_at = now;
            card.expires_at = now + OverlayTextCard::reading_ttl(clean);
            return;
        }

        // Layer 4: Strict max 2 live cards cap — retire oldest smoothly
        let active_indices: Vec<usize> = self
            .cards
            .iter()
            .enumerate()
            .filter(|(_, c)| !c.is_accelerating_out && c.expires_at > now + Duration::from_millis(400))
            .map(|(i, _)| i)
            .collect();
        if active_indices.len() >= MAX_ACTIVE_CARDS {
            let overflow = active_indices.len() - MAX_ACTIVE_CARDS + 1;
            let retire = now + Duration::from_millis(350);
            for &idx in active_indices.iter().take(overflow) {
                self.cards[idx].expires_at = self.cards[idx].expires_at.min(retire);
                self.cards[idx].is_accelerating_out = true;
            }
        }

        self.cards.push(OverlayTextCard {
            point,
            text: clean.to_string(),
            color,
            font_size,
            created_at: now,
            updated_at: now,
            expires_at: now + OverlayTextCard::reading_ttl(clean),
            is_accelerating_out: false,
        });
    }

    pub fn erase_near(&mut self, pts: &[(f32, f32)], radius: f32, now: Instant) {
        let r = radius.max(28.0);
        let r2 = r * r;
        let fade = now + Duration::from_millis(200);
        let hits = |stroke_pts: &[(f32, f32)]| {
            stroke_pts.iter().any(|&(sx, sy)| {
                pts.iter().any(|&(ex, ey)| {
                    let dx = sx - ex;
                    let dy = sy - ey;
                    dx * dx + dy * dy <= r2
                })
            })
        };
        for s in &mut self.bg_strokes {
            if hits(&s.points) {
                s.expires_at = s.expires_at.min(fade);
            }
        }
        for s in &mut self.pen_strokes {
            if hits(&s.points) {
                s.expires_at = s.expires_at.min(fade);
            }
        }
        let card_r2 = r2.max(110.0 * 110.0);
        for c in &mut self.cards {
            let hit = pts.iter().any(|&(ex, ey)| {
                let dx = c.point.0 - ex;
                let dy = c.point.1 - ey;
                dx * dx + dy * dy <= card_r2
            });
            if hit {
                c.expires_at = c.expires_at.min(fade);
                c.is_accelerating_out = true;
            }
        }
    }
}

/// Thread-safe handle to the full-screen Win32 click-through overlay window.
#[derive(Clone)]
pub struct OverlayController {
    scene: Arc<Mutex<OverlaySceneState>>,
    #[cfg(windows)]
    hwnd_raw: Arc<Mutex<isize>>,
}

impl Default for OverlayController {
    fn default() -> Self {
        Self::new()
    }
}

impl OverlayController {
    pub fn new() -> Self {
        Self {
            scene: Arc::new(Mutex::new(OverlaySceneState::default())),
            #[cfg(windows)]
            hwnd_raw: Arc::new(Mutex::new(0)),
        }
    }

    pub fn wake_render(&self) {
        #[cfg(windows)]
        {
            use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
            use windows::Win32::UI::WindowsAndMessaging::PostMessageW;
            if let Ok(raw) = self.hwnd_raw.lock() {
                if *raw != 0 {
                    unsafe {
                        let _ = PostMessageW(
                            HWND(*raw as *mut _),
                            WM_OVERLAY_WAKE,
                            WPARAM(0),
                            LPARAM(0),
                        );
                    }
                }
            }
        }
    }

    pub fn clear_all(&self) {
        if let Ok(mut s) = self.scene.lock() {
            s.clear_all(Instant::now());
        }
        self.wake_render();
    }

    pub fn clear_immediately(&self) {
        if let Ok(mut s) = self.scene.lock() {
            s.clear_immediately();
        }
        self.wake_render();
    }

    pub fn fade_out_for_desktop_action(&self) {
        if let Ok(mut s) = self.scene.lock() {
            s.fade_out_for_desktop_action(Instant::now());
        }
        self.wake_render();
    }

    pub fn add_stroke(&self, stroke: OverlayStroke) {
        if let Ok(mut s) = self.scene.lock() {
            s.add_stroke(stroke);
        }
        self.wake_render();
    }

    pub fn add_shape(&self, kind: OverlayShapeKind, color: OverlayColor, width: f32) {
        if let Ok(mut s) = self.scene.lock() {
            s.add_shape(kind, color, width, Instant::now());
        }
        self.wake_render();
    }

    pub fn show_click_ripple(&self, center: (f32, f32)) {
        self.add_shape(
            OverlayShapeKind::Ripple {
                center,
                max_radius: 30.0,
            },
            OverlayColor::rgba(0.22, 0.82, 0.98, 0.95),
            2.4,
        );
    }

    pub fn upsert_card(
        &self,
        point: (f32, f32),
        text: &str,
        color: OverlayColor,
        font_size: f32,
        append: bool,
    ) {
        if let Ok(mut s) = self.scene.lock() {
            s.upsert_card(point, text, color, font_size, append, Instant::now());
        }
        self.wake_render();
    }

    pub fn erase_near(&self, pts: &[(f32, f32)], radius: f32) {
        if let Ok(mut s) = self.scene.lock() {
            s.erase_near(pts, radius, Instant::now());
        }
        self.wake_render();
    }

    /// Create the full-screen Win32 click-through layered overlay window on the UI thread.
    #[cfg(windows)]
    pub fn create_window(&self) -> Result<(), String> {
        win32_overlay::create_overlay_window(Arc::clone(&self.scene), Arc::clone(&self.hwnd_raw))
    }
}

#[cfg(windows)]
const WM_OVERLAY_WAKE: u32 = 0x8000 + 21;

fn ease_out_cubic(t: f32) -> f32 {
    let c = t.clamp(0.0, 1.0);
    let inv = 1.0 - c;
    1.0 - inv * inv * inv
}

fn ease_out_back(t: f32) -> f32 {
    let c = t.clamp(0.0, 1.0);
    let c1 = 1.45f32;
    let c3 = c1 + 1.0;
    1.0 + c3 * (c - 1.0).powi(3) + c1 * (c - 1.0).powi(2)
}

fn fade_alpha(now: Instant, created_at: Instant, fade_in: f64, expires_at: Instant, fade_out: f64) -> f32 {
    if now >= expires_at {
        return 0.0;
    }
    let in_f = if fade_in > 0.0 {
        (now.saturating_duration_since(created_at).as_secs_f64() / fade_in).clamp(0.0, 1.0)
    } else {
        1.0
    };
    let rem = expires_at.saturating_duration_since(now).as_secs_f64();
    let out_f = if rem < fade_out && fade_out > 0.0 {
        let x = (rem / fade_out).clamp(0.0, 1.0);
        x * x * (3.0 - 2.0 * x)
    } else {
        1.0
    };
    (in_f * out_f) as f32
}

fn progressive_points(pts: &[(f32, f32)], progress: f32) -> Vec<(f32, f32)> {
    if pts.len() < 2 || progress >= 0.999 {
        return pts.to_vec();
    }
    let mut seg_lens = Vec::with_capacity(pts.len() - 1);
    let mut total = 0.0f32;
    for i in 0..(pts.len() - 1) {
        let len = (pts[i + 1].0 - pts[i].0).hypot(pts[i + 1].1 - pts[i].1);
        seg_lens.push(len);
        total += len;
    }
    if total < 0.5 {
        return pts.to_vec();
    }
    let target = total * progress.max(0.02);
    let mut out = vec![pts[0]];
    let mut acc = 0.0f32;
    for (i, &seg) in seg_lens.iter().enumerate() {
        if acc + seg <= target {
            out.push(pts[i + 1]);
            acc += seg;
        } else {
            let frac = if seg > 0.001 { (target - acc) / seg } else { 0.0 };
            out.push((
                pts[i].0 + (pts[i + 1].0 - pts[i].0) * frac,
                pts[i].1 + (pts[i + 1].1 - pts[i].1) * frac,
            ));
            break;
        }
    }
    out
}

#[cfg(windows)]
mod win32_overlay {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use windows::core::{PCWSTR, w};
    use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
    use windows::Win32::Graphics::Direct2D::Common::{
        D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_POINT_2F, D2D_RECT_F,
    };
    use windows::Win32::Graphics::Direct2D::{
        D2D1CreateFactory, ID2D1DCRenderTarget, ID2D1Factory, ID2D1StrokeStyle,
        D2D1_CAP_STYLE_ROUND, D2D1_ELLIPSE, D2D1_FACTORY_TYPE_SINGLE_THREADED,
        D2D1_LINE_JOIN_ROUND, D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_TYPE_DEFAULT,
        D2D1_ROUNDED_RECT, D2D1_STROKE_STYLE_PROPERTIES,
    };
    use windows::Win32::Graphics::DirectWrite::{
        DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat, DWRITE_FACTORY_TYPE_SHARED,
        DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT_MEDIUM,
        DWRITE_TEXT_METRICS, DWRITE_WORD_WRAPPING_WRAP,
    };
    use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
    use windows::Win32::Graphics::Gdi::{
        CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, SelectObject, AC_SRC_ALPHA,
        AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP,
        HDC, HGDIOBJ,
    };
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DefWindowProcW, GetSystemMetrics, GetWindowLongPtrW, KillTimer,
        RegisterClassW, SetTimer, SetWindowDisplayAffinity, SetWindowLongPtrW, ShowWindow,
        UpdateLayeredWindow, GWLP_USERDATA, SM_CXSCREEN, SM_CYSCREEN, SW_SHOWNOACTIVATE, ULW_ALPHA,
        WINDOW_DISPLAY_AFFINITY, WM_DESTROY, WM_TIMER, WNDCLASSW, WS_EX_LAYERED, WS_EX_NOACTIVATE,
        WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
    };

    const TIMER_ID: usize = 1;

    struct OverlayWindowState {
        scene: Arc<Mutex<OverlaySceneState>>,
        width: i32,
        height: i32,
        mem_dc: HDC,
        dib: HBITMAP,
        old_obj: HGDIOBJ,
        dib_bits: *mut u8,
        _d2d_factory: ID2D1Factory,
        d2d_rt: ID2D1DCRenderTarget,
        round_stroke: ID2D1StrokeStyle,
        dwrite: IDWriteFactory,
        font_family: String,
        timer_running: bool,
    }

    impl OverlayWindowState {
        fn new(scene: Arc<Mutex<OverlaySceneState>>, width: i32, height: i32) -> Result<Self, String> {
            unsafe {
                let d2d_factory: ID2D1Factory =
                    D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None)
                        .map_err(|e| format!("D2D1CreateFactory: {}", e))?;

                let rt_props = D2D1_RENDER_TARGET_PROPERTIES {
                    r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
                    pixelFormat: D2D1_PIXEL_FORMAT {
                        format: DXGI_FORMAT_B8G8R8A8_UNORM,
                        alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
                    },
                    dpiX: 96.0,
                    dpiY: 96.0,
                    ..Default::default()
                };
                let d2d_rt = d2d_factory
                    .CreateDCRenderTarget(&rt_props)
                    .map_err(|e| format!("CreateDCRenderTarget: {}", e))?;

                let stroke_props = D2D1_STROKE_STYLE_PROPERTIES {
                    startCap: D2D1_CAP_STYLE_ROUND,
                    endCap: D2D1_CAP_STYLE_ROUND,
                    lineJoin: D2D1_LINE_JOIN_ROUND,
                    ..Default::default()
                };
                let round_stroke = d2d_factory
                    .CreateStrokeStyle(&stroke_props, None)
                    .map_err(|e| format!("CreateStrokeStyle: {}", e))?;

                let dwrite: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)
                    .map_err(|e| format!("DWriteCreateFactory: {}", e))?;

                let font_family = pick_callout_font(&dwrite);

                let mem_dc = CreateCompatibleDC(HDC::default());
                let bmi = BITMAPINFO {
                    bmiHeader: BITMAPINFOHEADER {
                        biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                        biWidth: width,
                        biHeight: -height,
                        biPlanes: 1,
                        biBitCount: 32,
                        biCompression: BI_RGB.0,
                        ..Default::default()
                    },
                    ..Default::default()
                };
                let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
                let dib = CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)
                    .map_err(|e| format!("CreateDIBSection: {}", e))?;
                let old_obj = SelectObject(mem_dc, dib);

                Ok(Self {
                    scene,
                    width,
                    height,
                    mem_dc,
                    dib,
                    old_obj,
                    dib_bits: bits as *mut u8,
                    _d2d_factory: d2d_factory,
                    d2d_rt,
                    round_stroke,
                    dwrite,
                    font_family,
                    timer_running: false,
                })
            }
        }

        fn make_text_format(&self, font_size: f32) -> Option<IDWriteTextFormat> {
            let fam_w = to_wide(&self.font_family);
            unsafe {
                let fmt = self
                    .dwrite
                    .CreateTextFormat(
                        PCWSTR(fam_w.as_ptr()),
                        None,
                        DWRITE_FONT_WEIGHT_MEDIUM,
                        DWRITE_FONT_STYLE_NORMAL,
                        DWRITE_FONT_STRETCH_NORMAL,
                        font_size,
                        w!("zh-CN"),
                    )
                    .ok()?;
                let _ = fmt.SetWordWrapping(DWRITE_WORD_WRAPPING_WRAP);
                Some(fmt)
            }
        }

        fn render_frame(&mut self, hwnd: HWND) {
            let now = Instant::now();
            let (bg, pen, shapes, cards, is_empty) = {
                let Ok(mut s) = self.scene.lock() else { return };
                s.prune_expired(now);
                let empty = s.is_empty();
                (
                    s.bg_strokes.clone(),
                    s.pen_strokes.clone(),
                    s.shapes.clone(),
                    s.cards.clone(),
                    empty,
                )
            };

            unsafe {
                // Zero premultiplied DIB buffer
                let byte_len = (self.width * self.height * 4) as usize;
                std::ptr::write_bytes(self.dib_bits, 0, byte_len);

                let rc = RECT {
                    left: 0,
                    top: 0,
                    right: self.width,
                    bottom: self.height,
                };
                if self.d2d_rt.BindDC(self.mem_dc, &rc).is_ok() {
                    self.d2d_rt.BeginDraw();
                    self.d2d_rt.Clear(Some(&D2D1_COLOR_F {
                        r: 0.0,
                        g: 0.0,
                        b: 0.0,
                        a: 0.0,
                    }));

                    // 1. Highlighter strokes
                    for s in &bg {
                        let a = fade_alpha(now, s.created_at, 0.08, s.expires_at, 0.65);
                        if a <= 0.005 {
                            continue;
                        }
                        let raw_p = (now.saturating_duration_since(s.created_at).as_secs_f64()
                            / s.draw_duration.max(0.01)) as f32;
                        let pts = progressive_points(&s.points, ease_out_cubic(raw_p));
                        self.draw_polyline(&pts, s.color.with_alpha(0.32 * a), s.line_width, false);
                    }

                    // 2. Shapes (box, line/arrow, arc, polyline, dual-ring ripple)
                    for sh in &shapes {
                        match &sh.kind {
                            OverlayShapeKind::Ripple { center, max_radius } => {
                                let p = (now
                                    .saturating_duration_since(sh.created_at)
                                    .as_secs_f64()
                                    / sh.draw_duration.max(0.01))
                                .clamp(0.0, 1.0) as f32;
                                let eased = ease_out_cubic(p);
                                let fade = 1.0 - p;
                                let r1 = 6.0 + (max_radius - 6.0) * eased;
                                self.draw_circle_stroke(
                                    *center,
                                    r1,
                                    sh.color.with_alpha(0.88 * fade),
                                    (sh.line_width * (1.0 - p * 0.55)).max(1.0),
                                );
                                if p > 0.12 {
                                    let p2 = ease_out_cubic((p - 0.12) / 0.88);
                                    let r2 = 4.0 + (max_radius * 0.65) * p2;
                                    self.draw_circle_stroke(
                                        *center,
                                        r2,
                                        sh.color.with_alpha(0.50 * fade),
                                        1.4,
                                    );
                                }
                                if p < 0.45 {
                                    let dot_a = (1.0 - p / 0.45) * 0.85;
                                    self.draw_circle_fill(
                                        *center,
                                        3.5,
                                        OverlayColor::rgba(1.0, 1.0, 1.0, dot_a),
                                    );
                                }
                            }
                            OverlayShapeKind::Box { x, y, w, h, filled } => {
                                let a = fade_alpha(now, sh.created_at, 0.10, sh.expires_at, 0.65);
                                if a <= 0.005 {
                                    continue;
                                }
                                let raw_p = (now
                                    .saturating_duration_since(sh.created_at)
                                    .as_secs_f64()
                                    / sh.draw_duration.max(0.01))
                                    as f32;
                                let scale = 0.94 + 0.06 * ease_out_back(raw_p);
                                let cx = x + w * 0.5;
                                let cy = y + h * 0.5;
                                let sw = w * scale;
                                let sh_h = h * scale;
                                let rad = (sw.min(sh_h) * 0.18).clamp(4.0, 10.0);
                                let rr = D2D1_ROUNDED_RECT {
                                    rect: D2D_RECT_F {
                                        left: cx - sw * 0.5,
                                        top: cy - sh_h * 0.5,
                                        right: cx + sw * 0.5,
                                        bottom: cy + sh_h * 0.5,
                                    },
                                    radiusX: rad,
                                    radiusY: rad,
                                };
                                if *filled {
                                    if let Ok(b) = self.d2d_rt.CreateSolidColorBrush(
                                        &to_d2d(sh.color.with_alpha(0.16 * a)),
                                        None,
                                    ) {
                                        self.d2d_rt.FillRoundedRectangle(&rr, &b);
                                    }
                                }
                                if let Ok(hb) = self.d2d_rt.CreateSolidColorBrush(
                                    &to_d2d(OverlayColor::rgba(0.0, 0.0, 0.0, 0.28 * a)),
                                    None,
                                ) {
                                    self.d2d_rt.DrawRoundedRectangle(
                                        &rr,
                                        &hb,
                                        sh.line_width + 1.8,
                                        &self.round_stroke,
                                    );
                                }
                                if let Ok(b) = self.d2d_rt.CreateSolidColorBrush(
                                    &to_d2d(sh.color.with_alpha(0.95 * a)),
                                    None,
                                ) {
                                    self.d2d_rt.DrawRoundedRectangle(
                                        &rr,
                                        &b,
                                        sh.line_width,
                                        &self.round_stroke,
                                    );
                                }
                            }
                            OverlayShapeKind::Line {
                                from,
                                to,
                                arrow_head,
                            } => {
                                let a = fade_alpha(now, sh.created_at, 0.08, sh.expires_at, 0.65);
                                if a <= 0.005 {
                                    continue;
                                }
                                let raw_p = (now
                                    .saturating_duration_since(sh.created_at)
                                    .as_secs_f64()
                                    / sh.draw_duration.max(0.01))
                                    as f32;
                                let p = ease_out_cubic(raw_p);
                                let tip = (
                                    from.0 + (to.0 - from.0) * p,
                                    from.1 + (to.1 - from.1) * p,
                                );
                                self.draw_polyline(
                                    &[*from, tip],
                                    OverlayColor::rgba(0.0, 0.0, 0.0, 0.28 * a),
                                    sh.line_width + 1.8,
                                    false,
                                );
                                self.draw_polyline(
                                    &[*from, tip],
                                    sh.color.with_alpha(0.96 * a),
                                    sh.line_width,
                                    false,
                                );
                                if *arrow_head && (tip.0 - from.0).hypot(tip.1 - from.1) > 6.0 {
                                    let angle = (to.1 - from.1).atan2(to.0 - from.0);
                                    let len = (sh.line_width * 3.1).max(11.0);
                                    let spread = std::f32::consts::PI / 6.4;
                                    let p1 = (
                                        tip.0 - len * (angle - spread).cos(),
                                        tip.1 - len * (angle - spread).sin(),
                                    );
                                    let p2 = (
                                        tip.0 - len * (angle + spread).cos(),
                                        tip.1 - len * (angle + spread).sin(),
                                    );
                                    self.draw_polyline(
                                        &[p1, tip, p2],
                                        sh.color.with_alpha(0.98 * a),
                                        sh.line_width,
                                        false,
                                    );
                                }
                            }
                            OverlayShapeKind::Arc {
                                center,
                                radius,
                                start_deg,
                                end_deg,
                            } => {
                                let a = fade_alpha(now, sh.created_at, 0.08, sh.expires_at, 0.65);
                                if a <= 0.005 {
                                    continue;
                                }
                                let raw_p = (now
                                    .saturating_duration_since(sh.created_at)
                                    .as_secs_f64()
                                    / sh.draw_duration.max(0.01))
                                    as f32;
                                let cur_end = start_deg + (end_deg - start_deg) * ease_out_cubic(raw_p);
                                let steps = 36usize;
                                let mut pts = Vec::with_capacity(steps + 1);
                                for i in 0..=steps {
                                    let deg = start_deg + (cur_end - start_deg) * (i as f32 / steps as f32);
                                    let rad = deg.to_radians();
                                    pts.push((center.0 + radius * rad.cos(), center.1 + radius * rad.sin()));
                                }
                                self.draw_polyline(&pts, sh.color.with_alpha(0.95 * a), sh.line_width, false);
                            }
                            OverlayShapeKind::Polyline { points, closed } => {
                                let a = fade_alpha(now, sh.created_at, 0.08, sh.expires_at, 0.65);
                                if a <= 0.005 {
                                    continue;
                                }
                                let raw_p = (now
                                    .saturating_duration_since(sh.created_at)
                                    .as_secs_f64()
                                    / sh.draw_duration.max(0.01))
                                    as f32;
                                let p = ease_out_cubic(raw_p);
                                let pts = progressive_points(points, p);
                                self.draw_polyline(
                                    &pts,
                                    sh.color.with_alpha(0.95 * a),
                                    sh.line_width,
                                    *closed && p >= 0.98,
                                );
                            }
                        }
                    }

                    // 3. Freehand pen strokes with dark contrast halo
                    for s in &pen {
                        let a = fade_alpha(now, s.created_at, 0.06, s.expires_at, 0.65);
                        if a <= 0.005 {
                            continue;
                        }
                        let raw_p = (now.saturating_duration_since(s.created_at).as_secs_f64()
                            / s.draw_duration.max(0.01)) as f32;
                        let pts = progressive_points(&s.points, ease_out_cubic(raw_p));
                        self.draw_polyline(
                            &pts,
                            OverlayColor::rgba(0.0, 0.0, 0.0, 0.28 * a),
                            s.line_width + 2.0,
                            false,
                        );
                        self.draw_polyline(&pts, s.color.with_alpha(0.96 * a), s.line_width, false);
                    }

                    // 4. Non-overlapping frosted callout cards
                    let mut placed: Vec<CardRect> = Vec::new();
                    let bw = self.width as f32;
                    let bh = self.height as f32;
                    for c in &cards {
                        let a = fade_alpha(now, c.created_at, 0.15, c.expires_at, 0.45);
                        if a <= 0.01 {
                            continue;
                        }
                        let enter_t = (now.saturating_duration_since(c.created_at).as_secs_f64() / 0.22)
                            .clamp(0.0, 1.0) as f32;
                        let enter_off = (1.0 - ease_out_cubic(enter_t)) * 8.0;
                        let font_pt = (c.font_size * 0.85).clamp(14.0, 16.0);
                        let Some(fmt) = self.make_text_format(font_pt) else {
                            continue;
                        };
                        let text_w = to_wide(&c.text);
                        let max_w = (bw * 0.28).clamp(220.0, 380.0);
                        let Ok(layout) = self.dwrite.CreateTextLayout(&text_w[..text_w.len() - 1], &fmt, max_w, 300.0) else {
                            continue;
                        };
                        let mut metrics = DWRITE_TEXT_METRICS::default();
                        let _ = layout.GetMetrics(&mut metrics);

                        let pad_left = 20.0f32;
                        let pad_right = 14.0f32;
                        let pad_y = 9.5f32;
                        let card_w = metrics.widthIncludingTrailingWhitespace.ceil() + pad_left + pad_right;
                        let card_h = metrics.height.ceil() + pad_y * 2.0;

                        let rect = resolve_card_placement(
                            c.point.0,
                            c.point.1,
                            card_w,
                            card_h,
                            bw,
                            bh,
                            &placed,
                        );
                        placed.push(rect);

                        let rr = D2D1_ROUNDED_RECT {
                            rect: D2D_RECT_F {
                                left: rect.x,
                                top: rect.y + enter_off,
                                right: rect.x + rect.w,
                                bottom: rect.y + enter_off + rect.h,
                            },
                            radiusX: 12.0,
                            radiusY: 12.0,
                        };

                        if let Ok(bg_brush) = self.d2d_rt.CreateSolidColorBrush(
                            &to_d2d(OverlayColor::rgba(0.08, 0.09, 0.13, 0.86 * a)),
                            None,
                        ) {
                            self.d2d_rt.FillRoundedRectangle(&rr, &bg_brush);
                        }
                        if let Ok(border_brush) = self.d2d_rt.CreateSolidColorBrush(
                            &to_d2d(c.color.with_alpha(0.38 * a)),
                            None,
                        ) {
                            self.d2d_rt.DrawRoundedRectangle(&rr, &border_brush, 1.0, None);
                        }

                        // Left accent indicator bar
                        let bar_h = (rect.h - 16.0).max(12.0);
                        let bar_rr = D2D1_ROUNDED_RECT {
                            rect: D2D_RECT_F {
                                left: rect.x + 8.5,
                                top: rect.y + enter_off + (rect.h - bar_h) * 0.5,
                                right: rect.x + 12.0,
                                bottom: rect.y + enter_off + (rect.h + bar_h) * 0.5,
                            },
                            radiusX: 1.75,
                            radiusY: 1.75,
                        };
                        if let Ok(bar_brush) = self.d2d_rt.CreateSolidColorBrush(
                            &to_d2d(c.color.with_alpha(0.95 * a)),
                            None,
                        ) {
                            self.d2d_rt.FillRoundedRectangle(&bar_rr, &bar_brush);
                        }

                        if let Ok(txt_brush) = self.d2d_rt.CreateSolidColorBrush(
                            &to_d2d(OverlayColor::rgba(0.98, 0.98, 0.99, a)),
                            None,
                        ) {
                            self.d2d_rt.DrawTextLayout(
                                D2D_POINT_2F {
                                    x: rect.x + pad_left,
                                    y: rect.y + enter_off + pad_y,
                                },
                                &layout,
                                &txt_brush,
                                Default::default(),
                            );
                        }
                    }

                    let _ = self.d2d_rt.EndDraw(None, None);
                }

                let dst_pt = POINT { x: 0, y: 0 };
                let src_pt = POINT { x: 0, y: 0 };
                let sz = SIZE {
                    cx: self.width,
                    cy: self.height,
                };
                let blend = BLENDFUNCTION {
                    BlendOp: AC_SRC_OVER as u8,
                    BlendFlags: 0,
                    SourceConstantAlpha: 255,
                    AlphaFormat: AC_SRC_ALPHA as u8,
                };
                let _ = UpdateLayeredWindow(
                    hwnd,
                    HDC::default(),
                    Some(&dst_pt),
                    Some(&sz),
                    self.mem_dc,
                    Some(&src_pt),
                    COLORREF(0),
                    Some(&blend),
                    ULW_ALPHA,
                );

                // On-demand 60fps loop: stop timer when scene becomes empty (0% idle GPU)
                if is_empty && self.timer_running {
                    let _ = KillTimer(hwnd, TIMER_ID);
                    self.timer_running = false;
                } else if !is_empty && !self.timer_running {
                    SetTimer(hwnd, TIMER_ID, 16, None);
                    self.timer_running = true;
                }
            }
        }

        unsafe fn draw_polyline(&self, pts: &[(f32, f32)], color: OverlayColor, width: f32, closed: bool) {
            if pts.len() < 2 {
                return;
            }
            let Ok(brush) = self.d2d_rt.CreateSolidColorBrush(&to_d2d(color), None) else {
                return;
            };
            for i in 0..(pts.len() - 1) {
                self.d2d_rt.DrawLine(
                    D2D_POINT_2F { x: pts[i].0, y: pts[i].1 },
                    D2D_POINT_2F { x: pts[i + 1].0, y: pts[i + 1].1 },
                    &brush,
                    width,
                    &self.round_stroke,
                );
            }
            if closed && pts.len() >= 3 {
                self.d2d_rt.DrawLine(
                    D2D_POINT_2F {
                        x: pts[pts.len() - 1].0,
                        y: pts[pts.len() - 1].1,
                    },
                    D2D_POINT_2F { x: pts[0].0, y: pts[0].1 },
                    &brush,
                    width,
                    &self.round_stroke,
                );
            }
        }

        unsafe fn draw_circle_stroke(&self, center: (f32, f32), radius: f32, color: OverlayColor, width: f32) {
            if let Ok(brush) = self.d2d_rt.CreateSolidColorBrush(&to_d2d(color), None) {
                let ellipse = D2D1_ELLIPSE {
                    point: D2D_POINT_2F {
                        x: center.0,
                        y: center.1,
                    },
                    radiusX: radius,
                    radiusY: radius,
                };
                self.d2d_rt.DrawEllipse(&ellipse, &brush, width, None);
            }
        }

        unsafe fn draw_circle_fill(&self, center: (f32, f32), radius: f32, color: OverlayColor) {
            if let Ok(brush) = self.d2d_rt.CreateSolidColorBrush(&to_d2d(color), None) {
                let ellipse = D2D1_ELLIPSE {
                    point: D2D_POINT_2F {
                        x: center.0,
                        y: center.1,
                    },
                    radiusX: radius,
                    radiusY: radius,
                };
                self.d2d_rt.FillEllipse(&ellipse, &brush);
            }
        }
    }

    impl Drop for OverlayWindowState {
        fn drop(&mut self) {
            unsafe {
                SelectObject(self.mem_dc, self.old_obj);
                let _ = DeleteObject(self.dib);
                let _ = DeleteDC(self.mem_dc);
            }
        }
    }

    fn to_d2d(c: OverlayColor) -> D2D1_COLOR_F {
        D2D1_COLOR_F {
            r: c.r,
            g: c.g,
            b: c.b,
            a: c.a,
        }
    }

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(Some(0)).collect()
    }

    fn pick_callout_font(dwrite: &IDWriteFactory) -> String {
        unsafe {
            let mut collection = None;
            if dwrite.GetSystemFontCollection(&mut collection, false).is_ok() {
                if let Some(col) = collection {
                    for candidate in ["Segoe UI Variable Display", "Segoe UI", "Microsoft YaHei UI"] {
                        let wname = to_wide(candidate);
                        let mut idx = 0u32;
                        let mut exists = windows::Win32::Foundation::BOOL(0);
                        if col
                            .FindFamilyName(PCWSTR(wname.as_ptr()), &mut idx, &mut exists)
                            .is_ok()
                            && exists.as_bool()
                        {
                            return candidate.to_string();
                        }
                    }
                }
            }
        }
        "Segoe UI".to_string()
    }

    pub fn create_overlay_window(
        scene: Arc<Mutex<OverlaySceneState>>,
        hwnd_out: Arc<Mutex<isize>>,
    ) -> Result<(), String> {
        unsafe {
            let hinst = GetModuleHandleW(None).map_err(|e| format!("GetModuleHandleW: {}", e))?;
            let class_name = w!("HeyDiveOverlayWindow");
            let wc = WNDCLASSW {
                lpfnWndProc: Some(overlay_wndproc),
                hInstance: hinst.into(),
                lpszClassName: class_name,
                ..Default::default()
            };
            RegisterClassW(&wc);

            let width = GetSystemMetrics(SM_CXSCREEN).max(640);
            let height = GetSystemMetrics(SM_CYSCREEN).max(360);

            let ex_style = WS_EX_TOPMOST
                | WS_EX_LAYERED
                | WS_EX_TRANSPARENT
                | WS_EX_NOACTIVATE
                | WS_EX_TOOLWINDOW;

            let hwnd = CreateWindowExW(
                ex_style,
                class_name,
                w!("HeyDive Overlay"),
                WS_POPUP,
                0,
                0,
                width,
                height,
                None,
                None,
                hinst,
                None,
            )
            .map_err(|e| format!("CreateWindowExW overlay: {}", e))?;

            let _ = SetWindowDisplayAffinity(hwnd, WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDE_FROM_CAPTURE));

            let state = Box::new(OverlayWindowState::new(scene, width, height)?);
            let ptr = Box::into_raw(state);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, ptr as isize);

            if let Ok(mut g) = hwnd_out.lock() {
                *g = hwnd.0 as isize;
            }

            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            (*ptr).render_frame(hwnd);
            Ok(())
        }
    }

    unsafe extern "system" fn overlay_wndproc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut OverlayWindowState;
        if !ptr.is_null() {
            match msg {
                WM_OVERLAY_WAKE | WM_TIMER => {
                    (*ptr).render_frame(hwnd);
                    return LRESULT(0);
                }
                WM_DESTROY => {
                    let _ = KillTimer(hwnd, TIMER_ID);
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                    drop(Box::from_raw(ptr));
                    return LRESULT(0);
                }
                _ => {}
            }
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_card_collision_push_apart_and_max_two_cap() {
        let mut scene = OverlaySceneState::default();
        let t0 = Instant::now();
        let cyan = OverlayColor::parse(Some("cyan"));

        // Card 1 at (100, 120)
        scene.upsert_card((100.0, 120.0), "First hint", cyan, 15.0, false, t0);
        assert_eq!(scene.cards.len(), 1);

        // Nearby card within <= 165 DIP morphs Card 1 in place (no duplicate!)
        scene.upsert_card((150.0, 140.0), "Updated first hint", cyan, 15.0, false, t0);
        assert_eq!(scene.cards.len(), 1);
        assert_eq!(scene.cards[0].text, "Updated first hint");

        // Card 2 far away (> 165 DIP) adds a 2nd live card
        scene.upsert_card((600.0, 120.0), "Second hint", cyan, 15.0, false, t0);
        assert_eq!(scene.cards.len(), 2);

        // Card 3 far away triggers smooth retirement of Card 1 so at most 2 cards remain non-accelerating
        scene.upsert_card((1100.0, 400.0), "Third hint", cyan, 15.0, false, t0);
        let live_count = scene.cards.iter().filter(|c| !c.is_accelerating_out).count();
        assert_eq!(live_count, MAX_ACTIVE_CARDS);

        // Vertical collision push-apart test
        let first = CardRect {
            x: 200.0,
            y: 120.0,
            w: 220.0,
            h: 44.0,
        };
        let pushed = resolve_card_placement(210.0, 130.0, 220.0, 44.0, 1920.0, 1080.0, &[first]);
        assert!(pushed.y >= first.y + first.h + 10.0);
        assert!(!first.intersects_padded(&pushed, 0.0));
    }

    #[test]
    fn test_new_turn_gap_retires_previous_annotations() {
        let mut scene = OverlaySceneState::default();
        let t0 = Instant::now();
        let cyan = OverlayColor::parse(Some("cyan"));
        scene.upsert_card((200.0, 200.0), "Turn 1", cyan, 15.0, false, t0);
        let t1 = t0 + Duration::from_secs_f64(3.0); // > 2.4s gap
        scene.upsert_card((600.0, 400.0), "Turn 2", cyan, 15.0, false, t1);
        assert!(scene.cards[0].is_accelerating_out);
        assert!(!scene.cards[1].is_accelerating_out);
    }
}
