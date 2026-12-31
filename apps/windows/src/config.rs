use serde::{Deserialize, Serialize};
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

pub const VERSION: &str = "0.7.0";
pub const DEFAULT_ENDPOINT: &str = "https://cn.heydive.work";
/// The site whose account signs in.
pub const DEFAULT_SITE: &str = "https://heyroute.cn";
pub const DEFAULT_PROVIDER: &str = "heyroute-realtime-v1";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VoiceOption {
    pub id: &'static str,
    pub name: &'static str,
    pub desc: &'static str,
}

pub const CURATED_VOICES: &[VoiceOption] = &[
    VoiceOption {
        id: "marin",
        name: "Marin",
        desc: "明亮自然 · 官方默认",
    },
    VoiceOption {
        id: "cove",
        name: "Cove",
        desc: "沉稳温和 · 适合长聊",
    },
    VoiceOption {
        id: "shimmer",
        name: "Shimmer",
        desc: "清澈轻盈 · 响应灵动",
    },
    VoiceOption {
        id: "ash",
        name: "Ash",
        desc: "低沉磁性 · 质感克制",
    },
    VoiceOption {
        id: "coral",
        name: "Coral",
        desc: "活泼亲切 · 节奏轻快",
    },
    VoiceOption {
        id: "sage",
        name: "Sage",
        desc: "理性平和 · 条理清晰",
    },
    VoiceOption {
        id: "echo",
        name: "Echo",
        desc: "干练均衡 · 商务感强",
    },
    VoiceOption {
        id: "alloy",
        name: "Alloy",
        desc: "中性经典 · 通用百搭",
    },
];

pub const DOMESTIC_SIGNALING_POOL: &[&str] = &[
    "https://cn.heydive.work",
    "https://cn.heydive.shop",
    "https://cn.heydive.icu",
    "https://cn.heydive.fun",
    "https://cn.nordunit.cloud",
];

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "lowercase")]
pub enum SessionMode {
    #[default]
    Screen,
    Voice,
}

fn default_voice() -> String {
    "marin".to_string()
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HeyDiveConfig {
    #[serde(default = "default_endpoint")]
    pub endpoint: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub mode: SessionMode,
    #[serde(default = "default_voice")]
    pub voice: String,
    #[serde(default)]
    pub captions_enabled: bool,
    #[serde(default = "default_true")]
    pub global_hotkey_enabled: bool,
    /// Only written to config.json by hand, for local development.
    #[serde(default = "default_site", skip_serializing_if = "is_default_site")]
    pub site: String,
}

fn default_site() -> String {
    DEFAULT_SITE.to_string()
}

fn is_default_site(site: &String) -> bool {
    site == DEFAULT_SITE
}

impl Default for HeyDiveConfig {
    fn default() -> Self {
        Self {
            endpoint: DEFAULT_ENDPOINT.to_string(),
            provider: DEFAULT_PROVIDER.to_string(),
            mode: SessionMode::Screen,
            voice: default_voice(),
            captions_enabled: false,
            global_hotkey_enabled: true,
            site: default_site(),
        }
    }
}

/// Resolve HeyDive configuration directory using dual-path priority:
/// 1. `%USERPROFILE%\.config\heydive` if `credential.key` or `config.json` already exists there.
/// 2. `%APPDATA%\HeyDive` if `credential.key` or `config.json` already exists there.
/// 3. Default to `%USERPROFILE%\.config\heydive` for first-time creation.
pub fn resolve_config_dir(user_profile: Option<&Path>, appdata: Option<&Path>) -> PathBuf {
    let dot_config = user_profile
        .map(|p| p.join(".config").join("heydive"))
        .unwrap_or_else(|| PathBuf::from(".config").join("heydive"));

    if has_config_artifacts(&dot_config) {
        return dot_config;
    }

    if let Some(ad) = appdata {
        let appdata_dir = ad.join("HeyDive");
        if has_config_artifacts(&appdata_dir) {
            return appdata_dir;
        }
    }

    dot_config
}

fn has_config_artifacts(dir: &Path) -> bool {
    dir.join("credential.key").is_file() || dir.join("config.json").is_file()
}

pub fn config_dir() -> PathBuf {
    let user_profile = env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    let appdata = env::var("APPDATA")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from);
    resolve_config_dir(user_profile.as_deref(), appdata.as_deref())
}

