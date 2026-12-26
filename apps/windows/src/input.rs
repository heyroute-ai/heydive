use std::time::{Duration, Instant};

/// Magic `dwExtraInfo` tag stamped onto synthetic `SendInput` events so Raw Input
/// physical courtesy monitoring ignores HeyDive's own injected pointer/key events.
pub const SYNTHETIC_EXTRA_INFO_TAG: usize = 0x4844_4956; // "HDIV"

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
            pointer_quiet: Duration::from_millis(650),
            keyboard_quiet: Duration::from_millis(900),
            quiet_until: None,
            guard_high_risk_apps: true,
        }
    }
}

impl CourtesyState {
    pub fn record_physical_pointer(&mut self) {
        self.quiet_until = Some(Instant::now() + self.pointer_quiet);
    }

    pub fn record_physical_key(&mut self) {
        self.quiet_until = Some(Instant::now() + self.keyboard_quiet);
    }

    pub fn is_human_active(&self) -> bool {
        self.quiet_until
            .map(|until| Instant::now() < until)
            .unwrap_or(false)
    }

    pub fn is_protected_process(&self, exe_name: &str) -> bool {
        if !self.guard_high_risk_apps {
            return false;
        }
        let lower = exe_name.to_ascii_lowercase();
        PROTECTED_WINDOWS_PROCESSES.iter().any(|p| *p == lower)
    }
}
