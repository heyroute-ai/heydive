use crate::overlay::{OverlayColor, OverlayController, OverlayShapeKind, OverlayStroke};
use crate::sequencer::CancelToken;
use serde_json::Value;
use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// Magic `dwExtraInfo` tag stamped onto synthetic `SendInput` events so Raw Input
/// physical courtesy monitoring ignores HeyDive's own injected pointer/key events.
pub const SYNTHETIC_EXTRA_INFO_TAG: usize = 0x4844_4956; // "HDIV"

pub const COURTESY_QUIET_MS: u64 = 1500;

pub const PROTECTED_WINDOWS_PROCESSES: &[&str] = &[
    "windowsterminal.exe",
    "powershell.exe",
    "pwsh.exe",
    "cmd.exe",
    "1password.exe",
    "bitwarden.exe",
    "keepassxc.exe",
    "dashlane.exe",
    "credentialuibroker.exe",
    "wezterm-gui.exe",
    "alacritty.exe",
];

pub struct CourtesyState {
    pub pointer_quiet: Duration,
    pub keyboard_quiet: Duration,
    pub quiet_until: Option<Instant>,
    pub guard_high_risk_apps: bool,
}

impl Default for CourtesyState {
    fn default() -> Self {
        Self {
            pointer_quiet: Duration::from_millis(COURTESY_QUIET_MS),
            keyboard_quiet: Duration::from_millis(COURTESY_QUIET_MS),
            quiet_until: None,
            guard_high_risk_apps: true,
        }
    }
}

impl CourtesyState {
    pub fn record_physical_pointer(&mut self) {
        let until = Instant::now() + self.pointer_quiet;
        if self.quiet_until.map(|u| until > u).unwrap_or(true) {
            self.quiet_until = Some(until);
        }
    }

    pub fn record_physical_key(&mut self) {
        let until = Instant::now() + self.keyboard_quiet;
        if self.quiet_until.map(|u| until > u).unwrap_or(true) {
            self.quiet_until = Some(until);
        }
    }

    pub fn remaining_quiet(&self) -> Option<Duration> {
        let until = self.quiet_until?;
        let now = Instant::now();
        if now < until {
            Some(until - now)
        } else {
            None
        }
    }

    pub fn is_human_active(&self) -> bool {
        self.remaining_quiet().is_some()
    }

    pub fn is_protected_process(&self, exe_name: &str) -> bool {
        if !self.guard_high_risk_apps {
            return false;
        }
        let lower = exe_name.to_ascii_lowercase();
        PROTECTED_WINDOWS_PROCESSES.iter().any(|p| *p == lower)
    }
}

/// Split arbitrary Unicode string (including CJK and Emoji outside BMP) into UTF-16 code units
/// ready for Windows `KEYEVENTF_UNICODE` injection.
pub fn encode_utf16_units(text: &str) -> Vec<u16> {
    text.encode_utf16().collect()
}

/// Convert desktop coordinates `(x, y)` into Windows `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK`
/// normalized `[0..65535]` coordinates across multi-monitor virtual desktop bounds.
pub fn normalize_virtual_desktop_coords(
    x: f32,
    y: f32,
    vx: i32,
    vy: i32,
    vw: i32,
    vh: i32,
) -> (i32, i32) {
    let w = vw.max(1) as f64;
    let h = vh.max(1) as f64;
    let nx = (((x as f64 - vx as f64) * 65535.0) / (w - 1.0).max(1.0))
        .round()
        .clamp(0.0, 65535.0) as i32;
    let ny = (((y as f64 - vy as f64) * 65535.0) / (h - 1.0).max(1.0))
        .round()
        .clamp(0.0, 65535.0) as i32;
    (nx, ny)
}

pub struct WindowsInputEngine {
    pub courtesy: Arc<Mutex<CourtesyState>>,
    held_modifiers: Mutex<HashSet<String>>,
    held_vkeys: Mutex<HashSet<u16>>,
    held_mouse_button: Mutex<Option<String>>,
    on_courtesy_yield: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    on_safety_blocked: Mutex<Option<Arc<dyn Fn(String) + Send + Sync>>>,
}

impl Default for WindowsInputEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl WindowsInputEngine {
    pub fn new() -> Self {
        Self {
            courtesy: Arc::new(Mutex::new(CourtesyState::default())),
            held_modifiers: Mutex::new(HashSet::new()),
            held_vkeys: Mutex::new(HashSet::new()),
            held_mouse_button: Mutex::new(None),
            on_courtesy_yield: Mutex::new(None),
            on_safety_blocked: Mutex::new(None),
        }
    }

    pub fn set_callbacks(
        &self,
        on_yield: Arc<dyn Fn() + Send + Sync>,
        on_blocked: Arc<dyn Fn(String) + Send + Sync>,
    ) {
        if let Ok(mut g) = self.on_courtesy_yield.lock() {
            *g = Some(on_yield);
        }
        if let Ok(mut g) = self.on_safety_blocked.lock() {
            *g = Some(on_blocked);
        }
    }

