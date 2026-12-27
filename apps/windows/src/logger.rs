use crate::config;
use chrono::Local;
use regex::Regex;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

const MAX_LOG_BYTES: u64 = 2 * 1024 * 1024; // 2 MB rotation threshold

static WRITE_LOCK: Mutex<()> = Mutex::new(());
static SK_REGEX: OnceLock<Regex> = OnceLock::new();
static BEARER_REGEX: OnceLock<Regex> = OnceLock::new();

pub fn logs_dir() -> PathBuf {
    config::config_dir().join("logs")
}

pub fn log_file_path() -> PathBuf {
    logs_dir().join("heydive.log")
}

fn rotated_log_path() -> PathBuf {
    logs_dir().join("heydive.log.1")
}

/// Redact any API key (`sk-...`) or `Bearer <token>` before anything touches disk or stdout.
pub fn redact(raw: &str) -> String {
    let sk_re = SK_REGEX.get_or_init(|| Regex::new(r"sk-[A-Za-z0-9_-]{8,}").unwrap());
    let bearer_re = BEARER_REGEX.get_or_init(|| Regex::new(r"(?i)bearer\s+\S+").unwrap());

    let step1 = sk_re.replace_all(raw, "[REDACTED]");
    let step2 = bearer_re.replace_all(&step1, "[REDACTED]");
    step2.into_owned()
}

pub fn info(event: &str, fields: &[(&str, &str)]) {
    write_entry("INFO", event, fields);
}

pub fn warn(event: &str, fields: &[(&str, &str)]) {
    write_entry("WARN", event, fields);
}

pub fn error(event: &str, fields: &[(&str, &str)]) {
    write_entry("ERROR", event, fields);
}

fn write_entry(level: &str, event: &str, fields: &[(&str, &str)]) {
    let ts = Local::now().format("%Y-%m-%dT%H:%M:%S%.3f%:z");
    let mut kv = String::new();
    for (k, v) in fields {
        let safe_val = redact(v).replace(['\n', '\r'], " ");
        if !kv.is_empty() {
            kv.push(' ');
        }
        kv.push_str(k);
        kv.push('=');
        kv.push_str(&safe_val);
    }

    let line = if kv.is_empty() {
        format!("{} [{}] [{}]\n", ts, level, event)
    } else {
        format!("{} [{}] [{}] {}\n", ts, level, event, kv)
    };

    let _guard = WRITE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = logs_dir();
    let _ = fs::create_dir_all(&dir);
    let path = log_file_path();

    if let Ok(meta) = fs::metadata(&path) {
        if meta.len() >= MAX_LOG_BYTES {
            let rotated = rotated_log_path();
            let _ = fs::remove_file(&rotated);
            let _ = fs::rename(&path, &rotated);
        }
    }

    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&path) {
        let _ = f.write_all(line.as_bytes());
    }
}

pub fn read_recent_logs(max_lines: usize) -> (PathBuf, String) {
    let path = log_file_path();
    let content = match fs::read_to_string(&path) {
        Ok(s) => s,
        Err(_) => return (path, String::new()),
    };
    let lines: Vec<&str> = content.lines().collect();
    let start = lines.len().saturating_sub(max_lines);
    let tail = redact(&lines[start..].join("\n"));
    (path, tail)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_redact_masks_sk_and_bearer_tokens() {
        let fake_key = ["sk-", "demo_unit_test_0001"].concat();
        let sample = format!("Authorization: Bearer demo_bearer_token_999 key={} ok", fake_key);
        let masked = redact(&sample);
        assert!(!masked.contains("demo_bearer_token_999"));
        assert!(!masked.contains(&fake_key));
        assert_eq!(masked, "Authorization: [REDACTED] key=[REDACTED] ok");
    }
}
