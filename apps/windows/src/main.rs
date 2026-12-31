#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

pub mod audio;
pub mod capsule;
pub mod capture;
pub mod config;
pub mod dictation;
pub mod input;
pub mod logger;
pub mod login;
pub mod overlay;
pub mod path_mux;
pub mod playout;
pub mod sequencer;
pub mod transport;
pub mod update;
pub mod video;

use serde_json::json;
use std::env;

fn main() {
    let args: Vec<String> = env::args().collect();

    let is_doctor = args.iter().any(|a| a == "--doctor");
    let is_logs = args.iter().any(|a| a == "--logs");
    let is_help = args.iter().any(|a| a == "--help" || a == "-h");
    let is_version = args.iter().any(|a| a == "--version" || a == "-V");

    if is_doctor || is_logs || is_help || is_version {
        attach_parent_console_if_available();

        if is_version {
            println!("HeyDive {} ({}-{})", config::VERSION, env::consts::OS, env::consts::ARCH);
            return;
        }

        if is_help {
            println!(
                "HeyDive v{} — Native Windows Desktop Co-Pilot\n\
                 Usage:\n  \
                   HeyDive.exe             Launch floating capsule & click-through overlay\n  \
                   HeyDive.exe --doctor    Print JSON environment & config diagnostics\n  \
                   HeyDive.exe --logs      Print last 80 lines of redacted local logs\n  \
                   HeyDive.exe --version   Print version\n  \
                   HeyDive.exe --help      Print this help",
                config::VERSION
            );
            return;
        }

        if is_logs {
            let (path, tail) = logger::read_recent_logs(80);
            println!("Log file: {}", path.display());
            if tail.is_empty() {
                println!("[HeyDive] No local logs yet.");
            } else {
                println!("{}", tail);
            }
            return;
        }

        if is_doctor {
            let cfg = config::load_config();
            let key_path = config::active_credential_path();
            let log_path = logger::log_file_path();
            let report = json!({
                "ok": true,
                "app": "HeyDive",
                "platform": env::consts::OS,
                "arch": env::consts::ARCH,
                "version": config::VERSION,
                "provider": cfg.provider,
                "mode": cfg.mode,
                "voice": cfg.voice,
                "dictation_hotkey": "Alt+D",
                "endpoint": cfg.endpoint,
                "fallback_endpoints": config::fallback_endpoints(&cfg.endpoint),
                "signaling_url": format!("{}/v1/skydive/sessions", cfg.endpoint),
                "realtime_sd_url": format!("{}/v1/realtime/sd", cfg.endpoint),
                "credential_configured": config::has_credential(),
                "credential_path": key_path.to_string_lossy(),
                "config_dir": config::config_dir().to_string_lossy(),
                "log_path": log_path.to_string_lossy(),
                "subsystems": {
                    "overlay_affinity_flag": overlay::WDA_EXCLUDE_FROM_CAPTURE,
                    "synthetic_input_tag": input::SYNTHETIC_EXTRA_INFO_TAG,
                    "courtesy_quiet_ms": input::COURTESY_QUIET_MS,
                    "capture_default_fps": capture::CaptureSpec::default().target_fps,
                    "max_active_callout_cards": overlay::MAX_ACTIVE_CARDS
                }
            });
            println!("{}", serde_json::to_string_pretty(&report).unwrap());
            return;
        }
    }

    enable_per_monitor_dpi_v2();

    update::clean_up();

    let single_instance_guard = match acquire_single_instance_mutex() {
        Some(g) => g,
        None => {
            wake_existing_capsule_window();
            return;
        }
    };

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(r) => r,
        Err(e) => {
            logger::error("runtime.init_failed", &[("error", &e.to_string())]);
            return;
        }
    };

    match capsule::run_desktop_app(rt) {
        Ok(Some(update)) => {
            drop(single_instance_guard);
            update::install_and_restart(&update);
        }
        Ok(None) => {}
        Err(e) => logger::error("app.fatal", &[("error", &e)]),
    }
}

#[cfg(windows)]
fn attach_parent_console_if_available() {
    use windows::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows::Win32::System::Console::{
        AttachConsole, GetStdHandle, ATTACH_PARENT_PROCESS, STD_OUTPUT_HANDLE,
    };
    unsafe {
        // When stdout is already redirected (e.g. PowerShell `$x = & HeyDive.exe --doctor`),
        // STD_OUTPUT_HANDLE is already a valid pipe/file handle — do not clobber it with AttachConsole.
        let has_valid_stdout = GetStdHandle(STD_OUTPUT_HANDLE)
            .map(|h| !h.is_invalid() && h != INVALID_HANDLE_VALUE && !h.0.is_null())
            .unwrap_or(false);
        if !has_valid_stdout {
            let _ = AttachConsole(ATTACH_PARENT_PROCESS);
        }
    }
}

#[cfg(not(windows))]
fn attach_parent_console_if_available() {}

#[cfg(windows)]
fn enable_per_monitor_dpi_v2() {
    use windows::Win32::UI::HiDpi::{
        SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
    };
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

#[cfg(not(windows))]
fn enable_per_monitor_dpi_v2() {}

#[cfg(windows)]
struct SingleInstanceGuard(windows::Win32::Foundation::HANDLE);

#[cfg(windows)]
impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        use windows::Win32::Foundation::CloseHandle;
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

#[cfg(windows)]
fn acquire_single_instance_mutex() -> Option<SingleInstanceGuard> {
    use windows::core::w;
    use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
    use windows::Win32::System::Threading::CreateMutexW;

    unsafe {
        let handle = CreateMutexW(None, false, w!("Local\\HeyDiveDesktopSingleton")).ok()?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            let _ = windows::Win32::Foundation::CloseHandle(handle);
            return None;
        }
        Some(SingleInstanceGuard(handle))
    }
}

#[cfg(not(windows))]
fn acquire_single_instance_mutex() -> Option<()> {
    Some(())
}

#[cfg(windows)]
fn wake_existing_capsule_window() {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{LPARAM, WPARAM};
    use windows::Win32::UI::WindowsAndMessaging::{FindWindowW, PostMessageW};

    let cls: Vec<u16> = OsStr::new(capsule::CAPSULE_CLASS_NAME)
        .encode_wide()
        .chain(Some(0))
        .collect();
    unsafe {
        if let Ok(hwnd) = FindWindowW(PCWSTR(cls.as_ptr()), PCWSTR::null()) {
            if !hwnd.0.is_null() {
                let _ = PostMessageW(hwnd, capsule::WM_WAKE_EXISTING, WPARAM(0), LPARAM(0));
            }
        }
    }
}

#[cfg(not(windows))]
fn wake_existing_capsule_window() {}