fn heyroute_compat_dir() -> Option<PathBuf> {
    env::var("USERPROFILE")
        .or_else(|_| env::var("HOME"))
        .ok()
        .filter(|s| !s.trim().is_empty())
        .map(|h| PathBuf::from(h).join(".config").join("heyroute"))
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
    for prefix in ["http+heydive-v1://", "http+skydive-v1://"] {
        if s.to_ascii_lowercase().starts_with(prefix) {
            s = format!("http://{}", &s[prefix.len()..]);
            break;
        }
    }
    if !s.to_ascii_lowercase().starts_with("https://")
        && !s.to_ascii_lowercase().starts_with("http://")
    {
        s = format!("https://{}", s);
    }
    if let Some(idx) = s.find(['?', '#']) {
        s.truncate(idx);
    }
    let suffixes = [
        "/v1/realtime/sd",
        "/realtime/sd",
        "/v1/skydive/sessions",
        "/skydive/sessions",
        "/v1/realtime",
        "/v1/live",
        "/v1",
    ];
    let mut changed = true;
    while changed {
        changed = false;
        while s.ends_with('/') {
            s.pop();
            changed = true;
        }
        for suffix in suffixes {
            if s.to_ascii_lowercase().ends_with(suffix) {
                let new_len = s.len() - suffix.len();
                s.truncate(new_len);
                changed = true;
                break;
            }
        }
    }
    if s.is_empty() {
        DEFAULT_ENDPOINT.to_string()
    } else {
        s
    }
}

/// Strip surrounding whitespace, newlines, optional quotes, and accidental `Bearer ` prefix.
pub fn normalize_key(raw: &str) -> String {
    let mut k = raw.trim().to_string();
    if k.len() >= 7 && k[..7].eq_ignore_ascii_case("bearer ") {
        k = k[7..].trim().to_string();
    }
    if (k.starts_with('"') && k.ends_with('"') && k.len() >= 2)
        || (k.starts_with('\'') && k.ends_with('\'') && k.len() >= 2)
    {
        k = k[1..k.len() - 1].trim().to_string();
    }
    if k.len() >= 7 && k[..7].eq_ignore_ascii_case("bearer ") {
        k = k[7..].trim().to_string();
    }
    k
}

fn cli_arg_value(flag: &str) -> Option<String> {
    let args: Vec<String> = env::args().collect();
    for i in 0..args.len() {
        if args[i] == flag {
            if let Some(val) = args.get(i + 1) {
                let trimmed = val.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_string());
                }
            }
        }
        let prefix = format!("{}=", flag);
        if let Some(rest) = args[i].strip_prefix(&prefix) {
            let trimmed = rest.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn is_loopback_endpoint(raw: &str) -> bool {
    let norm = normalize_endpoint(raw).to_ascii_lowercase();
    norm.starts_with("http://127.0.0.1")
        || norm.starts_with("https://127.0.0.1")
        || norm.starts_with("http://localhost")
        || norm.starts_with("https://localhost")
}

/// Build deduplicated ordered failover candidate list starting with the configured endpoint,
/// followed by the 5 domestic signaling lines (loopback endpoints stay isolated).
pub fn fallback_endpoints(primary: &str) -> Vec<String> {
    let norm_primary = normalize_endpoint(primary);
    if is_loopback_endpoint(&norm_primary) {
        return vec![norm_primary];
    }
    let mut out = vec![norm_primary.clone()];
    for &candidate in DOMESTIC_SIGNALING_POOL {
        if candidate != norm_primary && !out.iter().any(|existing| existing == candidate) {
            out.push(candidate.to_string());
        }
    }
    out
}

pub fn load_config() -> HeyDiveConfig {
    let mut cfg = load_disk_config();
    if let Some(ep) = cli_arg_value("--endpoint") {
        cfg.endpoint = normalize_endpoint(&ep);
    }
    if let Some(m) = cli_arg_value("--mode") {
        match m.to_ascii_lowercase().as_str() {
            "voice" => cfg.mode = SessionMode::Voice,
            "screen" => cfg.mode = SessionMode::Screen,
            _ => {}
        }
    }
    if let Some(v) = cli_arg_value("--voice") {
        let norm = v.trim().to_ascii_lowercase();
        if !norm.is_empty() {
            cfg.voice = norm;
        }
    }
    cfg
}

fn default_endpoint() -> String {
    DEFAULT_ENDPOINT.to_string()
}

fn load_disk_config() -> HeyDiveConfig {
    let primary = config_dir().join("config.json");
    if let Ok(raw) = fs::read_to_string(&primary) {
        // Notepad may have saved it with a byte order mark.
        if let Ok(mut cfg) = serde_json::from_str::<HeyDiveConfig>(raw.trim_start_matches('\u{feff}')) {
            cfg.endpoint = normalize_endpoint(&cfg.endpoint);
            let site = cfg.site.trim().trim_end_matches('/');
            cfg.site = if site.starts_with("https://") || site.starts_with("http://127.0.0.1:") {
                site.to_string()
            } else {
                default_site()
            };
            if cfg.provider.trim().is_empty() {
                cfg.provider = DEFAULT_PROVIDER.to_string();
            }
            return cfg;
        }
    }
    if let Some(compat) = heyroute_compat_dir().map(|d| d.join("skydive.json")) {
        if let Ok(raw) = fs::read_to_string(&compat) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                if let Some(ep) = v.get("endpoint").and_then(|e| e.as_str()) {
                    return HeyDiveConfig {
                        endpoint: normalize_endpoint(ep),
                        provider: DEFAULT_PROVIDER.to_string(),
                        mode: SessionMode::Screen,
                        voice: default_voice(),
                        captions_enabled: false,
                        global_hotkey_enabled: true,
                        site: default_site(),
                    };
                }
            }
        }
    }
    HeyDiveConfig::default()
}