    pub fn set_guard_high_risk(&self, enabled: bool) {
        if let Ok(mut c) = self.courtesy.lock() {
            c.guard_high_risk_apps = enabled;
        }
    }

    pub fn record_physical_input(&self, is_keyboard: bool) {
        if let Ok(mut c) = self.courtesy.lock() {
            if is_keyboard {
                c.record_physical_key();
            } else {
                c.record_physical_pointer();
            }
        }
    }

    pub fn active_modifiers_list(&self) -> Vec<String> {
        let mut list: Vec<String> = self
            .held_modifiers
            .lock()
            .map(|s| s.iter().cloned().collect())
            .unwrap_or_default();
        list.sort();
        list
    }

    pub fn is_canvas_command_type(ctype: &str) -> bool {
        matches!(
            ctype,
            "computer.ink"
                | "computer.annotations.clear"
                | "computer.clear"
                | "computer.box"
                | "computer.fill"
                | "computer.line"
                | "computer.arc"
                | "computer.polyline"
        )
    }

    pub fn release_all(&self) {
        if let Ok(mut btn) = self.held_mouse_button.lock() {
            if let Some(b) = btn.take() {
                send_mouse_button(&b, false);
            }
        }
        if let Ok(mut keys) = self.held_vkeys.lock() {
            for vk in keys.drain() {
                send_vk(vk, false);
            }
        }
        if let Ok(mut mods) = self.held_modifiers.lock() {
            for m in mods.drain() {
                if let Some(vk) = modifier_to_vk(&m) {
                    send_vk(vk, false);
                }
            }
        }
    }

    /// Returns `false` when the command was cancelled while waiting.
    fn wait_out_courtesy_if_needed(&self, token: &CancelToken) -> bool {
        let rem = self
            .courtesy
            .lock()
            .ok()
            .and_then(|c| c.remaining_quiet());
        if let Some(d) = rem {
            if d > Duration::from_millis(20) {
                if let Ok(cb) = self.on_courtesy_yield.lock() {
                    if let Some(ref f) = *cb {
                        f();
                    }
                }
                return token.sleep(d.min(Duration::from_millis(COURTESY_QUIET_MS)));
            }
        }
        !token.is_cancelled()
    }

    fn check_high_risk_foreground(&self) -> Option<String> {
        let guard_enabled = self
            .courtesy
            .lock()
            .map(|c| c.guard_high_risk_apps)
            .unwrap_or(true);
        if !guard_enabled {
            return None;
        }
        let Some(exe) = foreground_process_name() else {
            // Null foreground window often indicates UAC Secure Desktop / Winlogon
            return Some("SecureDesktop".to_string());
        };
        let is_prot = self
            .courtesy
            .lock()
            .map(|c| c.is_protected_process(&exe))
            .unwrap_or(false);
        if is_prot {
            Some(exe)
        } else {
            None
        }
    }

