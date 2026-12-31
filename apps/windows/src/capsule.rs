use crate::config;
use crate::dictation::{DictationController, DictationEvent};
use crate::input::{self, WindowsInputEngine};
use crate::sequencer::{Command as DesktopCommand, CommandSequencer, Outcome};
use crate::logger;
use crate::overlay::{OverlayColor, OverlayController, WDA_EXCLUDE_FROM_CAPTURE};
use crate::transport::{self, ConnectParams, RealtimeSessionHandle, TransportEvent};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::login::{self, BrowserLogin};
use crate::update::{self, Prepared};

pub const CAPSULE_CLASS_NAME: &str = "HeyDiveCapsuleWindow";
pub const WM_WAKE_EXISTING: u32 = 0x8000 + 1;

/// Returns the update to install, if that is why the app is quitting.
#[cfg(windows)]
pub fn run_desktop_app(rt: tokio::runtime::Runtime) -> Result<Option<Prepared>, String> {
    win32_capsule::run(rt)
}

#[cfg(not(windows))]
pub fn run_desktop_app(_rt: tokio::runtime::Runtime) -> Result<Option<Prepared>, String> {
    Err("Desktop UI is only supported on Windows".to_string())
}

#[cfg(windows)]
mod win32_capsule {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::process::Command;
    use windows::core::{w, PCWSTR};
    use windows::Win32::Foundation::{
        COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM,
    };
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
        DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_WEIGHT_SEMI_BOLD,
        DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING,
    };
    use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
    use windows::Win32::Graphics::Gdi::{
        CreateCompatibleDC, CreateDIBSection, CreateFontW, CreateSolidBrush, DeleteDC,
        DeleteObject, SelectObject, SetBkColor, SetTextColor, AC_SRC_ALPHA, AC_SRC_OVER,
        BITMAPINFO, BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP, HBRUSH, HDC,
        HFONT, HGDIOBJ,
    };
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::UI::HiDpi::GetDpiForSystem;
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        RegisterHotKey, ReleaseCapture, SetCapture, SetFocus, UnregisterHotKey, HOT_KEY_MODIFIERS,
        MOD_ALT, MOD_CONTROL, MOD_NOREPEAT, MOD_SHIFT, VK_OEM_PERIOD,
    };
    use windows::Win32::UI::Shell::ShellExecuteW;
    use windows::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetCursorPos, GetMessageW, GetWindowLongPtrW, GetWindowRect,
        GetWindowTextLengthW, GetWindowTextW, KillTimer, LoadCursorW, MessageBoxW, PostMessageW,
        PostQuitMessage, RegisterClassW, SendMessageW, SetCursor, SetForegroundWindow, SetTimer,
        SetWindowDisplayAffinity, SetWindowLongPtrW, SetWindowPos, SetWindowTextW, ShowWindow,
        SystemParametersInfoW, TrackPopupMenu, TranslateMessage, UpdateLayeredWindow,
        GWLP_USERDATA, HWND_TOPMOST, IDC_ARROW, IDC_HAND, IDOK, MB_ICONINFORMATION, MB_OKCANCEL,
        MF_CHECKED, MF_POPUP, MF_SEPARATOR, MF_STRING,
        MF_UNCHECKED, MSG, PBT_APMSUSPEND, SPI_GETWORKAREA, SWP_NOACTIVATE, SWP_NOSIZE,
        SWP_NOZORDER, SW_HIDE, SW_SHOW, SW_SHOWNOACTIVATE, SW_SHOWNORMAL, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS,
        TPM_BOTTOMALIGN, TPM_LEFTALIGN, TPM_RETURNCMD, ULW_ALPHA, WINDOW_DISPLAY_AFFINITY,
        WM_CLOSE, WM_COMMAND, WM_CTLCOLOREDIT, WM_CTLCOLORSTATIC, WM_DESTROY, WM_ENDSESSION,
        WM_HOTKEY, WM_INPUT, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE,
        WM_POWERBROADCAST, WM_QUERYENDSESSION, WM_SETFONT, WM_TIMER, WNDCLASSW, WS_BORDER,
        WS_CHILD, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
        WS_VISIBLE,
    };

    const PILL_W_DIP: f32 = 302.0;
    const PILL_H_DIP: f32 = 44.0;
    const DRAWER_W_DIP: i32 = 296;
    const DRAWER_H_DIP: i32 = 38;
    const KEYCARD_W_DIP: i32 = 360;
    const KEYCARD_H_DIP: i32 = 132;

    const RENDER_TIMER_ID: usize = 10;
    const HOTKEY_EMERGENCY_ID: i32 = 1;
    const HOTKEY_DICTATE_ID: i32 = 2;
    const VK_D: u32 = 0x44;
    const WM_TRANSPORT_EVENT: u32 = 0x8000 + 30;
    const WM_COURTESY_TOAST: u32 = 0x8000 + 31;
    const WM_SAFETY_TOAST: u32 = 0x8000 + 32;
    const WM_REMOTE_HANGUP: u32 = 0x8000 + 33;
    const WM_DICTATION_EVENT: u32 = 0x8000 + 34;

    const MENU_MODE_SCREEN: usize = 1009;
    const MENU_MODE_VOICE: usize = 1010;
    const MENU_TOGGLE_DICTATE: usize = 1011;
    const MENU_ALLOW_INPUT: usize = 1001;
    const MENU_GUARD_HIGH_RISK: usize = 1002;
    const MENU_CLEAR_CANVAS: usize = 1003;
    const MENU_OPEN_LOGS: usize = 1004;
    const MENU_CONFIG_KEY: usize = 1005;
    const MENU_STOP_SESSION: usize = 1006;
    const MENU_QUIT: usize = 1007;
    const MENU_ABOUT: usize = 1008;
    const MENU_UPDATE: usize = 1012;
    const MENU_LOGIN: usize = 1013;
    const MENU_VOICE_BASE: usize = 1100;
    const UPDATE_CHECK_INTERVAL: Duration = Duration::from_secs(24 * 3600);

    const CTRL_PROMPT_EDIT: isize = 2001;
    const CTRL_KEY_EDIT: isize = 2002;
    const CTRL_KEY_SAVE: isize = 2003;
    const CTRL_KEY_CANCEL: isize = 2004;

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    enum HitZone {
        Drag,
        Dictate,
        Mic,
        Text,
        Menu,
        Call,
    }

    /// What the background update tasks report back to the UI thread.
    enum UpdateEvent {
        Found(update::Release),
        UpToDate,
        NotReplaceable(update::Release),
        Ready(Prepared),
        Failed(String),
    }

    #[derive(Default)]
    struct UpdateState {
        available: Option<update::Release>,
        working: bool,
        /// Downloaded and checked; installed once no call or dictation is running.
        ready: Option<Prepared>,
        events: Arc<Mutex<Vec<UpdateEvent>>>,
        /// Handed to `main` when the app quits to update.
        on_exit: Arc<Mutex<Option<Prepared>>>,
        next_check: Option<Instant>,
        start_now_at: Option<Instant>,
        confirm_at: Option<Instant>,
    }

    #[derive(Default)]
    struct LoginState {
        /// The page of the sign-in under way, and the task that waits for its answer.
        waiting: Option<(String, tokio::task::AbortHandle)>,
        result: Arc<Mutex<Option<login::Outcome>>>,
        connect_after: bool,
    }

    struct CapsuleState {
        rt: tokio::runtime::Runtime,
        overlay: OverlayController,
        input_engine: Arc<WindowsInputEngine>,
        sequencer: CommandSequencer,
        hwnd: HWND,
        drawer_hwnd: HWND,
        prompt_edit_hwnd: HWND,
        keycard_hwnd: HWND,
        key_edit_hwnd: HWND,
        dark_brush: HBRUSH,
        ui_font: HFONT,
        connect_after_key_save: bool,

        dpi_scale: f32,
        px_w: i32,
        px_h: i32,
        win_x: i32,
        win_y: i32,

        mem_dc: HDC,
        dib: HBITMAP,
        old_obj: HGDIOBJ,
        dib_bits: *mut u8,
        d2d_rt: ID2D1DCRenderTarget,
        round_stroke: ID2D1StrokeStyle,
        text_fmt: IDWriteTextFormat,

        // Session & UI state
        session: Option<RealtimeSessionHandle>,
        pending_events: Arc<Mutex<Vec<TransportEvent>>>,
        dictation: DictationController,
        pending_dictation_events: Arc<Mutex<Vec<DictationEvent>>>,
        dictation_start: Option<Instant>,
        dictation_finishing: bool,
        is_connected: bool,
        is_connecting: bool,
        connecting_label: String,
        mic_muted: Arc<AtomicBool>,
        session_mode: config::SessionMode,
        voice: String,
        allow_input: bool,
        guard_high_risk: bool,
        active_session_id: String,
        last_total_billed_sec: u64,
        session_start: Option<Instant>,
        toast_text: Option<String>,
        toast_color: OverlayColor,
        toast_until: Option<Instant>,
        last_esc_at: Option<Instant>,
        last_courtesy_toast_at: Option<Instant>,
        drawer_visible: bool,
        update: UpdateState,
        login: LoginState,

        // Pointer drag / hover
        hover_zone: HitZone,
        dragging: bool,
        drag_cursor_start: POINT,
        drag_win_start: POINT,
    }

    impl CapsuleState {
        fn hit_test_dip(&self, x_dip: f32, y_dip: f32) -> HitZone {
            if (7.0..=37.0).contains(&y_dip) {
                if (104.0..=134.0).contains(&x_dip) {
                    return HitZone::Dictate;
                }
                if (138.0..=168.0).contains(&x_dip) {
                    return HitZone::Mic;
                }
                if (172.0..=202.0).contains(&x_dip) {
                    return HitZone::Text;
                }
                if (206.0..=236.0).contains(&x_dip) {
                    return HitZone::Menu;
                }
                if (240.0..=294.0).contains(&x_dip) {
                    return HitZone::Call;
                }
            }
            HitZone::Drag
        }

        fn show_toast(&mut self, text: &str, color: OverlayColor, dur_ms: u64) {
            self.toast_text = Some(text.to_string());
            self.toast_color = color;
            self.toast_until = Some(Instant::now() + Duration::from_millis(dur_ms));
            self.render();
        }

        fn current_status_display(&mut self) -> (String, OverlayColor, bool) {
            let now = Instant::now();
            if let Some(until) = self.toast_until {
                if now < until {
                    let txt = self.toast_text.clone().unwrap_or_else(|| "HeyDive".to_string());
                    return (txt, self.toast_color, false);
                } else {
                    self.toast_until = None;
                    self.toast_text = None;
                }
            }

            if self.dictation.is_recording() {
                let elapsed = self
                    .dictation_start
                    .map(|s| s.elapsed().as_secs())
                    .unwrap_or(0);
                let label = format!("听写 {:02}:{:02}", elapsed / 60, elapsed % 60);
                (label, OverlayColor::rgba(0.98, 0.36, 0.30, 1.0), true)
            } else if self.dictation_finishing {
                ("识别中…".to_string(), OverlayColor::rgba(0.98, 0.72, 0.22, 1.0), true)
            } else if self.is_connected {
                let elapsed = self
                    .session_start
                    .map(|s| s.elapsed().as_secs())
                    .unwrap_or(0);
                let label = format!("{:02}:{:02}", elapsed / 60, elapsed % 60);
                (label, OverlayColor::rgba(0.20, 0.88, 0.54, 1.0), true)
            } else if self.is_connecting {
                let label = if self.connecting_label.is_empty() {
                    "连接中…".to_string()
                } else {
                    self.connecting_label.clone()
                };
                (label, OverlayColor::rgba(0.98, 0.72, 0.22, 1.0), true)
            } else {
                (
                    if self.session_mode == config::SessionMode::Voice {
                        "HeyDive · 语音".to_string()
                    } else {
                        "HeyDive".to_string()
                    },
                    OverlayColor::rgba(1.0, 1.0, 1.0, 0.48),
                    false,
                )
            }
        }

        fn render(&mut self) {
            let (status_text, dot_color, breathing) = self.current_status_display();
            let muted = self.mic_muted.load(Ordering::Relaxed);
            let active = self.is_connected || self.is_connecting;
            let s = self.dpi_scale;

            let dot_alpha = if breathing {
                let secs = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_secs_f64())
                    .unwrap_or(0.0);
                let wave = (0.5 + 0.5 * (secs * 2.6).sin()) as f32;
                0.48 + 0.52 * wave
            } else {
                dot_color.a
            };

            unsafe {
                let byte_len = (self.px_w * self.px_h * 4) as usize;
                std::ptr::write_bytes(self.dib_bits, 0, byte_len);

                let rc = RECT {
                    left: 0,
                    top: 0,
                    right: self.px_w,
                    bottom: self.px_h,
                };
                if self.d2d_rt.BindDC(self.mem_dc, &rc).is_ok() {
                    self.d2d_rt.BeginDraw();
                    self.d2d_rt.Clear(Some(&D2D1_COLOR_F {
                        r: 0.0,
                        g: 0.0,
                        b: 0.0,
                        a: 0.0,
                    }));

                    let w = PILL_W_DIP * s;
                    let h = PILL_H_DIP * s;
                    let radius = 22.0 * s;

                    // 1. Obsidian frosted glass stadium pill (premultiplied alpha, ZERO corner bleed)
                    let pill_rr = D2D1_ROUNDED_RECT {
                        rect: D2D_RECT_F {
                            left: 0.5 * s,
                            top: 0.5 * s,
                            right: w - 0.5 * s,
                            bottom: h - 0.5 * s,
                        },
                        radiusX: radius - 0.5 * s,
                        radiusY: radius - 0.5 * s,
                    };
                    if let Ok(bg) = self.d2d_rt.CreateSolidColorBrush(
                        &D2D1_COLOR_F {
                            r: 18.0 / 255.0,
                            g: 20.0 / 255.0,
                            b: 26.0 / 255.0,
                            a: 0.84,
                        },
                        None,
                    ) {
                        self.d2d_rt.FillRoundedRectangle(&pill_rr, &bg);
                    }
                    // Anti-aliased 1px specular border
                    if let Ok(border) = self.d2d_rt.CreateSolidColorBrush(
                        &D2D1_COLOR_F {
                            r: 1.0,
                            g: 1.0,
                            b: 1.0,
                            a: 0.16,
                        },
                        None,
                    ) {
                        self.d2d_rt
                            .DrawRoundedRectangle(&pill_rr, &border, 1.0 * s, None);
                    }

                    // 2. Left status breathing dot
                    let dot_cx = 18.0 * s;
                    let dot_cy = 22.0 * s;
                    if breathing {
                        if let Ok(glow) = self.d2d_rt.CreateSolidColorBrush(
                            &D2D1_COLOR_F {
                                r: dot_color.r,
                                g: dot_color.g,
                                b: dot_color.b,
                                a: 0.28 * dot_alpha,
                            },
                            None,
                        ) {
                            self.d2d_rt.FillEllipse(
                                &D2D1_ELLIPSE {
                                    point: D2D_POINT_2F { x: dot_cx, y: dot_cy },
                                    radiusX: 7.0 * s,
                                    radiusY: 7.0 * s,
                                },
                                &glow,
                            );
                        }
                    }
                    if let Ok(dot_b) = self.d2d_rt.CreateSolidColorBrush(
                        &D2D1_COLOR_F {
                            r: dot_color.r,
                            g: dot_color.g,
                            b: dot_color.b,
                            a: dot_alpha,
                        },
                        None,
                    ) {
                        self.d2d_rt.FillEllipse(
                            &D2D1_ELLIPSE {
                                point: D2D_POINT_2F { x: dot_cx, y: dot_cy },
                                radiusX: 4.0 * s,
                                radiusY: 4.0 * s,
                            },
                            &dot_b,
                        );
                    }

                    // 3. Status label / monotonic stopwatch
                    if let Ok(txt_b) = self.d2d_rt.CreateSolidColorBrush(
                        &D2D1_COLOR_F {
                            r: 1.0,
                            g: 1.0,
                            b: 1.0,
                            a: 0.94,
                        },
                        None,
                    ) {
                        let wtxt = to_wide(&status_text);
                        let rect = D2D_RECT_F {
                            left: 28.0 * s,
                            top: 4.0 * s,
                            right: 100.0 * s,
                            bottom: 40.0 * s,
                        };
                        self.d2d_rt.DrawText(
                            &wtxt[..wtxt.len() - 1],
                            &self.text_fmt,
                            &rect,
                            &txt_b,
                            Default::default(),
                            windows::Win32::Graphics::DirectWrite::DWRITE_MEASURING_MODE_NATURAL,
                        );
                    }

                    // 4. Global Voice Dictation button (x=104..134, y=7..37, hotkey Alt+D)
                    let dictating = self.dictation.is_recording();
                    let dictate_bg = if dictating {
                        D2D1_COLOR_F {
                            r: 0.98,
                            g: 0.34,
                            b: 0.28,
                            a: if self.hover_zone == HitZone::Dictate { 0.96 } else { 0.84 },
                        }
                    } else if self.dictation_finishing {
                        D2D1_COLOR_F {
                            r: 0.98,
                            g: 0.70,
                            b: 0.20,
                            a: 0.35,
                        }
                    } else {
                        D2D1_COLOR_F {
                            r: 1.0,
                            g: 1.0,
                            b: 1.0,
                            a: if self.hover_zone == HitZone::Dictate { 0.24 } else { 0.13 },
                        }
                    };
                    self.draw_circle_btn(119.0 * s, 22.0 * s, 15.0 * s, dictate_bg);
                    self.draw_dictate_icon(
                        119.0 * s,
                        22.0 * s,
                        s,
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 0.98 },
                        dictating,
                    );

                    // 5. Mic mute circle button (x=138..168, y=7..37)
                    let mic_bg = if muted {
                        D2D1_COLOR_F {
                            r: 0.96,
                            g: 0.26,
                            b: 0.24,
                            a: if self.hover_zone == HitZone::Mic { 0.42 } else { 0.30 },
                        }
                    } else {
                        D2D1_COLOR_F {
                            r: 1.0,
                            g: 1.0,
                            b: 1.0,
                            a: if self.hover_zone == HitZone::Mic { 0.22 } else { 0.11 },
                        }
                    };
                    self.draw_circle_btn(153.0 * s, 22.0 * s, 15.0 * s, mic_bg);
                    let mic_fg = if muted {
                        D2D1_COLOR_F { r: 1.0, g: 0.46, b: 0.44, a: 1.0 }
                    } else {
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 0.95 }
                    };
                    self.draw_mic_icon(153.0 * s, 22.0 * s, s, mic_fg, muted);

                    // 6. Text prompt drawer button (x=172..202, y=7..37)
                    let txt_btn_alpha = if self.drawer_visible {
                        0.28
                    } else if self.hover_zone == HitZone::Text {
                        0.22
                    } else {
                        0.11
                    };
                    self.draw_circle_btn(
                        187.0 * s,
                        22.0 * s,
                        15.0 * s,
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: txt_btn_alpha },
                    );
                    self.draw_chat_icon(
                        187.0 * s,
                        22.0 * s,
                        s,
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 0.95 },
                    );

                    // 7. Overflow menu button `⋯` (x=206..236, y=7..37)
                    let menu_alpha = if self.hover_zone == HitZone::Menu { 0.22 } else { 0.11 };
                    self.draw_circle_btn(
                        221.0 * s,
                        22.0 * s,
                        15.0 * s,
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: menu_alpha },
                    );
                    self.draw_ellipsis_icon(
                        221.0 * s,
                        22.0 * s,
                        s,
                        D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 0.95 },
                    );

                    // 8. Primary Call / Hangup pill button (x=240..294, y=7..37)
                    let call_bg = if active {
                        D2D1_COLOR_F {
                            r: 0.94,
                            g: 0.24,
                            b: 0.22,
                            a: if self.hover_zone == HitZone::Call { 1.0 } else { 0.93 },
                        }
                    } else {
                        D2D1_COLOR_F {
                            r: 0.15,
                            g: 0.78,
                            b: 0.44,
                            a: if self.hover_zone == HitZone::Call { 1.0 } else { 0.93 },
                        }
                    };
                    let call_rr = D2D1_ROUNDED_RECT {
                        rect: D2D_RECT_F {
                            left: 240.0 * s,
                            top: 7.0 * s,
                            right: 294.0 * s,
                            bottom: 37.0 * s,
                        },
                        radiusX: 15.0 * s,
                        radiusY: 15.0 * s,
                    };
                    if let Ok(cb) = self.d2d_rt.CreateSolidColorBrush(&call_bg, None) {
                        self.d2d_rt.FillRoundedRectangle(&call_rr, &cb);
                    }
                    if active {
                        self.draw_hangup_icon(267.0 * s, 22.0 * s, s);
                    } else {
                        self.draw_waveform_icon(267.0 * s, 22.0 * s, s);
                    }

                    let _ = self.d2d_rt.EndDraw(None, None);
                }

                let dst_pt = POINT {
                    x: self.win_x,
                    y: self.win_y,
                };
                let src_pt = POINT { x: 0, y: 0 };
                let sz = SIZE {
                    cx: self.px_w,
                    cy: self.px_h,
                };
                let blend = BLENDFUNCTION {
                    BlendOp: AC_SRC_OVER as u8,
                    BlendFlags: 0,
                    SourceConstantAlpha: 255,
                    AlphaFormat: AC_SRC_ALPHA as u8,
                };
                let _ = UpdateLayeredWindow(
                    self.hwnd,
                    HDC::default(),
                    Some(&dst_pt),
                    Some(&sz),
                    self.mem_dc,
                    Some(&src_pt),
                    COLORREF(0),
                    Some(&blend),
                    ULW_ALPHA,
                );
            }
        }

        unsafe fn draw_circle_btn(&self, cx: f32, cy: f32, r: f32, color: D2D1_COLOR_F) {
            if let Ok(b) = self.d2d_rt.CreateSolidColorBrush(&color, None) {
                self.d2d_rt.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: D2D_POINT_2F { x: cx, y: cy },
                        radiusX: r,
                        radiusY: r,
                    },
                    &b,
                );
            }
        }

        unsafe fn draw_dictate_icon(
            &self,
            cx: f32,
            cy: f32,
            s: f32,
            color: D2D1_COLOR_F,
            recording: bool,
        ) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(&color, None) else { return };
            if recording {
                // Rounded stop square when dictation is active
                let sq = D2D1_ROUNDED_RECT {
                    rect: D2D_RECT_F {
                        left: cx - 4.4 * s,
                        top: cy - 4.4 * s,
                        right: cx + 4.4 * s,
                        bottom: cy + 4.4 * s,
                    },
                    radiusX: 1.8 * s,
                    radiusY: 1.8 * s,
                };
                self.d2d_rt.FillRoundedRectangle(&sq, &b);
            } else {
                // 3-bar dictation voice wave + underline cursor
                let bars: [(f32, f32); 3] = [(-4.2, 2.8), (0.0, 5.4), (4.2, 3.2)];
                for (dx, half_h) in bars {
                    self.d2d_rt.DrawLine(
                        D2D_POINT_2F {
                            x: cx + dx * s,
                            y: cy - 1.2 * s - half_h * s,
                        },
                        D2D_POINT_2F {
                            x: cx + dx * s,
                            y: cy - 1.2 * s + half_h * s,
                        },
                        &b,
                        1.8 * s,
                        &self.round_stroke,
                    );
                }
                self.d2d_rt.DrawLine(
                    D2D_POINT_2F {
                        x: cx - 5.2 * s,
                        y: cy + 6.0 * s,
                    },
                    D2D_POINT_2F {
                        x: cx + 5.2 * s,
                        y: cy + 6.0 * s,
                    },
                    &b,
                    1.4 * s,
                    &self.round_stroke,
                );
            }
        }

        unsafe fn draw_mic_icon(&self, cx: f32, cy: f32, s: f32, color: D2D1_COLOR_F, muted: bool) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(&color, None) else { return };
            // Capsule body
            let body = D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: cx - 2.6 * s,
                    top: cy - 6.5 * s,
                    right: cx + 2.6 * s,
                    bottom: cy + 1.2 * s,
                },
                radiusX: 2.6 * s,
                radiusY: 2.6 * s,
            };
            self.d2d_rt.FillRoundedRectangle(&body, &b);
            // U-cradle & stand
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 4.8 * s, y: cy - 0.5 * s },
                D2D_POINT_2F { x: cx - 4.8 * s, y: cy + 2.0 * s },
                &b,
                1.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx + 4.8 * s, y: cy - 0.5 * s },
                D2D_POINT_2F { x: cx + 4.8 * s, y: cy + 2.0 * s },
                &b,
                1.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 4.6 * s, y: cy + 2.5 * s },
                D2D_POINT_2F { x: cx + 4.6 * s, y: cy + 2.5 * s },
                &b,
                1.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx, y: cy + 2.8 * s },
                D2D_POINT_2F { x: cx, y: cy + 6.2 * s },
                &b,
                1.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 2.8 * s, y: cy + 6.2 * s },
                D2D_POINT_2F { x: cx + 2.8 * s, y: cy + 6.2 * s },
                &b,
                1.4 * s,
                &self.round_stroke,
            );
            if muted {
                self.d2d_rt.DrawLine(
                    D2D_POINT_2F { x: cx - 6.2 * s, y: cy - 6.2 * s },
                    D2D_POINT_2F { x: cx + 6.2 * s, y: cy + 6.2 * s },
                    &b,
                    1.8 * s,
                    &self.round_stroke,
                );
            }
        }

        unsafe fn draw_chat_icon(&self, cx: f32, cy: f32, s: f32, color: D2D1_COLOR_F) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(&color, None) else { return };
            let rr = D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: cx - 6.5 * s,
                    top: cy - 5.2 * s,
                    right: cx + 6.5 * s,
                    bottom: cy + 3.8 * s,
                },
                radiusX: 3.0 * s,
                radiusY: 3.0 * s,
            };
            self.d2d_rt.DrawRoundedRectangle(&rr, &b, 1.45 * s, &self.round_stroke);
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 3.2 * s, y: cy - 1.5 * s },
                D2D_POINT_2F { x: cx + 3.2 * s, y: cy - 1.5 * s },
                &b,
                1.3 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 3.2 * s, y: cy + 1.0 * s },
                D2D_POINT_2F { x: cx + 1.5 * s, y: cy + 1.0 * s },
                &b,
                1.3 * s,
                &self.round_stroke,
            );
        }

        unsafe fn draw_ellipsis_icon(&self, cx: f32, cy: f32, s: f32, color: D2D1_COLOR_F) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(&color, None) else { return };
            for dx in [-4.5f32, 0.0, 4.5] {
                self.d2d_rt.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: D2D_POINT_2F {
                            x: cx + dx * s,
                            y: cy,
                        },
                        radiusX: 1.45 * s,
                        radiusY: 1.45 * s,
                    },
                    &b,
                );
            }
        }

        unsafe fn draw_waveform_icon(&self, cx: f32, cy: f32, s: f32) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 1.0 },
                None,
            ) else {
                return;
            };
            let bars: [(f32, f32); 5] = [(-7.0, 3.2), (-3.5, 6.2), (0.0, 8.2), (3.5, 5.4), (7.0, 3.0)];
            for (dx, half_h) in bars {
                self.d2d_rt.DrawLine(
                    D2D_POINT_2F {
                        x: cx + dx * s,
                        y: cy - half_h * s,
                    },
                    D2D_POINT_2F {
                        x: cx + dx * s,
                        y: cy + half_h * s,
                    },
                    &b,
                    2.0 * s,
                    &self.round_stroke,
                );
            }
        }

        unsafe fn draw_hangup_icon(&self, cx: f32, cy: f32, s: f32) {
            let Ok(b) = self.d2d_rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 1.0 },
                None,
            ) else {
                return;
            };
            // Stylized phone-down bar
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 7.5 * s, y: cy + 1.5 * s },
                D2D_POINT_2F { x: cx - 3.5 * s, y: cy - 2.0 * s },
                &b,
                2.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx - 3.5 * s, y: cy - 2.0 * s },
                D2D_POINT_2F { x: cx + 3.5 * s, y: cy - 2.0 * s },
                &b,
                2.4 * s,
                &self.round_stroke,
            );
            self.d2d_rt.DrawLine(
                D2D_POINT_2F { x: cx + 3.5 * s, y: cy - 2.0 * s },
                D2D_POINT_2F { x: cx + 7.5 * s, y: cy + 1.5 * s },
                &b,
                2.4 * s,
                &self.round_stroke,
            );
        }

        fn toggle_dictation(&mut self) {
            if self.dictation.is_recording() {
                let api_key = config::load_api_key();
                let cfg = config::load_config();
                let fallbacks = config::fallback_endpoints(&cfg.endpoint);
                let cb = self.make_dictation_callback();
                self.dictation_start = None;
                self.dictation_finishing = true;
                self.dictation.stop(self.rt.handle(), fallbacks, api_key, cb);
                self.render();
                return;
            }

            if self.is_connected || self.is_connecting {
                self.show_toast("请先挂断通话", OverlayColor::rgba(0.98, 0.72, 0.22, 1.0), 1800);
                return;
            }

            let api_key = config::load_api_key();
            if api_key.is_empty() {
                self.start_login(false);
                return;
            }

            let cfg = config::load_config();
            let fallbacks = config::fallback_endpoints(&cfg.endpoint);
            let cb = self.make_dictation_callback();
            match self.dictation.start(self.rt.handle().clone(), fallbacks, api_key, cb) {
                Ok(()) => {
                    self.dictation_start = Some(Instant::now());
                    self.dictation_finishing = false;
                    self.toast_until = None;
                    self.render();
                }
                Err(e) => {
                    logger::warn("dictation.start_failed", &[("error", &e)]);
                    self.show_toast("无法录音", OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 1800);
                }
            }
        }

        fn make_dictation_callback(&self) -> Arc<dyn Fn(DictationEvent) + Send + Sync> {
            let queue = Arc::clone(&self.pending_dictation_events);
            let hwnd_val = self.hwnd.0 as isize;
            Arc::new(move |ev| {
                if let Ok(mut q) = queue.lock() {
                    q.push(ev);
                }
                unsafe {
                    let _ = PostMessageW(
                        HWND(hwnd_val as *mut _),
                        WM_DICTATION_EVENT,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
            })
        }

        fn drain_dictation_events(&mut self) {
            let events: Vec<DictationEvent> = {
                let Ok(mut q) = self.pending_dictation_events.lock() else { return };
                std::mem::take(&mut *q)
            };
            for ev in events {
                match ev {
                    DictationEvent::Started => {
                        self.render();
                    }
                    DictationEvent::ChunkCommitted { chars: _ } => {
                        if !self.dictation.is_recording() {
                            self.show_toast(
                                "已上屏",
                                OverlayColor::rgba(0.20, 0.88, 0.54, 1.0),
                                1200,
                            );
                        }
                    }
                    DictationEvent::WindowChangedSkipped => {
                        self.show_toast(
                            "已切窗·跳过",
                            OverlayColor::rgba(0.98, 0.72, 0.22, 1.0),
                            2200,
                        );
                    }
                    DictationEvent::Error(msg) => {
                        let short = if msg.contains("401") {
                            "密钥无效"
                        } else if msg.contains("402") {
                            "余额不足"
                        } else if msg.contains("403") {
                            "无权访问"
                        } else {
                            "识别异常"
                        };
                        self.show_toast(short, OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 2000);
                    }
                    DictationEvent::Finished => {
                        self.dictation_finishing = false;
                        self.render();
                    }
                }
            }
        }

        fn toggle_mic_mute(&mut self) {
            let new_val = !self.mic_muted.load(Ordering::Relaxed);
            self.mic_muted.store(new_val, Ordering::Relaxed);
            logger::info(
                "audio.mic_mute_toggled",
                &[("muted", if new_val { "true" } else { "false" })],
            );
            if new_val {
                self.show_toast("已静音", OverlayColor::rgba(0.96, 0.35, 0.32, 1.0), 1200);
            } else {
                self.show_toast("麦克风开", OverlayColor::rgba(0.20, 0.88, 0.54, 1.0), 1200);
            }
        }

        fn toggle_prompt_drawer(&mut self) {
            if self.drawer_visible {
                self.hide_prompt_drawer();
            } else {
                self.reposition_prompt_drawer();
                self.drawer_visible = true;
                unsafe {
                    let _ = ShowWindow(self.drawer_hwnd, SW_SHOW);
                    let _ = SetForegroundWindow(self.drawer_hwnd);
                    let _ = SetFocus(self.prompt_edit_hwnd);
                }
                self.render();
            }
        }

        fn hide_prompt_drawer(&mut self) {
            self.drawer_visible = false;
            unsafe {
                let _ = ShowWindow(self.drawer_hwnd, SW_HIDE);
            }
            self.render();
        }

        fn reposition_prompt_drawer(&self) {
            let dw = (DRAWER_W_DIP as f32 * self.dpi_scale).round() as i32;
            let dh = (DRAWER_H_DIP as f32 * self.dpi_scale).round() as i32;
            let nx = self.win_x + (self.px_w - dw) / 2;
            let ny = self.win_y + self.px_h + (8.0 * self.dpi_scale).round() as i32;
            unsafe {
                let _ = SetWindowPos(
                    self.drawer_hwnd,
                    HWND_TOPMOST,
                    nx,
                    ny,
                    dw,
                    dh,
                    SWP_NOACTIVATE,
                );
            }
        }

        fn submit_prompt_drawer(&mut self) {
            let text = read_edit_text(self.prompt_edit_hwnd);
            let trimmed = text.trim().to_string();
            unsafe {
                let _ = SetWindowTextW(self.prompt_edit_hwnd, w!(""));
            }
            self.hide_prompt_drawer();
            if trimmed.is_empty() {
                return;
            }
            if let Some(ref sess) = self.session {
                if self.is_connected {
                    logger::info("input.text_sent", &[("chars", &trimmed.chars().count().to_string())]);
                    sess.send_text(trimmed);
                    return;
                }
            }
            self.show_toast("请先连接", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 1400);
        }

        /// Opens the sign-in page. While one is waiting for an answer, opens that same page again.
        fn start_login(&mut self, connect_after: bool) {
            let blue = OverlayColor::rgba(0.35, 0.82, 0.98, 1.0);
            let red = OverlayColor::rgba(0.96, 0.28, 0.26, 1.0);
            if self.login.waiting.is_none() {
                let site = config::load_config().site;
                let device = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows".to_string());
                match self.rt.block_on(BrowserLogin::new(&site, &device)) {
                    Ok(login) => {
                        let url = login.url.clone();
                        let result = Arc::clone(&self.login.result);
                        let task = self.rt.spawn(async move {
                            let outcome = login.wait().await;
                            if let Ok(mut slot) = result.lock() {
                                *slot = Some(outcome);
                            }
                        });
                        self.login.waiting = Some((url, task.abort_handle()));
                    }
                    Err(error) => {
                        logger::error("login.listen_failed", &[("error", &error)]);
                        self.show_toast("登录失败，请重试", red, 2400);
                        return;
                    }
                }
            }
            self.login.connect_after = connect_after;
            if self.login.waiting.as_ref().is_some_and(|(url, _)| !open_in_browser(url)) {
                logger::error("login.browser_failed", &[]);
                self.show_toast("浏览器没打开，请手动填写 Key", red, 4000);
                return;
            }
            logger::info("login.browser_opened", &[]);
            self.show_toast("请在浏览器里确认", blue, 6000);
        }

        fn stop_login(&mut self) {
            if let Some((_, task)) = self.login.waiting.take() {
                task.abort();
            }
            if let Ok(mut slot) = self.login.result.lock() {
                *slot = None;
            }
        }

        fn poll_login(&mut self) {
            let outcome = self.login.result.lock().ok().and_then(|mut slot| slot.take());
            let Some(outcome) = outcome else { return };
            self.login.waiting = None;
            let red = OverlayColor::rgba(0.96, 0.28, 0.26, 1.0);
            match outcome {
                login::Outcome::Success(key) => {
                    if let Err(e) = config::save_signed_in_key(&key) {
                        logger::error("config.save_failed", &[("error", &e.to_string())]);
                        self.show_toast("保存失败", red, 1800);
                        return;
                    }
                    logger::info("login.succeeded", &[]);
                    self.hide_key_card();
                    self.show_toast("已登录", OverlayColor::rgba(0.20, 0.88, 0.54, 1.0), 2000);
                    if self.login.connect_after {
                        self.start_live_session();
                    }
                }
                login::Outcome::Cancelled => {
                    logger::info("login.cancelled", &[]);
                    self.show_toast("已取消登录", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 1800);
                }
                login::Outcome::Failed(message) => {
                    logger::error("login.failed", &[("message", &message)]);
                    self.show_toast(login::short_reason(&message), red, 4000);
                }
            }
        }

        fn show_key_card(&mut self, connect_after: bool) {
            self.connect_after_key_save = connect_after;
            let kw = (KEYCARD_W_DIP as f32 * self.dpi_scale).round() as i32;
            let kh = (KEYCARD_H_DIP as f32 * self.dpi_scale).round() as i32;
            let nx = self.win_x + (self.px_w - kw) / 2;
            let ny = self.win_y + self.px_h + (10.0 * self.dpi_scale).round() as i32;
            unsafe {
                let _ = SetWindowTextW(self.key_edit_hwnd, w!(""));
                let _ = SetWindowPos(self.keycard_hwnd, HWND_TOPMOST, nx, ny, kw, kh, Default::default());
                let _ = ShowWindow(self.keycard_hwnd, SW_SHOW);
                let _ = SetForegroundWindow(self.keycard_hwnd);
                let _ = SetFocus(self.key_edit_hwnd);
            }
        }

        fn hide_key_card(&mut self) {
            unsafe {
                let _ = SetWindowTextW(self.key_edit_hwnd, w!(""));
                let _ = ShowWindow(self.keycard_hwnd, SW_HIDE);
            }
        }

        fn save_key_from_card(&mut self) {
            let raw = read_edit_text(self.key_edit_hwnd);
            let clean = config::normalize_key(&raw);
            self.hide_key_card();
            if clean.is_empty() {
                self.show_toast("密钥为空", OverlayColor::rgba(0.98, 0.45, 0.35, 1.0), 1500);
                return;
            }
            if let Err(e) = config::save_credentials(None, &clean) {
                logger::error("config.save_failed", &[("error", &e.to_string())]);
                self.show_toast("保存失败", OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 1800);
                return;
            }
            self.stop_login();
            logger::info("config.credential_saved", &[]);
            self.show_toast("已保存密钥", OverlayColor::rgba(0.20, 0.88, 0.54, 1.0), 1200);
            if self.connect_after_key_save {
                self.connect_after_key_save = false;
                self.start_live_session();
            }
        }

        fn show_overflow_menu(&mut self) {
            unsafe {
                let Ok(menu) = CreatePopupMenu() else { return };
                let _ = AppendMenuW(
                    menu,
                    MF_STRING
                        | if self.dictation.is_recording() {
                            MF_CHECKED
                        } else {
                            MF_UNCHECKED
                        },
                    MENU_TOGGLE_DICTATE,
                    if self.dictation.is_recording() {
                        w!("停止全局语音输入 (Alt+D)")
                    } else {
                        w!("全局语音输入 (Alt+D)")
                    },
                );
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                let _ = AppendMenuW(
                    menu,
                    MF_STRING
                        | if self.session_mode == config::SessionMode::Screen {
                            MF_CHECKED
                        } else {
                            MF_UNCHECKED
                        },
                    MENU_MODE_SCREEN,
                    w!("模式：看屏协作"),
                );
                let _ = AppendMenuW(
                    menu,
                    MF_STRING
                        | if self.session_mode == config::SessionMode::Voice {
                            MF_CHECKED
                        } else {
                            MF_UNCHECKED
                        },
                    MENU_MODE_VOICE,
                    w!("模式：纯语音对话（免录屏）"),
                );
                if let Ok(voice_menu) = CreatePopupMenu() {
                    for (idx, v) in config::CURATED_VOICES.iter().enumerate() {
                        let label = to_wide(&format!("{} — {}", v.name, v.desc));
                        let flag = MF_STRING
                            | if self.voice.eq_ignore_ascii_case(v.id) {
                                MF_CHECKED
                            } else {
                                MF_UNCHECKED
                            };
                        let _ = AppendMenuW(
                            voice_menu,
                            flag,
                            MENU_VOICE_BASE + idx,
                            PCWSTR(label.as_ptr()),
                        );
                    }
                    let _ = AppendMenuW(
                        menu,
                        MF_POPUP,
                        voice_menu.0 as usize,
                        w!("音色选择"),
                    );
                }
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                let _ = AppendMenuW(
                    menu,
                    MF_STRING | if self.allow_input { MF_CHECKED } else { MF_UNCHECKED },
                    MENU_ALLOW_INPUT,
                    w!("允许键鼠协同操作"),
                );
                let _ = AppendMenuW(
                    menu,
                    MF_STRING | if self.guard_high_risk { MF_CHECKED } else { MF_UNCHECKED },
                    MENU_GUARD_HIGH_RISK,
                    w!("终端与密码框安全护栏"),
                );
                let _ = AppendMenuW(menu, MF_STRING, MENU_CLEAR_CANVAS, w!("清空屏幕画板标注"));
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                let _ = AppendMenuW(menu, MF_STRING, MENU_OPEN_LOGS, w!("查看脱敏日志"));
                let _ = AppendMenuW(menu, MF_STRING, MENU_LOGIN, w!("用浏览器登录…"));
                let _ = AppendMenuW(menu, MF_STRING, MENU_CONFIG_KEY, w!("手动填写 API Key…"));
                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                if self.is_connected || self.is_connecting {
                    let _ = AppendMenuW(
                        menu,
                        MF_STRING,
                        MENU_STOP_SESSION,
                        w!("结束当前会话 (Ctrl+Shift+.)"),
                    );
                }
                let update_label = to_wide(&self.update_label());
                let _ = AppendMenuW(menu, MF_STRING, MENU_UPDATE, PCWSTR(update_label.as_ptr()));
                let _ = AppendMenuW(menu, MF_STRING, MENU_ABOUT, w!("关于 HeyDive…"));
                let _ = AppendMenuW(menu, MF_STRING, MENU_QUIT, w!("退出 HeyDive"));

                let mut pt = POINT::default();
                let _ = GetCursorPos(&mut pt);
                let _ = SetForegroundWindow(self.hwnd);
                let cmd = TrackPopupMenu(
                    menu,
                    TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RETURNCMD,
                    pt.x,
                    pt.y + (8.0 * self.dpi_scale) as i32,
                    0,
                    self.hwnd,
                    None,
                );
                let _ = DestroyMenu(menu);

                let cmd_id = cmd.0 as usize;
                if cmd_id >= MENU_VOICE_BASE
                    && cmd_id < MENU_VOICE_BASE + config::CURATED_VOICES.len()
                {
                    let opt = &config::CURATED_VOICES[cmd_id - MENU_VOICE_BASE];
                    self.voice = opt.id.to_string();
                    let _ = config::save_voice(opt.id);
                    logger::info("config.voice_changed", &[("voice", opt.id)]);
                    let msg = if self.is_connected || self.is_connecting {
                        format!("音色 {}·下轮生效", opt.name)
                    } else {
                        format!("音色：{}", opt.name)
                    };
                    self.show_toast(&msg, OverlayColor::rgba(0.25, 0.76, 0.98, 1.0), 1600);
                } else {
                    match cmd_id {
                        MENU_TOGGLE_DICTATE => {
                            self.toggle_dictation();
                        }
                        MENU_MODE_SCREEN | MENU_MODE_VOICE => {
                        let next_mode = if cmd.0 as usize == MENU_MODE_VOICE {
                            config::SessionMode::Voice
                        } else {
                            config::SessionMode::Screen
                        };
                        if self.session_mode != next_mode {
                            if self.is_connected || self.is_connecting {
                                self.emergency_stop("mode_switch");
                            }
                            self.session_mode = next_mode;
                            let _ = config::save_mode(next_mode);
                            let label = if next_mode == config::SessionMode::Voice {
                                "已切至纯语音"
                            } else {
                                "已切至看屏"
                            };
                            self.show_toast(label, OverlayColor::rgba(0.25, 0.76, 0.98, 1.0), 1600);
                        }
                    }
                    MENU_ALLOW_INPUT => {
                        self.allow_input = !self.allow_input;
                        if !self.allow_input {
                            self.sequencer.cancel_where(|_, kind, _| {
                                !WindowsInputEngine::is_canvas_command_type(kind)
                            });
                        }
                        logger::info(
                            "policy.allow_input",
                            &[("enabled", if self.allow_input { "true" } else { "false" })],
                        );
                    }
                    MENU_GUARD_HIGH_RISK => {
                        self.guard_high_risk = !self.guard_high_risk;
                        self.input_engine.set_guard_high_risk(self.guard_high_risk);
                        logger::info(
                            "policy.guard_high_risk",
                            &[("enabled", if self.guard_high_risk { "true" } else { "false" })],
                        );
                    }
                    MENU_CLEAR_CANVAS => {
                        self.overlay.clear_all();
                    }
                    MENU_OPEN_LOGS => {
                        let log_path = logger::log_file_path();
                        if !log_path.exists() {
                            logger::info("logs.opened_by_user", &[]);
                        }
                        let _ = Command::new("notepad.exe").arg(&log_path).spawn();
                    }
                    MENU_LOGIN => self.start_login(false),
                    MENU_CONFIG_KEY => {
                        self.show_key_card(false);
                    }
                    MENU_STOP_SESSION => {
                        self.emergency_stop("menu_stop");
                    }
                    MENU_UPDATE => self.update_now(),
                    MENU_ABOUT => {
                        let res = MessageBoxW(
                            self.hwnd,
                            w!("HeyDive — 开源跨平台原生实时桌面协作客户端（AGPL-3.0）\n\nGitHub：https://github.com/heyroute-ai/heydive\n\n点击「确定」在浏览器打开开源仓库。"),
                            w!("关于 HeyDive"),
                            MB_OKCANCEL | MB_ICONINFORMATION,
                        );
                        if res == IDOK {
                            open_in_browser("https://github.com/heyroute-ai/heydive");
                        }
                    }
                        MENU_QUIT => {
                            self.stop_and_wait_for_hangup("quit");
                            PostQuitMessage(0);
                        }
                        _ => {}
                    }
                }
            }
        }

        fn start_updates(&mut self) {
            let now = Instant::now();
            let has = |flag: &str| std::env::args().any(|a| a == flag);
            if has("--updated") {
                self.update.confirm_at = Some(now + Duration::from_secs(2));
            } else if has("--update-failed") {
                self.show_toast("更新失败，已还原", OverlayColor::rgba(0.98, 0.45, 0.35, 1.0), 3000);
            }
            if has("--update-now") {
                self.update.start_now_at = Some(now + Duration::from_secs(1));
            } else if update::enabled() {
                self.update.next_check = Some(now + Duration::from_secs(5));
            }
        }

        fn is_busy(&self) -> bool {
            self.is_connected
                || self.is_connecting
                || self.dictation.is_recording()
                || self.dictation_finishing
        }

        fn update_label(&self) -> String {
            match &self.update {
                UpdateState { ready: Some(_), .. } => "结束后自动更新".into(),
                UpdateState { working: true, .. } => "正在更新…".into(),
                UpdateState { available: Some(r), .. } => format!("更新到 {}", r.version),
                _ => "检查更新".into(),
            }
        }

        /// Installs the known update, or looks for one first.
        fn update_now(&mut self) {
            if self.update.working || self.update.ready.is_some() {
                return;
            }
            if !update::enabled() {
                self.show_toast("此版本不支持更新", OverlayColor::rgba(0.98, 0.72, 0.22, 1.0), 2000);
                return;
            }
            self.update.working = true;
            self.show_toast("正在更新…", OverlayColor::rgba(0.25, 0.76, 0.98, 1.0), 30_000);
            let known = self.update.available.clone();
            let events = Arc::clone(&self.update.events);
            self.rt.spawn(async move {
                let found = match known {
                    Some(release) => Ok(Some(release)),
                    None => update::check().await,
                };
                let event = match found {
                    Ok(None) => UpdateEvent::UpToDate,
                    Ok(Some(release)) if !update::can_replace() => UpdateEvent::NotReplaceable(release),
                    Ok(Some(release)) => match update::prepare(&release).await {
                        Ok(prepared) => UpdateEvent::Ready(prepared),
                        Err(e) => UpdateEvent::Failed(e),
                    },
                    Err(e) => UpdateEvent::Failed(e),
                };
                if let Ok(mut q) = events.lock() {
                    q.push(event);
                }
            });
        }

        /// Called from the UI timer.
        fn poll_update(&mut self) {
            let now = Instant::now();
            let due = |at: &mut Option<Instant>| at.is_some_and(|t| now >= t) && at.take().is_some();
            if due(&mut self.update.confirm_at) {
                // Still responsive two seconds in: tell the old version that it can go.
                update::confirm_healthy();
                logger::info("update.installed", &[("version", config::VERSION)]);
                let text = format!("已更新到 {}", config::VERSION);
                self.show_toast(&text, OverlayColor::rgba(0.20, 0.88, 0.54, 1.0), 3000);
            }
            if due(&mut self.update.start_now_at) {
                self.update_now();
            }
            if due(&mut self.update.next_check) {
                self.update.next_check = Some(now + UPDATE_CHECK_INTERVAL);
                if self.update.available.is_none() && !self.update.working {
                    let events = Arc::clone(&self.update.events);
                    self.rt.spawn(async move {
                        if let (Ok(Some(release)), Ok(mut q)) = (update::check().await, events.lock()) {
                            q.push(UpdateEvent::Found(release));
                        }
                    });
                }
            }

            let events = self
                .update
                .events
                .lock()
                .map(|mut q| std::mem::take(&mut *q))
                .unwrap_or_default();
            for event in events {
                self.handle_update_event(event);
            }

            if !self.is_busy() {
                if let Some(prepared) = self.update.ready.take() {
                    if let Ok(mut slot) = self.update.on_exit.lock() {
                        *slot = Some(prepared);
                    }
                    unsafe {
                        let _ = PostMessageW(self.hwnd, WM_CLOSE, WPARAM(0), LPARAM(0));
                    }
                }
            }
        }

        fn handle_update_event(&mut self, event: UpdateEvent) {
            let blue = OverlayColor::rgba(0.25, 0.76, 0.98, 1.0);
            let red = OverlayColor::rgba(0.98, 0.45, 0.35, 1.0);
            if !matches!(event, UpdateEvent::Found(_)) {
                self.update.working = false;
            }
            match event {
                UpdateEvent::Found(release) => {
                    logger::info("update.available", &[("version", &release.version)]);
                    if !self.is_busy() && !self.update.working {
                        self.show_toast(&format!("有新版 {}", release.version), blue, 3000);
                    }
                    self.update.available = Some(release);
                }
                UpdateEvent::UpToDate => self.show_toast("已是最新版本", blue, 2000),
                UpdateEvent::NotReplaceable(release) => {
                    logger::warn("update.not_replaceable", &[]);
                    self.show_toast("请手动下载安装", red, 2400);
                    open_in_browser(&update::manual_download_url(&release));
                    self.update.available = Some(release);
                }
                UpdateEvent::Ready(prepared) => {
                    logger::info("update.ready", &[("version", &prepared.version)]);
                    if self.is_busy() {
                        self.show_toast("结束后自动更新", blue, 2000);
                    }
                    self.update.ready = Some(prepared);
                }
                UpdateEvent::Failed(error) => {
                    logger::error("update.failed", &[("error", &error)]);
                    self.show_toast("更新失败，稍后再试", red, 2400);
                }
            }
        }

        fn toggle_connect(&mut self) {
            if self.is_connected || self.is_connecting {
                self.emergency_stop("pill_hangup");
                return;
            }
            if !config::has_credential() {
                self.start_login(true);
                return;
            }
            self.start_live_session();
        }

        fn start_live_session(&mut self) {
            if self.is_connected || self.is_connecting {
                return;
            }
            if self.dictation.is_recording() || self.dictation_finishing {
                self.dictation.cancel();
                self.dictation_start = None;
                self.dictation_finishing = false;
            }
            let api_key = config::load_api_key();
            if api_key.is_empty() {
                self.start_login(true);
                return;
            }
            let cfg = config::load_config();
            let fallbacks = config::fallback_endpoints(&cfg.endpoint);

            self.is_connecting = true;
            self.connecting_label = "连接中…".to_string();
            self.toast_until = None;
            self.render();

            logger::info(
                "session.connecting",
                &[
                    ("endpoint", &cfg.endpoint),
                    ("mic_muted", if self.mic_muted.load(Ordering::Relaxed) { "true" } else { "false" }),
                ],
            );

            let queue = Arc::clone(&self.pending_events);
            let hwnd_val = self.hwnd.0 as isize;
            let cb: Arc<dyn Fn(TransportEvent) + Send + Sync> = Arc::new(move |ev| {
                if let Ok(mut q) = queue.lock() {
                    q.push(ev);
                }
                unsafe {
                    let _ = PostMessageW(
                        HWND(hwnd_val as *mut _),
                        WM_TRANSPORT_EVENT,
                        WPARAM(0),
                        LPARAM(0),
                    );
                }
            });

            let params = ConnectParams {
                base_url: cfg.endpoint,
                fallback_urls: fallbacks,
                api_key,
                mic_muted: Arc::clone(&self.mic_muted),
                effort: "low".to_string(),
                mode: self.session_mode,
                voice: self.voice.clone(),
            };
            let handle = transport::start_session(self.rt.handle(), params, cb);
            self.session = Some(handle);
        }

        fn emergency_stop(&mut self, reason: &str) {
            if self.dictation.is_recording() || self.dictation_finishing {
                self.dictation.cancel();
                self.dictation_start = None;
                self.dictation_finishing = false;
            }
            let elapsed = self
                .session_start
                .map(|s| s.elapsed().as_secs())
                .unwrap_or(0);
            logger::info(
                "session.stopping",
                &[
                    ("reason", reason),
                    ("session_id", &self.active_session_id),
                    ("elapsed_sec", &elapsed.to_string()),
                    ("last_total_billed_sec", &self.last_total_billed_sec.to_string()),
                ],
            );
            self.stop_commands();
            self.overlay.clear_immediately();
            if let Some(sess) = self.session.take() {
                sess.disconnect();
            }
            self.is_connecting = false;
            self.is_connected = false;
            self.session_start = None;
            self.active_session_id.clear();
            self.last_total_billed_sec = 0;
            self.render();
        }

        fn stop_and_wait_for_hangup(&mut self, reason: &str) {
            if self.dictation.is_recording() || self.dictation_finishing {
                self.dictation.cancel();
                self.dictation_start = None;
                self.dictation_finishing = false;
            }
            let elapsed = self
                .session_start
                .map(|s| s.elapsed().as_secs())
                .unwrap_or(0);
            let had_session = self.session.is_some();
            if had_session || self.is_connected || self.is_connecting {
                logger::info(
                    "session.stopping_sync",
                    &[
                        ("reason", reason),
                        ("session_id", &self.active_session_id),
                        ("elapsed_sec", &elapsed.to_string()),
                        ("last_total_billed_sec", &self.last_total_billed_sec.to_string()),
                    ],
                );
            }
            // The process may exit right after this: make sure held keys are really released.
            let _ = self.stop_commands().recv_timeout(Duration::from_millis(300));
            self.overlay.clear_immediately();
            if let Some(sess) = self.session.take() {
                sess.disconnect_and_wait(Duration::from_millis(2500));
            }
            self.is_connecting = false;
            self.is_connected = false;
            self.session_start = None;
            self.active_session_id.clear();
            self.last_total_billed_sec = 0;
            self.render();
        }

        fn drain_transport_events(&mut self) {
            let events: Vec<TransportEvent> = {
                let Ok(mut q) = self.pending_events.lock() else { return };
                std::mem::take(&mut *q)
            };
            for ev in events {
                self.handle_transport_event(ev);
            }
        }

        fn handle_transport_event(&mut self, ev: TransportEvent) {
            match ev {
                TransportEvent::Status(txt) => {
                    if self.is_connecting {
                        self.connecting_label = txt.chars().take(6).collect();
                        self.render();
                    }
                }
                TransportEvent::IceStateChanged(state) => {
                    logger::info(
                        "session.ice_state",
                        &[("session_id", &self.active_session_id), ("state", &state)],
                    );
                    if (state == "connected" || state == "completed") && self.is_connecting && !self.is_connected {
                        // Do NOT mark connected or start timer until DataChannel and session.created are truly ready.
                        self.connecting_label = "通道握手…".to_string();
                        self.render();
                    } else if state == "disconnected" && (self.is_connected || self.is_connecting) {
                        self.show_toast("网络波动…", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 6000);
                    } else if matches!(state.as_str(), "failed" | "closed")
                        && (self.is_connected || self.is_connecting)
                    {
                        self.show_toast("连接断开", OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 2000);
                        let reason = if state == "failed" {
                            "ice_failed"
                        } else {
                            "ice_closed"
                        };
                        self.emergency_stop(reason);
                    }
                }
                TransportEvent::PeerStateChanged(state) => {
                    logger::info(
                        "session.pc_state",
                        &[("session_id", &self.active_session_id), ("state", &state)],
                    );
                    if state == "disconnected" && (self.is_connected || self.is_connecting) {
                        self.show_toast("网络波动…", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 6000);
                    } else if matches!(state.as_str(), "failed" | "closed")
                        && (self.is_connected || self.is_connecting)
                    {
                        self.show_toast("连接断开", OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 2000);
                        self.emergency_stop(&format!("pc_{}", state));
                    }
                }
                TransportEvent::DataChannelOpen => {
                    logger::info("session.dc_open", &[("session_id", &self.active_session_id)]);
                    if self.is_connecting && !self.is_connected {
                        self.connecting_label = "就绪中…".to_string();
                        self.render();
                    }
                }
                TransportEvent::SessionCreated {
                    session_id,
                    heartbeat_sec,
                    initial_billed_sec,
                } => {
                    self.active_session_id = session_id.clone();
                    self.last_total_billed_sec = initial_billed_sec;
                    logger::info(
                        "session.created",
                        &[
                            ("session_id", &session_id),
                            ("heartbeat_sec", &heartbeat_sec.to_string()),
                            ("initial_billed_sec", &initial_billed_sec.to_string()),
                        ],
                    );
                }
                TransportEvent::Heartbeat {
                    session_id,
                    delta_sec,
                    total_billed_sec,
                    status_code,
                } => {
                    self.last_total_billed_sec = total_billed_sec;
                    logger::info(
                        "session.heartbeat",
                        &[
                            ("session_id", &session_id),
                            ("delta_sec", &delta_sec.to_string()),
                            ("total_billed_sec", &total_billed_sec.to_string()),
                            ("http_status", &status_code.to_string()),
                        ],
                    );
                    if matches!(status_code, 401 | 402 | 403 | 404)
                        && (self.is_connected || self.is_connecting)
                    {
                        let label = if status_code == 404 {
                            "会话已断开"
                        } else if status_code == 401 {
                            "密钥无效"
                        } else if status_code == 402 {
                            "余额不足"
                        } else {
                            "会话已结束"
                        };
                        self.show_toast(label, OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 2200);
                        self.emergency_stop(&format!("heartbeat_{}", status_code));
                    }
                }
                TransportEvent::SessionResuming => {
                    logger::warn("session.resuming", &[("session_id", &self.active_session_id)]);
                    // Nobody can see or stop what is still queued, so none of it may run after the gap.
                    self.stop_commands();
                    self.overlay.clear_immediately();
                    self.show_toast("正在恢复…", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 40_000);
                }
                TransportEvent::Ready => {
                    logger::info("session.ready", &[("session_id", &self.active_session_id)]);
                    if self.is_connected {
                        self.show_toast("已恢复", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 1600);
                    } else {
                        self.is_connecting = false;
                        self.is_connected = true;
                        self.session_start = Some(Instant::now());
                        self.render();
                    }
                }
                TransportEvent::Disconnected {
                    session_id,
                    total_billed_sec,
                } => {
                    if !session_id.is_empty() {
                        logger::info(
                            "session.hangup_settled",
                            &[
                                ("session_id", &session_id),
                                ("total_billed_sec", &total_billed_sec.to_string()),
                            ],
                        );
                    }
                    self.active_session_id.clear();
                    self.last_total_billed_sec = 0;
                    self.is_connecting = false;
                    self.is_connected = false;
                    self.session_start = None;
                    self.session = None;
                    self.stop_commands();
                    self.render();
                }
                TransportEvent::Notice(msg) => {
                    logger::warn(
                        "session.notice",
                        &[("session_id", &self.active_session_id), ("message", &msg)],
                    );
                    if !msg.is_empty() {
                        self.show_toast(&msg, OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 2600);
                    }
                }
                TransportEvent::Error(msg) => {
                    logger::error(
                        "session.error",
                        &[("session_id", &self.active_session_id), ("message", &msg)],
                    );
                    let short = if msg.contains("401") {
                        "密钥无效"
                    } else if msg.contains("402")
                        || msg.contains("insufficient_user_quota")
                        || msg.contains("余额")
                    {
                        "余额不足"
                    } else if msg.contains("403") {
                        "无权访问"
                    } else if msg.contains("404") {
                        "会话已断开"
                    } else if msg.contains("分组") {
                        "分组不支持"
                    } else if msg.contains("连接断开") {
                        "连接断开"
                    } else if msg.contains("超时") {
                        "握手超时"
                    } else if msg.contains("心跳") {
                        "心跳中断"
                    } else {
                        "连接异常"
                    };
                    self.stop_commands();
                    self.overlay.clear_immediately();
                    self.active_session_id.clear();
                    self.last_total_billed_sec = 0;
                    self.is_connecting = false;
                    self.is_connected = false;
                    self.session_start = None;
                    self.show_toast(short, OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 2600);
                }
                TransportEvent::AudioClear => {
                    // Annotations still waiting belong to speech nobody will hear. Mouse and keyboard
                    // steps go on; the provider cancels those itself.
                    self.sequencer.cancel_where(|_, kind, started| {
                        !started
                            && WindowsInputEngine::is_canvas_command_type(kind)
                            && !WindowsInputEngine::is_canvas_clear_type(kind)
                    });
                }
                TransportEvent::Commands {
                    updates,
                    cancelled,
                    video_width,
                    video_height,
                    elapsed_us,
                } => {
                    if !cancelled.is_empty() {
                        self.sequencer
                            .cancel_where(|id, _, _| cancelled.iter().any(|c| c == id));
                    }
                    self.run_commands(&updates, video_width, video_height, elapsed_us);
                }
            }
        }

        /// Runs a batch off the UI thread, strictly after the batches before it.
        fn run_commands(&mut self, updates: &[Value], vw: u32, vh: u32, elapsed_us: i64) {
            let mut batch = Vec::new();
            let mut ends_session = false;
            for command in updates.iter().filter_map(DesktopCommand::from_update) {
                let stop = command.kind == "computer.stop";
                ends_session = stop || command.kind == "computer.hangup";
                batch.push(command);
                if stop {
                    // "Stop" must not wait behind whatever is still queued or sleeping.
                    self.sequencer.cancel_where(|_, _, _| true);
                }
                if ends_session {
                    break;
                }
            }
            if batch.is_empty() {
                return;
            }

            let arrived = Instant::now();
            let allow_input = self.allow_input;
            let engine = Arc::clone(&self.input_engine);
            let ack_engine = Arc::clone(&self.input_engine);
            let overlay = self.overlay.clone();
            let sid = self.active_session_id.clone();
            let session = self.session.clone();
            let hwnd_val = self.hwnd.0 as isize;
            self.sequencer.submit(
                batch,
                move |c| match c.kind.as_str() {
                    "computer.hangup" | "computer.stop" => true,
                    kind if WindowsInputEngine::is_canvas_command_type(kind) => {
                        engine.execute_canvas_command(&c.payload, vw, vh, &overlay)
                    }
                    _ => engine.execute_input_command(
                        &c.payload,
                        vw,
                        vh,
                        &overlay,
                        allow_input,
                        &c.token,
                    ),
                },
                move |results, queued| {
                    let count = |o: Outcome| {
                        results.iter().filter(|r| r.outcome == o).count().to_string()
                    };
                    let kinds: Vec<&str> = results.iter().map(|r| r.kind.as_str()).collect();
                    logger::info(
                        "session.commands",
                        &[
                            ("session_id", &sid),
                            ("count", &results.len().to_string()),
                            ("ok", &count(Outcome::Succeeded)),
                            ("cancelled", &count(Outcome::Cancelled)),
                            ("types", &kinds.join(",")),
                            ("queued_ms", &queued.as_millis().to_string()),
                            ("done_ms", &arrived.elapsed().as_millis().to_string()),
                        ],
                    );
                    if let Some(sess) = session {
                        let acks = results
                            .iter()
                            .map(|r| match r.outcome {
                                Outcome::Succeeded => json!({
                                    "command_id": r.id,
                                    "status": "succeeded",
                                    "timestamp": elapsed_us
                                }),
                                other => json!({
                                    "command_id": r.id,
                                    "status": "failed",
                                    "code": if other == Outcome::Cancelled { "cancelled" } else { "execution_failed" },
                                    "timestamp": elapsed_us
                                }),
                            })
                            .collect();
                        sess.acknowledge_commands(acks, ack_engine.active_modifiers_list());
                    }
                    if ends_session {
                        unsafe {
                            let _ = PostMessageW(
                                HWND(hwnd_val as *mut _),
                                WM_REMOTE_HANGUP,
                                WPARAM(0),
                                LPARAM(0),
                            );
                        }
                    }
                },
            );
        }

        /// Interrupts the running command, drops the queued ones and lets go of held keys. Clears the
        /// overlay again at the end in case an annotation was being added at that very moment.
        fn stop_commands(&self) -> std::sync::mpsc::Receiver<()> {
            let engine = Arc::clone(&self.input_engine);
            let overlay = self.overlay.clone();
            self.sequencer.cancel_all(move || {
                engine.release_all();
                overlay.clear_immediately();
            })
        }
    }

    impl Drop for CapsuleState {
        fn drop(&mut self) {
            unsafe {
                SelectObject(self.mem_dc, self.old_obj);
                let _ = DeleteObject(self.dib);
                let _ = DeleteDC(self.mem_dc);
                let _ = DeleteObject(self.dark_brush);
                let _ = DeleteObject(self.ui_font);
            }
        }
    }

    /// Not `cmd /C start`: it would cut the address at the first `&`.
    fn open_in_browser(url: &str) -> bool {
        let url = to_wide(url);
        // Values up to 32 are error codes.
        unsafe {
            ShellExecuteW(None, w!("open"), PCWSTR(url.as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL).0 as isize > 32
        }
    }

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(Some(0)).collect()
    }

    fn read_edit_text(hwnd: HWND) -> String {
        unsafe {
            let len = GetWindowTextLengthW(hwnd);
            if len <= 0 {
                return String::new();
            }
            let mut buf = vec![0u16; (len + 1) as usize];
            let got = GetWindowTextW(hwnd, &mut buf);
            String::from_utf16_lossy(&buf[..got as usize])
        }
    }

    pub fn run(rt: tokio::runtime::Runtime) -> Result<Option<Prepared>, String> {
        unsafe {
            let hinst: HINSTANCE = GetModuleHandleW(None)
                .map_err(|e| format!("GetModuleHandleW: {}", e))?
                .into();

            let overlay = OverlayController::new();
            overlay.create_window()?;

            let dpi = GetDpiForSystem().max(96) as f32;
            let dpi_scale = dpi / 96.0;
            let px_w = (PILL_W_DIP * dpi_scale).round() as i32;
            let px_h = (PILL_H_DIP * dpi_scale).round() as i32;

            let mut work = RECT::default();
            let _ = SystemParametersInfoW(
                SPI_GETWORKAREA,
                0,
                Some(&mut work as *mut _ as *mut _),
                SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
            );
            let work_w = (work.right - work.left).max(640);
            let win_x = work.left + (work_w - px_w) / 2;
            let win_y = work.top + (10.0 * dpi_scale).round() as i32;

            let class_w = to_wide(CAPSULE_CLASS_NAME);
            let wc = WNDCLASSW {
                lpfnWndProc: Some(capsule_wndproc),
                hInstance: hinst,
                hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
                lpszClassName: PCWSTR(class_w.as_ptr()),
                ..Default::default()
            };
            RegisterClassW(&wc);

            let hwnd = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED | WS_EX_NOACTIVATE,
                PCWSTR(class_w.as_ptr()),
                w!("HeyDive"),
                WS_POPUP,
                win_x,
                win_y,
                px_w,
                px_h,
                None,
                None,
                hinst,
                None,
            )
            .map_err(|e| format!("CreateWindowExW capsule: {}", e))?;

            let _ = SetWindowDisplayAffinity(hwnd, WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDE_FROM_CAPTURE));

            // Direct2D + DirectWrite setup for crisp premultiplied alpha pill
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
            let round_stroke = d2d_factory
                .CreateStrokeStyle(
                    &D2D1_STROKE_STYLE_PROPERTIES {
                        startCap: D2D1_CAP_STYLE_ROUND,
                        endCap: D2D1_CAP_STYLE_ROUND,
                        lineJoin: D2D1_LINE_JOIN_ROUND,
                        ..Default::default()
                    },
                    None,
                )
                .map_err(|e| format!("CreateStrokeStyle: {}", e))?;

            let dwrite: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)
                .map_err(|e| format!("DWriteCreateFactory: {}", e))?;
            let text_fmt = dwrite
                .CreateTextFormat(
                    w!("Segoe UI"),
                    None,
                    DWRITE_FONT_WEIGHT_SEMI_BOLD,
                    DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    12.5 * dpi_scale,
                    w!("zh-CN"),
                )
                .map_err(|e| format!("CreateTextFormat: {}", e))?;
            let _ = text_fmt.SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
            let _ = text_fmt.SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);

            let mem_dc = CreateCompatibleDC(HDC::default());
            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: px_w,
                    biHeight: -px_h,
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

            let dark_brush = CreateSolidBrush(COLORREF(0x001A1412)); // BGR for rgb(18,20,26)
            let ui_font = CreateFontW(
                -(14.0 * dpi_scale).round() as i32,
                0,
                0,
                0,
                500,
                0,
                0,
                0,
                1,
                0,
                0,
                5,
                0,
                w!("Segoe UI"),
            );

            // Create prompt drawer & API key paste modal windows
            let (drawer_hwnd, prompt_edit_hwnd) =
                create_prompt_drawer_window(hinst, hwnd, dpi_scale, dark_brush, ui_font)?;
            let (keycard_hwnd, key_edit_hwnd) =
                create_key_card_window(hinst, hwnd, dpi_scale, dark_brush, ui_font)?;

            let input_engine = Arc::new(WindowsInputEngine::new());
            let hwnd_val = hwnd.0 as isize;
            input_engine.set_callbacks(
                Arc::new(move || {
                    let _ = PostMessageW(HWND(hwnd_val as *mut _), WM_COURTESY_TOAST, WPARAM(0), LPARAM(0));
                }),
                Arc::new(move |app_name| {
                    logger::warn("safety.blocked_target", &[("app", &app_name)]);
                    let _ = PostMessageW(HWND(hwnd_val as *mut _), WM_SAFETY_TOAST, WPARAM(0), LPARAM(0));
                }),
            );

            let update_on_exit = Arc::new(Mutex::new(None));
            let initial_cfg = config::load_config();
            let state = Box::new(CapsuleState {
                rt,
                overlay,
                input_engine,
                sequencer: CommandSequencer::new(),
                hwnd,
                drawer_hwnd,
                prompt_edit_hwnd,
                keycard_hwnd,
                key_edit_hwnd,
                dark_brush,
                ui_font,
                connect_after_key_save: false,
                dpi_scale,
                px_w,
                px_h,
                win_x,
                win_y,
                mem_dc,
                dib,
                old_obj,
                dib_bits: bits as *mut u8,
                d2d_rt,
                round_stroke,
                text_fmt,
                session: None,
                pending_events: Arc::new(Mutex::new(Vec::new())),
                dictation: DictationController::new(),
                pending_dictation_events: Arc::new(Mutex::new(Vec::new())),
                dictation_start: None,
                dictation_finishing: false,
                is_connected: false,
                is_connecting: false,
                connecting_label: String::new(),
                mic_muted: Arc::new(AtomicBool::new(false)),
                session_mode: initial_cfg.mode,
                voice: initial_cfg.voice,
                allow_input: true,
                guard_high_risk: true,
                active_session_id: String::new(),
                last_total_billed_sec: 0,
                session_start: None,
                toast_text: None,
                toast_color: OverlayColor::rgba(1.0, 1.0, 1.0, 1.0),
                toast_until: None,
                last_esc_at: None,
                last_courtesy_toast_at: None,
                drawer_visible: false,
                update: UpdateState { on_exit: Arc::clone(&update_on_exit), ..Default::default() },
                login: LoginState::default(),
                hover_zone: HitZone::Drag,
                dragging: false,
                drag_cursor_start: POINT::default(),
                drag_win_start: POINT::default(),
            });

            let state_ptr = Box::into_raw(state);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, state_ptr as isize);
            SetWindowLongPtrW(drawer_hwnd, GWLP_USERDATA, state_ptr as isize);
            SetWindowLongPtrW(keycard_hwnd, GWLP_USERDATA, state_ptr as isize);

            // Register global Ctrl+Shift+. emergency hotkey, Alt+D dictation hotkey & Raw Input courtesy listener
            let _ = RegisterHotKey(
                hwnd,
                HOTKEY_EMERGENCY_ID,
                HOT_KEY_MODIFIERS(MOD_CONTROL.0 | MOD_SHIFT.0 | MOD_NOREPEAT.0),
                VK_OEM_PERIOD.0 as u32,
            );
            let _ = RegisterHotKey(
                hwnd,
                HOTKEY_DICTATE_ID,
                HOT_KEY_MODIFIERS(MOD_ALT.0 | MOD_NOREPEAT.0),
                VK_D,
            );
            let _ = input::register_raw_input_courtesy(hwnd);

            // 120ms UI refresh timer (breathing dot + monotonic stopwatch + toast expiry)
            SetTimer(hwnd, RENDER_TIMER_ID, 120, None);

            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            (*state_ptr).render();

            let cfg = config::load_config();
            logger::info(
                "app.launch",
                &[
                    ("version", config::VERSION),
                    ("endpoint", &cfg.endpoint),
                    ("has_key", if config::has_credential() { "true" } else { "false" }),
                ],
            );

            (*state_ptr).start_updates();

            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).into() {
                // Handle Enter/Esc inside prompt drawer & key card
                if msg.message == WM_KEYDOWN {
                    if msg.hwnd == (*state_ptr).prompt_edit_hwnd {
                        if msg.wParam.0 == 0x0D {
                            (*state_ptr).submit_prompt_drawer();
                            continue;
                        } else if msg.wParam.0 == 0x1B {
                            (*state_ptr).hide_prompt_drawer();
                            continue;
                        }
                    } else if msg.hwnd == (*state_ptr).key_edit_hwnd {
                        if msg.wParam.0 == 0x0D {
                            (*state_ptr).save_key_from_card();
                            continue;
                        } else if msg.wParam.0 == 0x1B {
                            (*state_ptr).hide_key_card();
                            continue;
                        }
                    }
                }
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            let _ = UnregisterHotKey(hwnd, HOTKEY_EMERGENCY_ID);
            let _ = UnregisterHotKey(hwnd, HOTKEY_DICTATE_ID);
            let _ = DestroyWindow(drawer_hwnd);
            let _ = DestroyWindow(keycard_hwnd);
            let update = update_on_exit.lock().ok().and_then(|mut u| u.take());
            Ok(update)
        }
    }

    unsafe fn create_prompt_drawer_window(
        hinst: HINSTANCE,
        owner: HWND,
        s: f32,
        dark_brush: HBRUSH,
        font: HFONT,
    ) -> Result<(HWND, HWND), String> {
        let cls = w!("HeyDivePromptDrawer");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(subwindow_wndproc),
            hInstance: hinst,
            hbrBackground: dark_brush,
            lpszClassName: cls,
            ..Default::default()
        };
        RegisterClassW(&wc);

        let dw = (DRAWER_W_DIP as f32 * s).round() as i32;
        let dh = (DRAWER_H_DIP as f32 * s).round() as i32;
        let drawer = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            cls,
            w!("HeyDive Prompt"),
            WS_POPUP | WS_BORDER,
            0,
            0,
            dw,
            dh,
            owner,
            None,
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW drawer: {}", e))?;
        let _ = SetWindowDisplayAffinity(drawer, WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDE_FROM_CAPTURE));

        let edit = CreateWindowExW(
            Default::default(),
            w!("EDIT"),
            w!(""),
            WS_CHILD | WS_VISIBLE | windows::Win32::UI::WindowsAndMessaging::WINDOW_STYLE(0x0080), // ES_AUTOHSCROLL
            (10.0 * s) as i32,
            (8.0 * s) as i32,
            dw - (20.0 * s) as i32,
            dh - (16.0 * s) as i32,
            drawer,
            windows::Win32::UI::WindowsAndMessaging::HMENU(CTRL_PROMPT_EDIT as *mut _),
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW prompt edit: {}", e))?;
        SendMessageW(edit, WM_SETFONT, WPARAM(font.0 as usize), LPARAM(1));
        let hint = to_wide("输入指令回车发送 (Esc 收起)…");
        SendMessageW(edit, 0x1501, WPARAM(1), LPARAM(hint.as_ptr() as isize)); // EM_SETCUEBANNER
        Ok((drawer, edit))
    }

    unsafe fn create_key_card_window(
        hinst: HINSTANCE,
        owner: HWND,
        s: f32,
        dark_brush: HBRUSH,
        font: HFONT,
    ) -> Result<(HWND, HWND), String> {
        let cls = w!("HeyDiveKeyCard");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(subwindow_wndproc),
            hInstance: hinst,
            hbrBackground: dark_brush,
            lpszClassName: cls,
            ..Default::default()
        };
        RegisterClassW(&wc);

        let kw = (KEYCARD_W_DIP as f32 * s).round() as i32;
        let kh = (KEYCARD_H_DIP as f32 * s).round() as i32;
        let card = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            cls,
            w!("配置 HeyDive API Key"),
            WS_POPUP | WS_BORDER,
            0,
            0,
            kw,
            kh,
            owner,
            None,
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW keycard: {}", e))?;
        let _ = SetWindowDisplayAffinity(card, WINDOW_DISPLAY_AFFINITY(WDA_EXCLUDE_FROM_CAPTURE));

        let lbl = CreateWindowExW(
            Default::default(),
            w!("STATIC"),
            w!("粘贴 API Key（保存到本地 credential.key，不回显）："),
            WS_CHILD | WS_VISIBLE,
            (14.0 * s) as i32,
            (12.0 * s) as i32,
            kw - (28.0 * s) as i32,
            (22.0 * s) as i32,
            card,
            None,
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW key label: {}", e))?;
        SendMessageW(lbl, WM_SETFONT, WPARAM(font.0 as usize), LPARAM(1));

        // ES_PASSWORD (0x0020) | ES_AUTOHSCROLL (0x0080)
        let edit = CreateWindowExW(
            Default::default(),
            w!("EDIT"),
            w!(""),
            WS_CHILD | WS_VISIBLE | WS_BORDER | windows::Win32::UI::WindowsAndMessaging::WINDOW_STYLE(0x00A0),
            (14.0 * s) as i32,
            (42.0 * s) as i32,
            kw - (28.0 * s) as i32,
            (28.0 * s) as i32,
            card,
            windows::Win32::UI::WindowsAndMessaging::HMENU(CTRL_KEY_EDIT as *mut _),
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW key edit: {}", e))?;
        SendMessageW(edit, WM_SETFONT, WPARAM(font.0 as usize), LPARAM(1));

        let save_btn = CreateWindowExW(
            Default::default(),
            w!("BUTTON"),
            w!("保存并收起"),
            WS_CHILD | WS_VISIBLE,
            kw - (196.0 * s) as i32,
            (84.0 * s) as i32,
            (92.0 * s) as i32,
            (30.0 * s) as i32,
            card,
            windows::Win32::UI::WindowsAndMessaging::HMENU(CTRL_KEY_SAVE as *mut _),
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW save btn: {}", e))?;
        SendMessageW(save_btn, WM_SETFONT, WPARAM(font.0 as usize), LPARAM(1));

        let cancel_btn = CreateWindowExW(
            Default::default(),
            w!("BUTTON"),
            w!("取消"),
            WS_CHILD | WS_VISIBLE,
            kw - (94.0 * s) as i32,
            (84.0 * s) as i32,
            (80.0 * s) as i32,
            (30.0 * s) as i32,
            card,
            windows::Win32::UI::WindowsAndMessaging::HMENU(CTRL_KEY_CANCEL as *mut _),
            hinst,
            None,
        )
        .map_err(|e| format!("CreateWindowExW cancel btn: {}", e))?;
        SendMessageW(cancel_btn, WM_SETFONT, WPARAM(font.0 as usize), LPARAM(1));

        Ok((card, edit))
    }

    unsafe extern "system" fn subwindow_wndproc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut CapsuleState;
        if !ptr.is_null() {
            match msg {
                WM_CTLCOLOREDIT | WM_CTLCOLORSTATIC => {
                    let hdc = HDC(wparam.0 as *mut _);
                    SetTextColor(hdc, COLORREF(0x00F5F5F8));
                    SetBkColor(hdc, COLORREF(0x001A1412));
                    return LRESULT((*ptr).dark_brush.0 as isize);
                }
                WM_COMMAND => {
                    let id = (wparam.0 & 0xFFFF) as isize;
                    if id == CTRL_KEY_SAVE {
                        (*ptr).save_key_from_card();
                        return LRESULT(0);
                    } else if id == CTRL_KEY_CANCEL {
                        (*ptr).hide_key_card();
                        return LRESULT(0);
                    }
                }
                _ => {}
            }
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    unsafe extern "system" fn capsule_wndproc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut CapsuleState;
        if !ptr.is_null() {
            let st = &mut *ptr;
            match msg {
                WM_TIMER => {
                    st.poll_update();
                    st.poll_login();
                    st.render();
                    return LRESULT(0);
                }
                WM_TRANSPORT_EVENT => {
                    st.drain_transport_events();
                    return LRESULT(0);
                }
                WM_DICTATION_EVENT => {
                    st.drain_dictation_events();
                    return LRESULT(0);
                }
                WM_COURTESY_TOAST => {
                    let should_toast = st
                        .last_courtesy_toast_at
                        .map(|t| t.elapsed() > Duration::from_millis(900))
                        .unwrap_or(true);
                    if should_toast {
                        st.last_courtesy_toast_at = Some(Instant::now());
                        st.show_toast("已礼让键鼠", OverlayColor::rgba(0.98, 0.75, 0.18, 1.0), 1200);
                    }
                    return LRESULT(0);
                }
                WM_SAFETY_TOAST => {
                    st.show_toast("安全拦截", OverlayColor::rgba(0.98, 0.45, 0.35, 1.0), 1800);
                    return LRESULT(0);
                }
                WM_REMOTE_HANGUP => {
                    st.emergency_stop("remote_hangup");
                    return LRESULT(0);
                }
                WM_WAKE_EXISTING => {
                    let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
                    let _ = SetWindowPos(
                        hwnd,
                        HWND_TOPMOST,
                        0,
                        0,
                        0,
                        0,
                        swp_nomove_or_size(),
                    );
                    st.show_toast("已在运行", OverlayColor::rgba(0.22, 0.82, 0.98, 1.0), 1200);
                    return LRESULT(0);
                }
                WM_HOTKEY => {
                    if wparam.0 as i32 == HOTKEY_EMERGENCY_ID {
                        st.emergency_stop("hotkey_ctrl_shift_period");
                        st.show_toast("已紧急停止", OverlayColor::rgba(0.96, 0.28, 0.26, 1.0), 1500);
                    } else if wparam.0 as i32 == HOTKEY_DICTATE_ID {
                        st.toggle_dictation();
                    }
                    return LRESULT(0);
                }
                WM_INPUT => {
                    let (is_human, is_kb, is_esc_down) = input::inspect_wm_input(lparam);
                    if is_human {
                        st.input_engine.record_physical_input(is_kb);
                        if is_esc_down {
                            if st.drawer_visible {
                                st.hide_prompt_drawer();
                            }
                            let now = Instant::now();
                            if let Some(prev) = st.last_esc_at {
                                if now.saturating_duration_since(prev) < Duration::from_millis(400)
                                    && (st.is_connected || st.is_connecting)
                                {
                                    st.emergency_stop("double_esc");
                                    st.show_toast(
                                        "已紧急停止",
                                        OverlayColor::rgba(0.96, 0.28, 0.26, 1.0),
                                        1500,
                                    );
                                }
                            }
                            st.last_esc_at = Some(now);
                        }
                    }
                    return LRESULT(0);
                }
                WM_MOUSEMOVE => {
                    let lx = (lparam.0 & 0xFFFF) as i16 as f32;
                    let ly = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                    if st.dragging {
                        let mut cur = POINT::default();
                        let _ = GetCursorPos(&mut cur);
                        st.win_x = st.drag_win_start.x + (cur.x - st.drag_cursor_start.x);
                        st.win_y = st.drag_win_start.y + (cur.y - st.drag_cursor_start.y);
                        let _ = SetWindowPos(
                            hwnd,
                            HWND_TOPMOST,
                            st.win_x,
                            st.win_y,
                            0,
                            0,
                            SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
                        );
                        if st.drawer_visible {
                            st.reposition_prompt_drawer();
                        }
                        return LRESULT(0);
                    }
                    let zone = st.hit_test_dip(lx / st.dpi_scale, ly / st.dpi_scale);
                    if zone != st.hover_zone {
                        st.hover_zone = zone;
                        st.render();
                    }
                    if zone != HitZone::Drag {
                        if let Ok(cur) = LoadCursorW(None, IDC_HAND) {
                            SetCursor(cur);
                        }
                    } else if let Ok(cur) = LoadCursorW(None, IDC_ARROW) {
                        SetCursor(cur);
                    }
                    return LRESULT(0);
                }
                WM_LBUTTONDOWN => {
                    let lx = (lparam.0 & 0xFFFF) as i16 as f32;
                    let ly = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                    let zone = st.hit_test_dip(lx / st.dpi_scale, ly / st.dpi_scale);
                    match zone {
                        HitZone::Dictate => st.toggle_dictation(),
                        HitZone::Mic => st.toggle_mic_mute(),
                        HitZone::Text => st.toggle_prompt_drawer(),
                        HitZone::Menu => st.show_overflow_menu(),
                        HitZone::Call => st.toggle_connect(),
                        HitZone::Drag => {
                            let mut cur = POINT::default();
                            let _ = GetCursorPos(&mut cur);
                            let mut wr = RECT::default();
                            let _ = GetWindowRect(hwnd, &mut wr);
                            st.dragging = true;
                            st.drag_cursor_start = cur;
                            st.drag_win_start = POINT {
                                x: wr.left,
                                y: wr.top,
                            };
                            SetCapture(hwnd);
                        }
                    }
                    return LRESULT(0);
                }
                WM_LBUTTONUP => {
                    if st.dragging {
                        st.dragging = false;
                        let _ = ReleaseCapture();
                    }
                    return LRESULT(0);
                }
                WM_CLOSE => {
                    st.stop_and_wait_for_hangup("wm_close");
                    let _ = DestroyWindow(hwnd);
                    return LRESULT(0);
                }
                WM_QUERYENDSESSION => {
                    return LRESULT(1);
                }
                WM_ENDSESSION => {
                    if wparam.0 != 0 {
                        st.stop_and_wait_for_hangup("wm_endsession");
                    }
                    return LRESULT(0);
                }
                WM_POWERBROADCAST => {
                    if wparam.0 == PBT_APMSUSPEND as usize {
                        st.stop_and_wait_for_hangup("system_suspend");
                    }
                    return LRESULT(1);
                }
                WM_DESTROY => {
                    let _ = KillTimer(hwnd, RENDER_TIMER_ID);
                    st.stop_and_wait_for_hangup("wm_destroy");
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                    drop(Box::from_raw(ptr));
                    PostQuitMessage(0);
                    return LRESULT(0);
                }
                _ => {}
            }
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }

    fn swp_nomove_or_size() -> windows::Win32::UI::WindowsAndMessaging::SET_WINDOW_POS_FLAGS {
        windows::Win32::UI::WindowsAndMessaging::SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE
    }
}