pub fn load_api_key() -> String {
    let primary = config_dir().join("credential.key");
    if let Ok(raw) = fs::read_to_string(&primary) {
        let k = normalize_key(&raw);
        if !k.is_empty() {
            return k;
        }
    }
    if let Some(compat) = heyroute_compat_dir().map(|d| d.join("skydive.key")) {
        if let Ok(raw) = fs::read_to_string(&compat) {
            let k = normalize_key(&raw);
            if !k.is_empty() {
                return k;
            }
        }
    }
    String::new()
}

pub fn active_credential_path() -> PathBuf {
    let primary = config_dir().join("credential.key");
    if primary.is_file() {
        return primary;
    }
    if let Some(compat) = heyroute_compat_dir().map(|d| d.join("skydive.key")) {
        if compat.is_file() {
            return compat;
        }
    }
    primary
}

pub fn has_credential() -> bool {
    !load_api_key().is_empty()
}

pub fn save_mode(mode: SessionMode) -> std::io::Result<()> {
    let dir = config_dir();
    fs::create_dir_all(&dir)?;
    let mut cfg = load_disk_config();
    cfg.mode = mode;
    let cfg_path = dir.join("config.json");
    let json = serde_json::to_string_pretty(&cfg)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
    fs::write(cfg_path, json)
}

pub fn save_voice(voice: &str) -> std::io::Result<()> {
    let norm = voice.trim().to_ascii_lowercase();
    let valid = CURATED_VOICES
        .iter()
        .find(|v| v.id == norm)
        .map(|v| v.id)
        .unwrap_or("marin");
    let dir = config_dir();
    fs::create_dir_all(&dir)?;
    let mut cfg = load_disk_config();
    cfg.voice = valid.to_string();
    let cfg_path = dir.join("config.json");
    let json = serde_json::to_string_pretty(&cfg)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
    fs::write(cfg_path, json)
}

pub fn save_credentials(endpoint: Option<&str>, api_key: &str) -> std::io::Result<()> {
    let dir = config_dir();
    fs::create_dir_all(&dir)?;

    let mut cfg = load_disk_config();
    if let Some(ep) = endpoint {
        if !ep.trim().is_empty() {
            cfg.endpoint = normalize_endpoint(ep);
        }
    }
    let cfg_path = dir.join("config.json");
    let json = serde_json::to_string_pretty(&cfg)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
    fs::write(cfg_path, json)?;

    let clean_key = normalize_key(api_key);
    if !clean_key.is_empty() {
        let key_path = dir.join("credential.key");
        fs::write(key_path, format!("{}\n", clean_key))?;
    }
    Ok(())
}

/// Stores a key issued by the browser sign-in. A key must not be sent to a gateway that did not issue it,
/// so an address outside HeyRoute goes back to the default one.
pub fn save_signed_in_key(key: &str) -> std::io::Result<()> {
    let endpoint = load_disk_config().endpoint;
    save_credentials((!is_heyroute_endpoint(&endpoint)).then_some(DEFAULT_ENDPOINT), key)
}