    pub fn execute_canvas_command(
        &self,
        cmd: &Value,
        vw: u32,
        vh: u32,
        overlay: &OverlayController,
    ) -> bool {
        let ctype = cmd.get("type").and_then(|v| v.as_str()).unwrap_or("");
        let color = OverlayColor::parse(cmd.get("color").and_then(|v| v.as_str()));
        let width = to_num(cmd.get("size").or_else(|| cmd.get("width")), 4.0);
        let (sw, sh) = primary_screen_size();
        let pts: Vec<(f32, f32)> = cmd
            .get("points")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|item| parse_point_item(item, vw, vh, sw, sh))
                    .collect()
            })
            .unwrap_or_default();

        match ctype {
            "computer.annotations.clear" | "computer.clear" => {
                overlay.clear_all();
                true
            }
            "computer.box" | "computer.fill" => {
                let filled = ctype == "computer.fill";
                if pts.len() >= 2 {
                    let min_x = pts[0].0.min(pts[1].0);
                    let min_y = pts[0].1.min(pts[1].1);
                    let rw = (pts[1].0 - pts[0].0).abs();
                    let rh = (pts[1].1 - pts[0].1).abs();
                    overlay.add_shape(
                        OverlayShapeKind::Box {
                            x: min_x,
                            y: min_y,
                            w: rw,
                            h: rh,
                            filled,
                        },
                        color,
                        width.max(2.0),
                    );
                } else if let Some((ox, oy)) = cmd
                    .get("origin")
                    .and_then(|o| parse_point_item(o, vw, vh, sw, sh))
                    .or_else(|| extract_xy(cmd, vw, vh, sw, sh))
                {
                    let rw = if vw > 0 {
                        to_num(cmd.get("w").or_else(|| cmd.get("box_width")), 120.0) / vw as f32
                            * sw
                    } else {
                        120.0
                    };
                    let rh = if vh > 0 {
                        to_num(cmd.get("h").or_else(|| cmd.get("box_height")), 64.0) / vh as f32
                            * sh
                    } else {
                        64.0
                    };
                    overlay.add_shape(
                        OverlayShapeKind::Box {
                            x: ox,
                            y: oy,
                            w: rw,
                            h: rh,
                            filled,
                        },
                        color,
                        width.max(2.0),
                    );
                }
                true
            }
            "computer.line" => {
                let p_from = cmd
                    .get("from")
                    .and_then(|v| parse_point_item(v, vw, vh, sw, sh))
                    .or_else(|| pts.first().copied());
                let p_to = cmd
                    .get("to")
                    .and_then(|v| parse_point_item(v, vw, vh, sw, sh))
                    .or_else(|| pts.get(1).copied());
                if let (Some(a), Some(b)) = (p_from, p_to) {
                    let arrow = cmd.get("arrow").and_then(|v| v.as_bool()).unwrap_or(true);
                    overlay.add_shape(
                        OverlayShapeKind::Line {
                            from: a,
                            to: b,
                            arrow_head: arrow,
                        },
                        color,
                        width.max(2.5),
                    );
                }
                true
            }
            "computer.arc" => {
                if let Some(center) = cmd
                    .get("center")
                    .and_then(|v| parse_point_item(v, vw, vh, sw, sh))
                    .or_else(|| extract_xy(cmd, vw, vh, sw, sh))
                {
                    let radius = to_num(cmd.get("radius"), 36.0).max(12.0);
                    let start_deg = to_num(cmd.get("start_degrees"), 0.0);
                    let end_deg = to_num(cmd.get("end_degrees"), 360.0);
                    overlay.add_shape(
                        OverlayShapeKind::Arc {
                            center,
                            radius,
                            start_deg,
                            end_deg,
                        },
                        color,
                        width.max(2.5),
                    );
                }
                true
            }
            "computer.polyline" => {
                if pts.len() >= 2 {
                    let closed = cmd.get("closed").and_then(|v| v.as_bool()).unwrap_or(false);
                    overlay.add_shape(
                        OverlayShapeKind::Polyline {
                            points: pts,
                            closed,
                        },
                        color,
                        width.max(2.5),
                    );
                }
                true
            }
            "computer.ink" => {
                let tool = cmd
                    .get("tool")
                    .and_then(|v| v.as_str())
                    .unwrap_or("pen")
                    .to_ascii_lowercase();
                let mut stroke_pts = pts;
                if stroke_pts.is_empty() {
                    if let Some(p) = extract_xy(cmd, vw, vh, sw, sh) {
                        stroke_pts.push(p);
                    }
                }
                if tool == "eraser" || tool == "erase" {
                    overlay.erase_near(&stroke_pts, width.max(22.0));
                } else if tool.starts_with("text") || tool == "label" {
                    let raw_text = cmd.get("text").and_then(|v| v.as_str()).unwrap_or("");
                    let is_append = cmd.get("append").and_then(|v| v.as_bool()).unwrap_or(false)
                        || cmd.get("op").and_then(|v| v.as_str()) == Some("append");
                    let trimmed = if is_append {
                        raw_text
                    } else {
                        raw_text.trim()
                    };
                    if !trimmed.is_empty() {
                        let pt = stroke_pts.first().copied().unwrap_or((sw - 420.0, 140.0));
                        overlay.upsert_card(pt, trimmed, color, width.max(15.0), is_append);
                    }
                } else if tool == "bg" {
                    if !stroke_pts.is_empty() {
                        overlay.add_stroke(OverlayStroke::new(
                            stroke_pts,
                            color,
                            width.clamp(18.0, 140.0),
                            true,
                        ));
                    }
                } else if !stroke_pts.is_empty() {
                    let pen_w = match tool.as_str() {
                        "pen3" => 3.2,
                        "pen5" => 5.0,
                        "pen7" => 7.2,
                        _ => width.clamp(2.8, 18.0),
                    };
                    overlay.add_stroke(OverlayStroke::new(stroke_pts, color, pen_w, false));
                }
                true
            }
            _ => false,
        }
    }

    pub fn is_canvas_clear_type(ctype: &str) -> bool {
        matches!(ctype, "computer.annotations.clear" | "computer.clear")
    }

    /// Runs one command to completion, or until `token` is cancelled. A cancelled drag or click
    /// still lets go of what it pressed.
    pub fn execute_input_command(
        &self,
        cmd: &Value,
        vw: u32,
        vh: u32,
        overlay: &OverlayController,
        allow_input: bool,
        token: &CancelToken,
    ) -> bool {
        let ctype = cmd.get("type").and_then(|v| v.as_str()).unwrap_or("");

        if ctype == "computer.sleep" || ctype == "computer.wait" {
            let sec = if cmd.get("seconds").is_some() {
                to_num(cmd.get("seconds"), 0.0)
            } else {
                to_num(cmd.get("ms"), 32.0) / 1000.0
            };
            let clamped = sec.clamp(0.0, 3.0);
            if clamped > 0.0 {
                token.sleep(Duration::from_secs_f32(clamped));
            }
            return true;
        }

        if matches!(
            ctype,
            "computer.safety.started"
                | "computer.safety.finished"
                | "computer.label.updated"
                | "computer.confirm.cancel"
                | "computer.inspect"
        ) {
            return true;
        }

        if !allow_input {
            return true;
        }

        if !self.wait_out_courtesy_if_needed(token) {
            return false;
        }

        if matches!(
            ctype,
            "computer.text"
                | "computer.press"
                | "computer.hotkey"
                | "computer.key"
                | "computer.key_hold"
                | "computer.click"
        ) {
            if let Some(blocked) = self.check_high_risk_foreground() {
                if let Ok(cb) = self.on_safety_blocked.lock() {
                    if let Some(ref f) = *cb {
                        f(blocked);
                    }
                }
                return false;
            }
        }

        let (sw, sh) = primary_screen_size();

        match ctype {
            "computer.hold" | "computer.key_hold" => {
                let k = cmd
                    .get("key")
                    .or_else(|| cmd.get("name"))
                    .or_else(|| cmd.get("character"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if let Some(vk) = modifier_to_vk(&k) {
                    if let Ok(mut mods) = self.held_modifiers.lock() {
                        if mods.insert(k) {
                            return send_vk(vk, true);
                        }
                    }
                    return true;
                }
                if let Some(vk) = key_name_to_vk(&k) {
                    if let Ok(mut keys) = self.held_vkeys.lock() {
                        if keys.insert(vk) {
                            return send_vk(vk, true);
                        }
                    }
                }
                true
            }
            "computer.release" | "computer.key_release" | "computer.mouse_button_release" => {
                let k = cmd
                    .get("key")
                    .or_else(|| cmd.get("name"))
                    .or_else(|| cmd.get("character"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if k.is_empty() || ctype == "computer.mouse_button_release" {
                    self.release_all();
                    return true;
                }
                if let Some(vk) = modifier_to_vk(&k) {
                    if let Ok(mut mods) = self.held_modifiers.lock() {
                        mods.remove(&k);
                    }
                    return send_vk(vk, false);
                }
                if let Some(vk) = key_name_to_vk(&k) {
                    if let Ok(mut keys) = self.held_vkeys.lock() {
                        keys.remove(&vk);
                    }
                    return send_vk(vk, false);
                }
                true
            }
            "computer.move" => {
                if let Some((x, y)) = extract_xy(cmd, vw, vh, sw, sh) {
                    return send_mouse_move(x, y);
                }
                true
            }
            "computer.click" => {
                let explicit = extract_xy(cmd, vw, vh, sw, sh);
                let pt = explicit.unwrap_or_else(current_cursor_pos);
                let btn = cmd
                    .get("button")
                    .and_then(|v| v.as_str())
                    .unwrap_or("left")
                    .to_ascii_lowercase();
                let clicks = to_num(cmd.get("clicks").or_else(|| cmd.get("click_count")), 1.0)
                    .round()
                    .clamp(1.0, 3.0) as u32;
                let extra_mods: Vec<String> = cmd
                    .get("modifiers")
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|s| s.as_str().map(|x| x.to_ascii_lowercase()))
                            .collect()
                    })
                    .unwrap_or_default();

                overlay.fade_out_for_desktop_action();
                overlay.show_click_ripple(pt);

                let mut ok = true;
                if explicit.is_some() {
                    ok &= send_mouse_move(pt.0, pt.1);
                    thread::sleep(Duration::from_millis(12));
                }

                let mod_vks: Vec<u16> = extra_mods.iter().filter_map(|m| modifier_to_vk(m)).collect();
                for &vk in &mod_vks {
                    ok &= send_vk(vk, true);
                }
                for _ in 0..clicks {
                    if token.is_cancelled() {
                        break;
                    }
                    ok &= send_mouse_button(&btn, true);
                    thread::sleep(Duration::from_millis(16));
                    ok &= send_mouse_button(&btn, false);
                    thread::sleep(Duration::from_millis(16));
                }
                for &vk in mod_vks.iter().rev() {
                    ok &= send_vk(vk, false);
                }
                ok
            }
            "computer.drag" | "computer.mouse_button_hold" => {
                let raw_path = cmd
                    .get("path")
                    .or_else(|| cmd.get("points"))
                    .and_then(|v| v.as_array());
                if raw_path.map(|a| a.is_empty()).unwrap_or(true)
                    && cmd.get("end_x").is_none()
                    && cmd.get("end_y").is_none()
                {
                    let btn = cmd
                        .get("button")
                        .and_then(|v| v.as_str())
                        .unwrap_or("left")
                        .to_ascii_lowercase();
                    let mut ok = true;
                    if let Some((x, y)) = extract_xy(cmd, vw, vh, sw, sh) {
                        ok &= send_mouse_move(x, y);
                    }
                    ok &= send_mouse_button(&btn, true);
                    if ok {
                        if let Ok(mut held) = self.held_mouse_button.lock() {
                            *held = Some(btn);
                        }
                    }
                    return ok;
                }
                overlay.fade_out_for_desktop_action();
                if let Some(arr) = raw_path {
                    let pts: Vec<(f32, f32)> = arr
                        .iter()
                        .filter_map(|item| parse_point_item(item, vw, vh, sw, sh))
                        .collect();
                    if pts.len() >= 2 {
                        let mut ok = send_mouse_move(pts[0].0, pts[0].1);
                        ok &= send_mouse_button("left", true);
                        thread::sleep(Duration::from_millis(18));
                        for &(px, py) in &pts[1..] {
                            if token.is_cancelled() {
                                break;
                            }
                            ok &= send_mouse_move(px, py);
                            thread::sleep(Duration::from_millis(12));
                        }
                        ok &= send_mouse_button("left", false);
                        return ok;
                    }
                }
                let p0 = map_point(
                    to_num(cmd.get("start_x").or_else(|| cmd.get("x")), 0.0),
                    to_num(cmd.get("start_y").or_else(|| cmd.get("y")), 0.0),
                    vw,
                    vh,
                    sw,
                    sh,
                );
                let p1 = map_point(
                    to_num(cmd.get("end_x"), p0.0),
                    to_num(cmd.get("end_y"), p0.1),
                    vw,
                    vh,
                    sw,
                    sh,
                );
                let mut ok = send_mouse_move(p0.0, p0.1);
                ok &= send_mouse_button("left", true);
                thread::sleep(Duration::from_millis(20));
                for step in 1..=8 {
                    if token.is_cancelled() {
                        break;
                    }
                    let t = step as f32 / 8.0;
                    ok &= send_mouse_move(p0.0 + (p1.0 - p0.0) * t, p0.1 + (p1.1 - p0.1) * t);
                    thread::sleep(Duration::from_millis(10));
                }
                ok &= send_mouse_button("left", false);
                ok
            }
            "computer.scroll" => {
                overlay.fade_out_for_desktop_action();
                let mut ok = true;
                if let Some((x, y)) = extract_xy(cmd, vw, vh, sw, sh) {
                    ok &= send_mouse_move(x, y);
                }
                let dx = to_num(cmd.get("delta_x").or_else(|| cmd.get("dx")), 0.0).round() as i32;
                let dy = to_num(cmd.get("delta_y").or_else(|| cmd.get("dy")), 0.0).round() as i32;
                ok &= send_mouse_scroll(dx, dy);
                ok
            }
            "computer.text" => {
                overlay.fade_out_for_desktop_action();
                if let Some(text) = cmd.get("text").and_then(|v| v.as_str()) {
                    return send_unicode_text(text, token);
                }
                true
            }
            "computer.press" | "computer.hotkey" | "computer.key" => {
                overlay.fade_out_for_desktop_action();
                let raw_key = cmd
                    .get("name")
                    .or_else(|| cmd.get("key"))
                    .or_else(|| cmd.get("character"))
                    .or_else(|| cmd.get("hotkey"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let key = raw_key.to_ascii_lowercase();
                let extra_mods: Vec<String> = cmd
                    .get("modifiers")
                    .and_then(|v| v.as_array())
                    .map(|a| {
                        a.iter()
                            .filter_map(|s| s.as_str().map(|x| x.to_ascii_lowercase()))
                            .collect()
                    })
                    .unwrap_or_default();

                if key == "show_desktop" {
                    return press_vk_chord(0x44, &[0x5B]); // Win+D
                }
                if let Some(vk) = key_name_to_vk(&key) {
                    let mod_vks: Vec<u16> =
                        extra_mods.iter().filter_map(|m| modifier_to_vk(m)).collect();
                    return press_vk_chord(vk, &mod_vks);
                }
                if raw_key.chars().count() == 1 {
                    return send_unicode_text(raw_key, token);
                }
                false
            }
            _ => true,
        }
    }
}

fn to_num(val: Option<&Value>, fallback: f32) -> f32 {
    let Some(v) = val else { return fallback };
    if let Some(n) = v.as_f64() {
        return n as f32;
    }
    if let Some(s) = v.as_str() {
        if let Ok(n) = s.trim().parse::<f32>() {
            return n;
        }
    }
    if let Some(obj) = v.as_object() {
        for k in ["value", "absolute", "px", "pixels", "x", "y", "ms", "seconds", "amount"] {
            if let Some(inner) = obj.get(k) {
                return to_num(Some(inner), fallback);
            }
        }
    }
    fallback
}

fn map_point(x: f32, y: f32, vw: u32, vh: u32, sw: f32, sh: f32) -> (f32, f32) {
    let px = if vw > 0 && vh > 0 {
        x / vw as f32 * sw
    } else {
        x
    };
    let py = if vw > 0 && vh > 0 {
        y / vh as f32 * sh
    } else {
        y
    };
    (px.clamp(0.0, (sw - 1.0).max(0.0)), py.clamp(0.0, (sh - 1.0).max(0.0)))
}

fn parse_point_item(item: &Value, vw: u32, vh: u32, sw: f32, sh: f32) -> Option<(f32, f32)> {
    if let Some(arr) = item.as_array() {
        if arr.len() >= 2 {
            return Some(map_point(
                to_num(arr.first(), 0.0),
                to_num(arr.get(1), 0.0),
                vw,
                vh,
                sw,
                sh,
            ));
        }
    }
    if let Some(obj) = item.as_object() {
        if obj.contains_key("x") && obj.contains_key("y") {
            return Some(map_point(
                to_num(obj.get("x"), 0.0),
                to_num(obj.get("y"), 0.0),
                vw,
                vh,
                sw,
                sh,
            ));
        }
    }
    if let Some(s) = item.as_str() {
        if let Some((a, b)) = s.split_once(',') {
            if let (Ok(x), Ok(y)) = (a.trim().parse::<f32>(), b.trim().parse::<f32>()) {
                return Some(map_point(x, y, vw, vh, sw, sh));
            }
        }
    }
    None
}

fn extract_xy(cmd: &Value, vw: u32, vh: u32, sw: f32, sh: f32) -> Option<(f32, f32)> {
    if cmd.get("x").is_some() && cmd.get("y").is_some() {
        return Some(map_point(
            to_num(cmd.get("x"), 0.0),
            to_num(cmd.get("y"), 0.0),
            vw,
            vh,
            sw,
            sh,
        ));
    }
    for key in ["position", "point", "pos", "coord", "coordinates", "target", "location"] {
        if let Some(v) = cmd.get(key) {
            if let Some(p) = parse_point_item(v, vw, vh, sw, sh) {
                return Some(p);
            }
        }
    }
    None
}

fn modifier_to_vk(name: &str) -> Option<u16> {
    match name.to_ascii_lowercase().as_str() {
        "shift" => Some(0x10),
        "ctrl" | "control" => Some(0x11),
        "alt" | "option" => Some(0x12),
        "cmd" | "command" | "meta" | "super" | "win" => Some(0x5B),
        _ => None,
    }
}

fn key_name_to_vk(name: &str) -> Option<u16> {
    let lower = name.to_ascii_lowercase();
    if lower.len() == 1 {
        let ch = lower.as_bytes()[0];
        if ch.is_ascii_lowercase() {
            return Some((ch - b'a' + 0x41) as u16);
        }
        if ch.is_ascii_digit() {
            return Some((ch - b'0' + 0x30) as u16);
        }
    }
    match lower.as_str() {
        "return" | "enter" => Some(0x0D),
        "tab" => Some(0x09),
        "space" | " " => Some(0x20),
        "backspace" => Some(0x08),
        "delete" | "forwarddelete" | "forward_delete" => Some(0x2E),
        "escape" | "esc" => Some(0x1B),
        "left" | "arrowleft" => Some(0x25),
        "up" | "arrowup" => Some(0x26),
        "right" | "arrowright" => Some(0x27),
        "down" | "arrowdown" => Some(0x28),
        "home" => Some(0x24),
        "end" => Some(0x23),
        "pageup" | "page_up" => Some(0x21),
        "pagedown" | "page_down" => Some(0x22),
        "f1" => Some(0x70),
        "f2" => Some(0x71),
        "f3" => Some(0x72),
        "f4" => Some(0x73),
        "f5" => Some(0x74),
        "f6" => Some(0x75),
        "f7" => Some(0x76),
        "f8" => Some(0x77),
        "f9" => Some(0x78),
        "f10" => Some(0x79),
        "f11" => Some(0x7A),
        "f12" => Some(0x7B),
        _ => None,
    }
}

#[cfg(windows)]
fn primary_screen_size() -> (f32, f32) {
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};
    unsafe {
        (
            GetSystemMetrics(SM_CXSCREEN).max(1) as f32,
            GetSystemMetrics(SM_CYSCREEN).max(1) as f32,
        )
    }
}

#[cfg(not(windows))]
fn primary_screen_size() -> (f32, f32) {
    (1920.0, 1080.0)
}

#[cfg(windows)]
fn current_cursor_pos() -> (f32, f32) {
    use windows::Win32::Foundation::POINT;
    use windows::Win32::UI::WindowsAndMessaging::GetCursorPos;
    let mut pt = POINT::default();
    unsafe {
        let _ = GetCursorPos(&mut pt);
    }
    (pt.x as f32, pt.y as f32)
}

#[cfg(not(windows))]
fn current_cursor_pos() -> (f32, f32) {
    (0.0, 0.0)
}

#[cfg(windows)]
fn foreground_process_name() -> Option<String> {
    use windows::core::PWSTR;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT,
        PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};

    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.0.is_null() {
            return None;
        }
        let mut pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid == 0 {
            return None;
        }
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 512];
        let mut len = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_FORMAT(0),
            PWSTR(buf.as_mut_ptr()),
            &mut len,
        )
        .is_ok();
        let _ = CloseHandle(handle);
        if !ok {
            return None;
        }
        let full = String::from_utf16_lossy(&buf[..len as usize]);
        let name = full.rsplit(['\\', '/']).next().unwrap_or(&full).to_string();
        Some(name)
    }
}

