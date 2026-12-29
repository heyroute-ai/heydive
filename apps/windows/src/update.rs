//! One-click updating. Mirrors the macOS updater (`AppUpdater.swift`): the same signed `latest.json`,
//! the same sources, and the same rule that a version which does not come up is replaced by the old one.

use crate::{config, logger};
use base64::{engine::general_purpose::STANDARD as BASE64, Engine};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// Ed25519 key that signs `latest.json` (scripts/make-update-manifest.mjs). Empty turns updating off.
/// The environment variables are read at build time, for the end-to-end test only.
const PUBLIC_KEY: &str = match option_env!("HEYDIVE_TEST_UPDATE_KEY") {
    Some(key) => key,
    None => "FIuLeuVEnZKxYwrxoCcJqKkDjH9zj5HtMUAedlojcf0=",
};
const TEST_BASE: Option<&str> = option_env!("HEYDIVE_TEST_UPDATE_BASE");
const MIRRORS: &[&str] = &["work", "shop", "icu", "fun"];
const GITHUB: &str = "https://github.com/heyroute-ai/heydive/releases";
const PLATFORM: &str = "windows-x86_64";
const NEW_EXE: &str = "HeyDive.exe";
/// How long a new version has to report that it runs.
const HEALTH_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Release {
    pub version: String,
    name: String,
    sha256: String,
    size: usize,
}

/// A checked new version, unpacked next to the running one.
#[derive(Debug, Clone)]
pub struct Prepared {
    pub version: String,
    sha256: String,
    work: PathBuf,
    staged: PathBuf,
}

pub fn enabled() -> bool {
    !PUBLIC_KEY.is_empty()
}

fn bases() -> Vec<String> {
    match TEST_BASE {
        Some(base) => vec![format!("{base}/down"), base.to_string()],
        None => MIRRORS
            .iter()
            .map(|d| format!("https://dl.heydive.{d}/releases"))
            .collect(),
    }
}

fn manifest_urls() -> Vec<String> {
    let mut urls: Vec<String> = bases().iter().map(|b| format!("{b}/latest.json")).collect();
    if TEST_BASE.is_none() {
        urls.push(format!("{GITHUB}/latest/download/latest.json"));
    }
    urls
}

fn package_urls(r: &Release) -> Vec<String> {
    let mut urls: Vec<String> = bases()
        .iter()
        .map(|b| format!("{b}/v{}/{}", r.version, r.name))
        .collect();
    if TEST_BASE.is_none() {
        urls.push(format!("{GITHUB}/download/v{}/{}", r.version, r.name));
    }
    urls
}

/// For people whose copy cannot replace itself.
pub fn manual_download_url(r: &Release) -> String {
    package_urls(r).swap_remove(0)
}

/// `None` unless the text is exactly three dot-separated numbers.
fn parse_version(s: &str) -> Option<[u32; 3]> {
    let parts: Vec<u32> = s
        .split('.')
        .map(|p| p.parse().ok().filter(|_| p.bytes().all(|b| b.is_ascii_digit())))
        .collect::<Option<_>>()?;
    parts.try_into().ok()
}

fn is_newer(a: &str, b: &str) -> bool {
    matches!((parse_version(a), parse_version(b)), (Some(a), Some(b)) if a > b)
}

/// Reads `latest.json`. Nothing in it is looked at before the signature has been checked.
fn verify_manifest(data: &[u8], public_key: &str) -> Option<Release> {
    #[derive(Deserialize)]
    struct Envelope {
        payload: String,
        signature: String,
    }
    #[derive(Deserialize)]
    struct File {
        name: String,
        sha256: String,
        size: usize,
    }
    #[derive(Deserialize)]
    struct Payload {
        version: String,
        files: HashMap<String, File>,
    }
    let envelope: Envelope = serde_json::from_slice(data).ok()?;
    let payload = BASE64.decode(envelope.payload).ok()?;
    let signature = BASE64.decode(envelope.signature).ok()?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, BASE64.decode(public_key).ok()?)
        .verify(&payload, &signature)
        .ok()?;
    let mut payload: Payload = serde_json::from_slice(&payload).ok()?;
    parse_version(&payload.version)?;
    let file = payload.files.remove(PLATFORM)?;
    if file.name.contains(['/', '\\']) {
        return None;
    }
    Some(Release {
        version: payload.version,
        name: file.name,
        sha256: file.sha256,
        size: file.size,
    })
}