fn is_heyroute_endpoint(endpoint: &str) -> bool {
    let host = endpoint.split_once("://").map_or(endpoint, |(_, rest)| rest);
    let host = host.split(['/', ':']).next().unwrap_or_default().to_ascii_lowercase();
    DOMESTIC_SIGNALING_POOL.contains(&endpoint)
        || ["127.0.0.1", "localhost"].contains(&host.as_str())
        || ["heyroute.cn", "heyroute.net", "heyroute.ai"]
            .iter()
            .any(|domain| host == *domain || host.strip_suffix(domain).is_some_and(|sub| sub.ends_with('.')))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn a_hand_written_config_may_leave_fields_out() {
        let cfg: HeyDiveConfig = serde_json::from_str(r#"{"endpoint":"https://gateway.example.com"}"#).unwrap();
        assert_eq!(cfg.endpoint, "https://gateway.example.com");
        let cfg: HeyDiveConfig = serde_json::from_str(r#"{"voice":"cedar"}"#).unwrap();
        assert_eq!((cfg.endpoint.as_str(), cfg.voice.as_str()), (DEFAULT_ENDPOINT, "cedar"));
    }

    #[test]
    fn a_signed_in_key_only_goes_to_heyroute() {
        for good in ["https://cn.heydive.work", "https://heyroute.cn", "https://api.heyroute.net", "http://127.0.0.1:3100"] {
            assert!(is_heyroute_endpoint(good), "{good}");
        }
        for bad in ["https://gateway.example.com", "https://notheyroute.cn", "https://heyroute.cn.example.com", "https://user@example.com"] {
            assert!(!is_heyroute_endpoint(bad), "{bad}");
        }
    }

    fn make_temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = env::temp_dir().join(format!("heydive_test_{}_{}", tag, nanos));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn test_dual_path_config_dir_priority() {
        let base = make_temp_dir("dual_path");
        let user_profile = base.join("profile");
        let appdata = base.join("appdata");
        fs::create_dir_all(&user_profile).unwrap();
        fs::create_dir_all(&appdata).unwrap();

        // Neither exists -> defaults to %USERPROFILE%\.config\heydive
        let default_dir = resolve_config_dir(Some(&user_profile), Some(&appdata));
        assert_eq!(default_dir, user_profile.join(".config").join("heydive"));

        // Only APPDATA\HeyDive exists -> picks APPDATA\HeyDive
        let ad_heydive = appdata.join("HeyDive");
        fs::create_dir_all(&ad_heydive).unwrap();
        fs::write(ad_heydive.join("credential.key"), "placeholder\n").unwrap();
        let picked_ad = resolve_config_dir(Some(&user_profile), Some(&appdata));
        assert_eq!(picked_ad, ad_heydive);

        // Both exist -> prefers %USERPROFILE%\.config\heydive
        let dot_heydive = user_profile.join(".config").join("heydive");
        fs::create_dir_all(&dot_heydive).unwrap();
        fs::write(dot_heydive.join("config.json"), "{}").unwrap();
        let picked_dot = resolve_config_dir(Some(&user_profile), Some(&appdata));
        assert_eq!(picked_dot, dot_heydive);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn test_normalize_endpoint_and_five_line_failover() {
        assert_eq!(
            normalize_endpoint("https+heydive-v1://cn.heydive.work/v1/realtime/sd/"),
            "https://cn.heydive.work"
        );
        assert_eq!(
            normalize_endpoint("cn.heydive.shop/v1/skydive/sessions"),
            "https://cn.heydive.shop"
        );
        assert_eq!(
            normalize_endpoint("https://cn.heydive.work/v1/skydive/sessions/v1/?foo=bar#baz"),
            "https://cn.heydive.work"
        );
        assert_eq!(
            normalize_endpoint("https://cn.heydive.work/v1/realtime/sd#frag"),
            "https://cn.heydive.work"
        );
        assert_eq!(normalize_endpoint("   "), DEFAULT_ENDPOINT);

        let list = fallback_endpoints("https://custom.example.com/v1");
        assert_eq!(list.len(), 6);
        assert_eq!(list[0], "https://custom.example.com");
        assert_eq!(list[1], "https://cn.heydive.work");
        assert_eq!(list[5], "https://cn.nordunit.cloud");

        let dedup = fallback_endpoints("https://cn.heydive.icu/");
        assert_eq!(dedup.len(), 5);
        assert_eq!(dedup[0], "https://cn.heydive.icu");
        assert_eq!(dedup[1], "https://cn.heydive.work");
    }

    #[test]
    fn test_normalize_key_strips_bearer_and_quotes() {
        assert_eq!(
            normalize_key("  Bearer \"demo_token_123456\" \r\n"),
            "demo_token_123456"
        );
        assert_eq!(
            normalize_key("'bearer demo_token_abcdef'"),
            "demo_token_abcdef"
        );
    }
}