#[cfg(not(windows))]
fn foreground_process_name() -> Option<String> {
    Some("explorer.exe".to_string())
}

#[cfg(windows)]
fn send_mouse_move(x: f32, y: f32) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_ABSOLUTE, MOUSEEVENTF_MOVE,
        MOUSEEVENTF_VIRTUALDESK, MOUSEINPUT,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
        SM_YVIRTUALSCREEN,
    };

    unsafe {
        let vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
        let vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
        let vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
        let vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        let (nx, ny) = normalize_virtual_desktop_coords(x, y, vx, vy, vw, vh);
        let input = INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: nx,
                    dy: ny,
                    mouseData: 0,
                    dwFlags: MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                    time: 0,
                    dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                },
            },
        };
        SendInput(&[input], std::mem::size_of::<INPUT>() as i32) != 0
    }
}

#[cfg(not(windows))]
fn send_mouse_move(_x: f32, _y: f32) -> bool {
    true
}

#[cfg(windows)]
fn send_mouse_button(button: &str, down: bool) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP,
        MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP,
        MOUSEINPUT,
    };

    let flags = match (button, down) {
        ("right", true) => MOUSEEVENTF_RIGHTDOWN,
        ("right", false) => MOUSEEVENTF_RIGHTUP,
        ("middle", true) => MOUSEEVENTF_MIDDLEDOWN,
        ("middle", false) => MOUSEEVENTF_MIDDLEUP,
        (_, true) => MOUSEEVENTF_LEFTDOWN,
        (_, false) => MOUSEEVENTF_LEFTUP,
    };
    let input = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx: 0,
                dy: 0,
                mouseData: 0,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
            },
        },
    };
    unsafe { SendInput(&[input], std::mem::size_of::<INPUT>() as i32) != 0 }
}

