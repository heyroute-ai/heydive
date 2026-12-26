pub mod capture;
pub mod config;
pub mod input;
pub mod overlay;
pub mod transport;

use serde_json::json;
use std::env;

fn main() {
    let args: Vec<String> = env::args().collect();
    let cfg = config::load_config();
    let key_path = config::config_dir().join("credential.key");

    if args.iter().any(|a| a == "--doctor") {
        let report = json!({
            "ok": true,
            "app": "HeyDive",
            "platform": env::consts::OS,
            "arch": env::consts::ARCH,
            "version": config::VERSION,
            "provider": cfg.provider,
            "endpoint": cfg.endpoint,
            "signaling_url": format!("{}/v1/skydive/sessions", cfg.endpoint),
            "realtime_sd_url": format!("{}/v1/realtime/sd", cfg.endpoint),
            "credential_configured": config::has_credential(),
            "credential_path": key_path.to_string_lossy(),
            "subsystems": {
                "overlay_affinity_flag": overlay::WDA_EXCLUDE_FROM_CAPTURE,
                "synthetic_input_tag": input::SYNTHETIC_EXTRA_INFO_TAG,
                "capture_default_fps": capture::CaptureSpec::default().target_fps
            }
        });
        println!("{}", serde_json::to_string_pretty(&report).unwrap());
        return;
    }

    println!(
        "HeyDive v{} ({}) — run with `--doctor` to verify configuration.",
        config::VERSION,
        env::consts::OS
    );
}
