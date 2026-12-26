use serde::{Deserialize, Serialize};
use std::env;
use std::fs;
use std::path::PathBuf;

pub const VERSION: &str = "0.1.0";
pub const DEFAULT_ENDPOINT: &str = "https://heyroute.cn";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HeyDiveConfig {
    pub endpoint: String,
    pub provider: String,
}

impl Default for HeyDiveConfig {
    fn default() -> Self {
        Self {
            endpoint: DEFAULT_ENDPOINT.to_string(),
            provider: "heyroute-realtime-v1".to_string(),
        }
    }
}

pub fn config_dir() -> PathBuf {
    if let Ok(appdata) = env::var("APPDATA") {
        if !appdata.trim().is_empty() {
            return PathBuf::from(appdata).join("HeyDive");
        }
    }
    let home = env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".config").join("heydive")
}

pub fn normalize_endpoint(raw: &str) -> String {
    let mut s = raw.trim().to_string();
    if s.is_empty() {
        return DEFAULT_ENDPOINT.to_string();
    }
    for prefix in ["https+heydive-v1://", "https+skydive-v1://"] {
        if s.to_ascii_lowercase().starts_with(prefix) {
            s = format!("https://{}", &s[prefix.len()..]);
            break;
        }
    }
    if !s.to_ascii_lowercase().starts_with("https://") && !s.to_ascii_lowercase().starts_with("http://") {
        s = format!("https://{}", s);
    }
    while s.ends_with('/') {
        s.pop();
    }
    for suffix in ["/v1/realtime/sd", "/realtime/sd", "/v1/skydive/sessions", "/v1"] {
        if s.to_ascii_lowercase().ends_with(suffix) {
            let new_len = s.len() - suffix.len();
            s.truncate(new_len);
            break;
        }
    }
    while s.ends_with('/') {
        s.pop();
    }
    if s.is_empty() {
        DEFAULT_ENDPOINT.to_string()
    } else {
        s
    }
}

pub fn load_config() -> HeyDiveConfig {
    let path = config_dir().join("config.json");
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(mut cfg) = serde_json::from_str::<HeyDiveConfig>(&raw) {
            cfg.endpoint = normalize_endpoint(&cfg.endpoint);
            return cfg;
        }
    }
    HeyDiveConfig::default()
}

pub fn has_credential() -> bool {
    let key_path = config_dir().join("credential.key");
    fs::read_to_string(key_path)
        .map(|s| !s.trim().is_empty())
        .unwrap_or(false)
}