#[cfg(not(windows))]
fn send_mouse_button(_button: &str, _down: bool) -> bool {
    true
}

#[cfg(windows)]
fn send_mouse_scroll(dx: i32, dy: i32) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_HWHEEL, MOUSEEVENTF_WHEEL, MOUSEINPUT,
    };

    let mut inputs = Vec::new();
    if dy != 0 {
        inputs.push(INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: 0,
                    dy: 0,
                    mouseData: (dy * 3) as u32,
                    dwFlags: MOUSEEVENTF_WHEEL,
                    time: 0,
                    dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                },
            },
        });
    }
    if dx != 0 {
        inputs.push(INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dx: 0,
                    dy: 0,
                    mouseData: (dx * 3) as u32,
                    dwFlags: MOUSEEVENTF_HWHEEL,
                    time: 0,
                    dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                },
            },
        });
    }
    if inputs.is_empty() {
        return true;
    }
    unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) != 0 }
}

#[cfg(not(windows))]
fn send_mouse_scroll(_dx: i32, _dy: i32) -> bool {
    true
}

#[cfg(windows)]
fn send_vk(vk: u16, down: bool) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, VIRTUAL_KEY,
    };

    let input = INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(vk),
                wScan: 0,
                dwFlags: if down {
                    Default::default()
                } else {
                    KEYEVENTF_KEYUP
                },
                time: 0,
                dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
            },
        },
    };
    unsafe { SendInput(&[input], std::mem::size_of::<INPUT>() as i32) != 0 }
}