async fn get(url: &str, timeout: Duration) -> Option<Vec<u8>> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    let client = CLIENT.get_or_init(reqwest::Client::new);
    let request = client.get(url).header("Cache-Control", "no-cache").timeout(timeout);
    let response = request.send().await.ok()?.error_for_status().ok()?;
    Some(response.bytes().await.ok()?.to_vec())
}

/// Asks every source at once and takes the highest version, so one stale mirror cannot hide a release.
/// Fails only when no source gave a valid answer. `None` means this copy is up to date.
pub async fn check() -> Result<Option<Release>, String> {
    let answers = manifest_urls().into_iter().map(|url| async move {
        verify_manifest(&get(&url, Duration::from_secs(8)).await?, PUBLIC_KEY)
    });
    futures_util::future::join_all(answers)
        .await
        .into_iter()
        .flatten()
        .max_by_key(|r| parse_version(&r.version))
        .map(|best| Some(best).filter(|r| is_newer(&r.version, config::VERSION)))
        .ok_or_else(|| "no_valid_manifest".to_string())
}

fn install_dir() -> Option<PathBuf> {
    Some(std::env::current_exe().ok()?.parent()?.to_path_buf())
}

/// Whether the folder this copy runs from can be written to.
pub fn can_replace() -> bool {
    let Some(probe) = install_dir().map(|d| d.join(".heydive-write-test")) else {
        return false;
    };
    let ok = fs::write(&probe, b"").is_ok();
    let _ = fs::remove_file(&probe);
    ok
}

/// Downloads, checks and unpacks the release next to the installed program, and test-runs it.
pub async fn prepare(release: &Release) -> Result<Prepared, String> {
    let mut archive = None;
    for url in package_urls(release) {
        archive = get(&url, Duration::from_secs(120)).await.filter(|d| {
            d.len() == release.size && format!("{:x}", Sha256::digest(d)) == release.sha256
        });
        if archive.is_some() {
            break;
        }
    }
    let archive = archive.ok_or("download_failed")?;
    let work = install_dir().ok_or("no_install_dir")?.join(".heydive-update");
    let _ = fs::remove_dir_all(&work);
    let result = unpack(&archive, &work, &release.version);
    if result.is_err() {
        let _ = fs::remove_dir_all(&work);
    }
    Ok(Prepared {
        version: release.version.clone(),
        sha256: release.sha256.clone(),
        staged: result?,
        work,
    })
}

fn unpack(archive: &[u8], work: &Path, version: &str) -> Result<PathBuf, String> {
    let err = |e: std::io::Error| e.kind().to_string();
    fs::create_dir_all(work).map_err(err)?;
    let zip = work.join("package.zip");
    fs::write(&zip, archive).map_err(err)?;
    // Ships with Windows since 10 1803 and reads zip files. The full path keeps another `tar` on PATH out.
    let tar = std::env::var_os("SystemRoot")
        .map(|root| Path::new(&root).join("System32").join("tar.exe"))
        .unwrap_or_else(|| PathBuf::from("tar"));
    let status = quiet(&tar).arg("-xf").arg(&zip).arg("-C").arg(work).status().map_err(err)?;
    if !status.success() {
        return Err("unpack_failed".into());
    }
    let staged = work.join(NEW_EXE);
    let report = quiet(&staged)
        .arg("--doctor")
        .stdout(Stdio::piped())
        .output()
        .map_err(err)?;
    let report: serde_json::Value = serde_json::from_slice(&report.stdout).map_err(|_| "doctor_failed")?;
    if report["ok"] != true || report["version"] != version {
        return Err("unexpected_program".into());
    }
    Ok(staged)
}