#[cfg(not(windows))]
fn send_vk(_vk: u16, _down: bool) -> bool {
    true
}

fn press_vk_chord(vk: u16, mod_vks: &[u16]) -> bool {
    let mut ok = true;
    for &m in mod_vks {
        ok &= send_vk(m, true);
        thread::sleep(Duration::from_millis(6));
    }
    ok &= send_vk(vk, true);
    thread::sleep(Duration::from_millis(10));
    ok &= send_vk(vk, false);
    thread::sleep(Duration::from_millis(8));
    for &m in mod_vks.iter().rev() {
        ok &= send_vk(m, false);
        thread::sleep(Duration::from_millis(6));
    }
    ok
}

#[cfg(windows)]
fn send_unicode_text(text: &str, token: &CancelToken) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE,
        VIRTUAL_KEY,
    };

    for ch in text.chars() {
        if token.is_cancelled() {
            return false;
        }
        if ch == '\n' || ch == '\r' {
            if !press_vk_chord(0x0D, &[]) {
                return false;
            }
            continue;
        }
        if ch == '\t' {
            if !press_vk_chord(0x09, &[]) {
                return false;
            }
            continue;
        }
        let mut buf = [0u16; 2];
        let units = ch.encode_utf16(&mut buf);
        let mut inputs = Vec::with_capacity(units.len() * 2);
        for &u in units.iter() {
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: u,
                        dwFlags: KEYEVENTF_UNICODE,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            });
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: u,
                        dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            });
        }
        let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
        if sent == 0 {
            return false;
        }
        thread::sleep(Duration::from_millis(6));
    }
    true
}