fn quiet(program: &Path) -> Command {
    let mut command = Command::new(program);
    command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    command
}

fn marker_path() -> PathBuf {
    config::config_dir().join(".update-ok")
}

/// Tells the version that started us that this one runs. Without it the old version is put back.
pub fn confirm_healthy() {
    let _ = fs::create_dir_all(config::config_dir());
    let _ = fs::write(marker_path(), config::VERSION);
}

/// Removes what an update left behind. The old program can only go once its process has ended.
pub fn clean_up() {
    let Ok(exe) = std::env::current_exe() else { return };
    let old = old_path(&exe);
    if !old.exists() {
        return;
    }
    std::thread::spawn(move || {
        for _ in 0..40 {
            if fs::remove_file(&old).is_ok() {
                return;
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    });
}

fn old_path(exe: &Path) -> PathBuf {
    exe.with_extension("old.exe")
}

/// Runs in the old version after its window is gone and it no longer holds the single-instance lock.
pub fn install_and_restart(update: &Prepared) {
    let Ok(exe) = std::env::current_exe() else { return };
    let start = |arg: &str| Command::new(&exe).arg(arg).spawn();
    let result = swap(&exe, &update.staged, &marker_path(), HEALTH_TIMEOUT, || start("--updated"));
    let _ = fs::remove_dir_all(&update.work);
    match result {
        Ok(()) => {
            // The install guide compares this record to decide whether it has to reinstall.
            let record = config::config_dir().join("installed-windows.sha256");
            let _ = fs::write(record, &update.sha256);
        }
        Err(e) => {
            logger::error("update.rolled_back", &[("version", &update.version), ("error", &e)]);
            let _ = start("--update-failed");
        }
    }
}

/// Puts `staged` in place of `exe`, starts it and waits for `marker`. Every error path leaves the
/// original program at `exe`. Windows lets a running program be renamed, but not deleted.
fn swap(
    exe: &Path,
    staged: &Path,
    marker: &Path,
    timeout: Duration,
    start: impl Fn() -> std::io::Result<Child>,
) -> Result<(), String> {
    let old = old_path(exe);
    let _ = fs::remove_file(marker);
    let _ = fs::remove_file(&old);
    fs::rename(exe, &old).map_err(|e| format!("move_old: {}", e.kind()))?;
    let outcome = fs::rename(staged, exe)
        .and_then(|_| start())
        .map_err(|e| format!("start_new: {}", e.kind()))
        .and_then(|child| wait_healthy(child, marker, timeout));
    let _ = fs::remove_file(marker);
    if outcome.is_err() {
        // A program that was just killed can stay locked for a moment.
        for _ in 0..50 {
            let _ = fs::remove_file(exe);
            if !exe.exists() && fs::rename(&old, exe).is_ok() {
                break;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }
    outcome
}

fn wait_healthy(mut child: Child, marker: &Path, timeout: Duration) -> Result<(), String> {
    let started = Instant::now();
    while started.elapsed() < timeout {
        if marker.exists() {
            return Ok(());
        }
        if let Ok(Some(status)) = child.try_wait() {
            return Err(format!("new_version_exited: {status}"));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let _ = child.kill();
    let _ = child.wait();
    Err("new_version_not_responding".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    fn manifest(key: &Ed25519KeyPair, payload: &str) -> Vec<u8> {
        let signature = key.sign(payload.as_bytes());
        serde_json::to_vec(&serde_json::json!({
            "payload": BASE64.encode(payload),
            "signature": BASE64.encode(signature.as_ref()),
        }))
        .unwrap()
    }

    fn payload(version: &str, name: &str) -> String {
        format!(r#"{{"version":"{version}","files":{{"windows-x86_64":{{"name":"{name}","sha256":"ab","size":3}}}}}}"#)
    }

    #[test]
    fn only_correctly_signed_manifests_are_accepted() {
        let key = Ed25519KeyPair::from_seed_unchecked(&[7; 32]).unwrap();
        let other = Ed25519KeyPair::from_seed_unchecked(&[8; 32]).unwrap();
        let public = BASE64.encode(key.public_key().as_ref());
        let good = manifest(&key, &payload("1.2.10", "a.zip"));
        assert_eq!(verify_manifest(&good, &public).unwrap().version, "1.2.10");
        assert!(verify_manifest(&good, "").is_none());
        assert!(verify_manifest(&manifest(&other, &payload("1.2.10", "a.zip")), &public).is_none());
        assert!(verify_manifest(&manifest(&key, &payload("1.2", "a.zip")), &public).is_none());
        assert!(verify_manifest(&manifest(&key, &payload("1.2.3", "..\\\\a.zip")), &public).is_none());
        let mut changed: serde_json::Value = serde_json::from_slice(&good).unwrap();
        changed["payload"] = BASE64.encode(payload("9.9.9", "a.zip")).into();
        assert!(verify_manifest(changed.to_string().as_bytes(), &public).is_none());
    }

    #[test]
    fn versions_compare_as_numbers() {
        assert!(is_newer("0.10.0", "0.9.9"));
        assert!(!is_newer("0.4.2", "0.4.2"));
        assert!(!is_newer("0.4.1", "0.4.2"));
        assert!(!is_newer("1.0", "0.4.2"));
        assert!(!is_newer("+1.0.0", "0.4.2"));
    }

    /// Not a test of its own: copies of this test program stand in for HeyDive in `swap_*`.
    #[test]
    fn stand_in() {
        match std::env::var("HEYDIVE_STAND_IN").as_deref() {
            Ok("healthy") => fs::write(std::env::var("HEYDIVE_MARKER").unwrap(), "x").unwrap(),
            Ok("hangs") => std::thread::sleep(Duration::from_secs(60)),
            Ok("crashes") => std::process::exit(3),
            _ => {}
        }
    }

    /// Replaces a program that is running at that moment. Returns the result and which file ended up in place.
    fn run_swap(behavior: &str) -> (Result<(), String>, &'static str, bool) {
        let dir = std::env::temp_dir().join(format!("heydive-swap-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        let (exe, staged, marker) = (dir.join("App.exe"), dir.join("new.exe"), dir.join("ok"));
        let me = std::env::current_exe().unwrap();
        fs::copy(&me, &exe).unwrap();
        fs::copy(&me, &staged).unwrap();
        // Tell the two apart by length; trailing bytes do not matter to the loader.
        let mut bytes = fs::read(&staged).unwrap();
        bytes.extend_from_slice(b"new!");
        fs::write(&staged, bytes).unwrap();
        let new_len = fs::metadata(&staged).unwrap().len();
        let stand_in = |program: &Path, behavior: &str| {
            quiet(program)
                .args(["--exact", "update::tests::stand_in"])
                .env("HEYDIVE_STAND_IN", behavior)
                .env("HEYDIVE_MARKER", &marker)
                .spawn()
        };
        let mut running = stand_in(&exe, "hangs").unwrap();
        std::thread::sleep(Duration::from_millis(300));
        let result = swap(&exe, &staged, &marker, Duration::from_secs(4), || stand_in(&exe, behavior));
        let in_place = if fs::metadata(&exe).unwrap().len() == new_len { "new" } else { "old" };
        let marker_left = marker.exists();
        let _ = running.kill();
        let _ = running.wait();
        let _ = fs::remove_dir_all(&dir);
        (result, in_place, marker_left)
    }

    #[test]
    fn swap_keeps_a_version_that_comes_up() {
        assert_eq!(run_swap("healthy"), (Ok(()), "new", false));
    }

    #[test]
    fn swap_puts_the_old_version_back() {
        for behavior in ["crashes", "hangs"] {
            let (result, in_place, _) = run_swap(behavior);
            assert!(result.is_err(), "{behavior}");
            assert_eq!(in_place, "old", "{behavior}");
        }
    }
}