#[cfg(not(windows))]
fn send_unicode_text(_text: &str, _token: &CancelToken) -> bool {
    true
}

/// Register global Raw Input listeners (mouse & keyboard) on `hwnd` to detect physical human input.
#[cfg(windows)]
pub fn register_raw_input_courtesy(hwnd: windows::Win32::Foundation::HWND) -> bool {
    use windows::Win32::UI::Input::{RegisterRawInputDevices, RAWINPUTDEVICE, RIDEV_INPUTSINK};

    let devices = [
        RAWINPUTDEVICE {
            usUsagePage: 0x01, // Generic Desktop
            usUsage: 0x02,     // Mouse
            dwFlags: RIDEV_INPUTSINK,
            hwndTarget: hwnd,
        },
        RAWINPUTDEVICE {
            usUsagePage: 0x01, // Generic Desktop
            usUsage: 0x06,     // Keyboard
            dwFlags: RIDEV_INPUTSINK,
            hwndTarget: hwnd,
        },
    ];
    unsafe {
        RegisterRawInputDevices(&devices, std::mem::size_of::<RAWINPUTDEVICE>() as u32).is_ok()
    }
}

/// Inspect a `WM_INPUT` message. Returns `(is_physical_human, is_keyboard, is_esc_keydown)`.
#[cfg(windows)]
pub fn inspect_wm_input(lparam: windows::Win32::Foundation::LPARAM) -> (bool, bool, bool) {
    use windows::Win32::UI::Input::{
        GetRawInputData, HRAWINPUT, RAWINPUT, RAWINPUTHEADER, RID_INPUT, RIM_TYPEKEYBOARD,
        RIM_TYPEMOUSE,
    };
    use windows::Win32::UI::WindowsAndMessaging::{WM_KEYDOWN, WM_SYSKEYDOWN};

    unsafe {
        let hraw = HRAWINPUT(lparam.0 as *mut _);
        let mut size: u32 = 0;
        let hdr_size = std::mem::size_of::<RAWINPUTHEADER>() as u32;
        if GetRawInputData(hraw, RID_INPUT, None, &mut size, hdr_size) != 0 || size == 0 {
            return (false, false, false);
        }
        let mut buf = vec![0u8; size as usize];
        if GetRawInputData(
            hraw,
            RID_INPUT,
            Some(buf.as_mut_ptr() as *mut _),
            &mut size,
            hdr_size,
        ) != size
        {
            return (false, false, false);
        }
        let raw = &*(buf.as_ptr() as *const RAWINPUT);
        let rtype = raw.header.dwType;
        if rtype == RIM_TYPEMOUSE.0 {
            let mouse = raw.data.mouse;
            let extra = mouse.ulExtraInformation as usize;
            if extra == SYNTHETIC_EXTRA_INFO_TAG {
                return (false, false, false);
            }
            let moved = mouse.lLastX != 0 || mouse.lLastY != 0;
            let btn_flags = mouse.Anonymous.Anonymous.usButtonFlags;
            if moved || btn_flags != 0 {
                return (true, false, false);
            }
        } else if rtype == RIM_TYPEKEYBOARD.0 {
            let kb = raw.data.keyboard;
            let extra = kb.ExtraInformation as usize;
            if extra == SYNTHETIC_EXTRA_INFO_TAG {
                return (false, true, false);
            }
            let is_down = kb.Message == WM_KEYDOWN || kb.Message == WM_SYSKEYDOWN;
            let is_esc = is_down && kb.VKey == 0x1B;
            return (true, true, is_esc);
        }
        (false, false, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_utf16_surrogate_pair_splitting() {
        let units = encode_utf16_units("A中🚀");
        // 'A' -> 1 unit, '中' -> 1 unit, '🚀' (U+1F680) -> 2 units (high + low surrogate)
        assert_eq!(units.len(), 4);
        assert_eq!(units[0], 'A' as u16);
        assert_eq!(units[1], '中' as u16);
        assert_eq!(units[2], 0xD83D);
        assert_eq!(units[3], 0xDE80);
    }

    #[test]
    fn test_protected_process_guard() {
        let state = CourtesyState::default();
        assert!(state.is_protected_process("WindowsTerminal.exe"));
        assert!(state.is_protected_process("pwsh.exe"));
        assert!(state.is_protected_process("1Password.exe"));
        assert!(!state.is_protected_process("chrome.exe"));
    }

    #[test]
    fn test_virtual_desktop_coord_normalization() {
        let (nx, ny) = normalize_virtual_desktop_coords(960.0, 540.0, 0, 0, 1920, 1080);
        assert!((nx - 32784).abs() <= 20);
        assert!((ny - 32798).abs() <= 35);
    }
}
