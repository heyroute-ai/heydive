use crate::audio::AudioPipeline;
use crate::capture::ScreenCapturePipeline;
use crate::config;
use crate::logger;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use uuid::Uuid;
use webrtc::api::interceptor_registry::register_default_interceptors;
use webrtc::api::media_engine::{MediaEngine, MIME_TYPE_H264, MIME_TYPE_OPUS};
use webrtc::api::setting_engine::SettingEngine;
use webrtc::api::APIBuilder;
use webrtc::data_channel::data_channel_init::RTCDataChannelInit;
use webrtc::data_channel::data_channel_message::DataChannelMessage;
use webrtc::data_channel::RTCDataChannel;
use webrtc::dtls::extension::extension_use_srtp::SrtpProtectionProfile;
use webrtc::dtls_transport::dtls_transport_state::RTCDtlsTransportState;
use webrtc::ice_transport::ice_connection_state::RTCIceConnectionState;
use webrtc::ice_transport::ice_server::RTCIceServer;
use webrtc::interceptor::registry::Registry;
use webrtc::peer_connection::configuration::RTCConfiguration;
use webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState;
use webrtc::peer_connection::sdp::session_description::RTCSessionDescription;
use webrtc::peer_connection::RTCPeerConnection;
use webrtc::rtp_transceiver::rtp_codec::RTCRtpCodecCapability;
use webrtc::track::track_local::track_local_static_sample::TrackLocalStaticSample;
use webrtc::track::track_local::TrackLocal;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionBootstrapRequest {
    pub platform: String,
    pub provider: String,
    pub endpoint: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone)]
pub enum TransportEvent {
    Status(String),
    IceStateChanged(String),
    PeerStateChanged(String),
    DataChannelOpen,
    SessionCreated {
        session_id: String,
        heartbeat_sec: u64,
        initial_billed_sec: u64,
    },
    Heartbeat {
        session_id: String,
        delta_sec: u64,
        total_billed_sec: u64,
        status_code: u16,
    },
    Ready,
    Disconnected {
        session_id: String,
        total_billed_sec: u64,
    },
    Error(String),
    Commands {
        updates: Vec<Value>,
        video_width: u32,
        video_height: u32,
        elapsed_us: i64,
    },
    AudioClear,
}

#[derive(Debug, Clone)]
pub struct ConnectParams {
    pub base_url: String,
    pub fallback_urls: Vec<String>,
    pub api_key: String,
    pub mic_muted: Arc<AtomicBool>,
    pub effort: String,
}

#[derive(Clone)]
pub struct RealtimeSessionHandle {
    cmd_tx: mpsc::UnboundedSender<SessionControl>,
}

enum SessionControl {
    SendText(String),
    AckCommands {
        results: Vec<Value>,
        held_modifiers: Vec<String>,
    },
    Disconnect,
}

impl RealtimeSessionHandle {
    pub fn send_text(&self, text: String) {
        let _ = self.cmd_tx.send(SessionControl::SendText(text));
    }

    pub fn acknowledge_commands(&self, results: Vec<Value>, held_modifiers: Vec<String>) {
        let _ = self.cmd_tx.send(SessionControl::AckCommands {
            results,
            held_modifiers,
        });
    }

    pub fn disconnect(&self) {
        let _ = self.cmd_tx.send(SessionControl::Disconnect);
    }
}

fn event_id() -> String {
    format!("evt_{}", Uuid::new_v4().simple())
}

fn is_retryable_status(status: u16) -> bool {
    matches!(status, 502 | 503 | 504)
}

fn parse_ice_servers(val: &Value) -> Vec<RTCIceServer> {
    let Some(arr) = val.get("ice_servers").and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut servers = Vec::new();
    for item in arr {
        let mut urls = Vec::new();
        if let Some(u) = item.get("urls") {
            if let Some(s) = u.as_str() {
                urls.push(s.to_string());
            } else if let Some(list) = u.as_array() {
                for x in list {
                    if let Some(s) = x.as_str() {
                        urls.push(s.to_string());
                    }
                }
            }
        } else if let Some(s) = item.get("url").and_then(|v| v.as_str()) {
            urls.push(s.to_string());
        }
        if urls.is_empty() {
            continue;
        }
        let username = item
            .get("username")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let credential = item
            .get("credential")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        servers.push(RTCIceServer {
            urls,
            username,
            credential,
            ..Default::default()
        });
    }
    // Preserve explicit empty ice_servers: [] (server media relay mode rewrites SDP Answer
    // candidates directly; falling back to Google/Cloudflare STUN times out on direct CN links).
    servers
}

/// Produce a redacted structural summary of an SDP offer or answer without leaking IPs or secrets.
fn summarize_sdp(sdp: &str) -> String {
    let mut has_ice_lite = false;
    let mut has_ufrag = false;
    let mut has_fingerprint = false;
    let mut host_cands = 0usize;
    let mut srflx_cands = 0usize;
    let mut relay_cands = 0usize;
    let mut other_cands = 0usize;
    let mut m_lines: Vec<String> = Vec::new();
    let mut setup_roles: Vec<String> = Vec::new();

    for raw in sdp.lines() {
        let line = raw.trim();
        if line == "a=ice-lite" {
            has_ice_lite = true;
        } else if line.starts_with("a=ice-ufrag:") {
            has_ufrag = true;
        } else if line.starts_with("a=fingerprint:") {
            has_fingerprint = true;
        } else if let Some(rest) = line.strip_prefix("m=") {
            if let Some(kind) = rest.split_whitespace().next() {
                m_lines.push(kind.to_string());
            }
        } else if let Some(role) = line.strip_prefix("a=setup:") {
            let role = role.trim().to_string();
            if !setup_roles.contains(&role) {
                setup_roles.push(role);
            }
        } else if line.starts_with("a=candidate:") {
            let fields: Vec<&str> = line.split_whitespace().collect();
            let mut ctype = "unknown";
            for i in 0..fields.len().saturating_sub(1) {
                if fields[i].eq_ignore_ascii_case("typ") {
                    ctype = fields[i + 1];
                    break;
                }
            }
            match ctype.to_ascii_lowercase().as_str() {
                "host" => host_cands += 1,
                "srflx" => srflx_cands += 1,
                "relay" => relay_cands += 1,
                _ => other_cands += 1,
            }
        }
    }

    format!(
        "m={} ice_lite={} setup={} ufrag={} fp={} cand_host={} cand_srflx={} cand_relay={} cand_other={}",
        if m_lines.is_empty() {
            "none".to_string()
        } else {
            m_lines.join(",")
        },
        has_ice_lite,
        if setup_roles.is_empty() {
            "none".to_string()
        } else {
            setup_roles.join(",")
        },
        has_ufrag,
        has_fingerprint,
        host_cands,
        srflx_cands,
        relay_cands,
        other_cands
    )
}

/// Spawn a live WebRTC realtime session on the provided Tokio runtime handle.
pub fn start_session(
    rt: &tokio::runtime::Handle,
    params: ConnectParams,
    event_cb: Arc<dyn Fn(TransportEvent) + Send + Sync>,
) -> RealtimeSessionHandle {
    let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
    rt.spawn(async move {
        run_session(params, cmd_rx, event_cb).await;
    });
    RealtimeSessionHandle { cmd_tx }
}

async fn run_session(
    params: ConnectParams,
    mut cmd_rx: mpsc::UnboundedReceiver<SessionControl>,
    emit: Arc<dyn Fn(TransportEvent) + Send + Sync>,
) {
    let http = match reqwest::Client::builder()
        .timeout(Duration::from_secs(12))
        .connect_timeout(Duration::from_secs(4))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            emit(TransportEvent::Error(format!("HTTP 客户端初始化失败: {}", e)));
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };

    let candidates = if params.fallback_urls.is_empty() {
        config::fallback_endpoints(&params.base_url)
    } else {
        params.fallback_urls.clone()
    };

    emit(TransportEvent::Status("探活线路…".to_string()));

    // 1. Multi-line ICE server discovery & failover
    let mut chosen_base = candidates
        .first()
        .cloned()
        .unwrap_or_else(|| config::DEFAULT_ENDPOINT.to_string());
    let mut ice_servers: Vec<RTCIceServer> = Vec::new();
    let mut hinted_hb_sec: u64 = 10;

    for cand in &candidates {
        let ice_url = format!("{}/v1/skydive/ice-servers", cand.trim_end_matches('/'));
        let req = http
            .get(&ice_url)
            .timeout(Duration::from_secs(4))
            .header("Authorization", format!("Bearer {}", params.api_key));

        match req.send().await {
            Ok(resp) => {
                let code = resp.status().as_u16();
                if code == 401 {
                    emit(TransportEvent::Error("API Key 无效 (401)".to_string()));
                    emit(TransportEvent::Disconnected {
                        session_id: String::new(),
                        total_billed_sec: 0,
                    });
                    return;
                }
                if code == 402 {
                    emit(TransportEvent::Error("账户余额不足 (402)".to_string()));
                    emit(TransportEvent::Disconnected {
                        session_id: String::new(),
                        total_billed_sec: 0,
                    });
                    return;
                }
                if is_retryable_status(code) {
                    logger::warn(
                        "signaling.ice_failover",
                        &[("endpoint", cand), ("status", &code.to_string())],
                    );
                    continue;
                }
                chosen_base = cand.trim_end_matches('/').to_string();
                if resp.status().is_success() {
                    if let Ok(json_val) = resp.json::<Value>().await {
                        if json_val.get("skydive_available").and_then(|v| v.as_bool()) == Some(false)
                        {
                            emit(TransportEvent::Error(
                                "当前 API Key 所在分组不支持 HeyDive 实时桌面".to_string(),
                            ));
                            emit(TransportEvent::Disconnected {
                                session_id: String::new(),
                                total_billed_sec: 0,
                            });
                            return;
                        }
                        ice_servers = parse_ice_servers(&json_val);
                        if let Some(hb) = json_val
                            .get("heartbeat_interval_sec")
                            .and_then(|v| v.as_u64())
                        {
                            if hb > 0 {
                                hinted_hb_sec = hb;
                            }
                        }
                    }
                }
                logger::info(
                    "signaling.ice_selected",
                    &[
                        ("endpoint", &chosen_base),
                        ("ice_server_count", &ice_servers.len().to_string()),
                        ("heartbeat_sec", &hinted_hb_sec.to_string()),
                    ],
                );
                break;
            }
            Err(e) => {
                logger::warn(
                    "signaling.ice_network_failover",
                    &[("endpoint", cand), ("error", &e.to_string())],
                );
                continue;
            }
        }
    }

    // 2. Build pure-Rust WebRTC PeerConnection
    let mut m = MediaEngine::default();
    if let Err(e) = m.register_default_codecs() {
        emit(TransportEvent::Error(format!("WebRTC 编解码器注册失败: {}", e)));
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }

    let mut registry = Registry::new();
    registry = match register_default_interceptors(registry, &mut m) {
        Ok(r) => r,
        Err(e) => {
            emit(TransportEvent::Error(format!("WebRTC 拦截器初始化失败: {}", e)));
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };

    let mut setting_engine = SettingEngine::default();
    // Explicitly advertise standard WebRTC DTLS-SRTP profiles for Realtime API interoperability.
    setting_engine.set_srtp_protection_profiles(vec![
        SrtpProtectionProfile::Srtp_Aead_Aes_128_Gcm,
        SrtpProtectionProfile::Srtp_Aes128_Cm_Hmac_Sha1_80,
    ]);

    let api = APIBuilder::new()
        .with_setting_engine(setting_engine)
        .with_media_engine(m)
        .with_interceptor_registry(registry)
        .build();

    let rtc_cfg = RTCConfiguration {
        ice_servers,
        ..Default::default()
    };

    let pc: Arc<RTCPeerConnection> = match api.new_peer_connection(rtc_cfg).await {
        Ok(p) => Arc::new(p),
        Err(e) => {
            emit(TransportEvent::Error(format!("PeerConnection 创建失败: {}", e)));
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };

    // Add outbound Opus audio track first (m=audio, matching macOS / standard Realtime offer layout)
    let audio_track = Arc::new(TrackLocalStaticSample::new(
        RTCRtpCodecCapability {
            mime_type: MIME_TYPE_OPUS.to_owned(),
            clock_rate: 48000,
            channels: 2,
            sdp_fmtp_line: "minptime=10;useinbandfec=1".to_owned(),
            rtcp_feedback: vec![],
        },
        "mic".to_owned(),
        "heydive".to_owned(),
    ));
    if let Err(e) = pc
        .add_track(Arc::clone(&audio_track) as Arc<dyn TrackLocal + Send + Sync>)
        .await
    {
        emit(TransportEvent::Error(format!("音频轨挂载失败: {}", e)));
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }

    // Add outbound H.264 video track second (m=video)
    let video_track = Arc::new(TrackLocalStaticSample::new(
        RTCRtpCodecCapability {
            mime_type: MIME_TYPE_H264.to_owned(),
            clock_rate: 90000,
            channels: 0,
            sdp_fmtp_line: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"
                .to_owned(),
            rtcp_feedback: vec![],
        },
        "screen".to_owned(),
        "heydive".to_owned(),
    ));
    if let Err(e) = pc
        .add_track(Arc::clone(&video_track) as Arc<dyn TrackLocal + Send + Sync>)
        .await
    {
        emit(TransportEvent::Error(format!("视频轨挂载失败: {}", e)));
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }

    // Start WASAPI audio pipeline (mic -> audio_track, remote Opus -> speaker)
    let audio_pipeline = Arc::new(AudioPipeline::start(
        Arc::clone(&audio_track),
        Arc::clone(&params.mic_muted),
    ));

    // Handle remote audio tracks
    let audio_for_remote = Arc::clone(&audio_pipeline);
    pc.on_track(Box::new(move |track, _receiver, _transceiver| {
        let audio = Arc::clone(&audio_for_remote);
        Box::pin(async move {
            let mime = track.codec().capability.mime_type.to_ascii_lowercase();
            if mime.contains("opus") {
                logger::info("media.remote_audio_track", &[("mime", &mime)]);
                tokio::spawn(async move {
                    while let Ok((rtp, _)) = track.read_rtp().await {
                        if !rtp.payload.is_empty() {
                            audio.push_remote_opus(&rtp.payload);
                        }
                    }
                });
            }
        })
    }));

    let (abort_tx, mut abort_rx) = mpsc::unbounded_channel::<&'static str>();
    let ready_seen = Arc::new(AtomicBool::new(false));
    let dc_open_seen = Arc::new(AtomicBool::new(false));

    // Track ICE state changes
    let emit_ice = Arc::clone(&emit);
    let abort_ice = abort_tx.clone();
    pc.on_ice_connection_state_change(Box::new(move |state: RTCIceConnectionState| {
        let label = match state {
            RTCIceConnectionState::New => "new",
            RTCIceConnectionState::Checking => "checking",
            RTCIceConnectionState::Connected => "connected",
            RTCIceConnectionState::Completed => "completed",
            RTCIceConnectionState::Disconnected => "disconnected",
            RTCIceConnectionState::Failed => "failed",
            RTCIceConnectionState::Closed => "closed",
            _ => "unknown",
        };
        emit_ice(TransportEvent::IceStateChanged(label.to_string()));
        if matches!(
            state,
            RTCIceConnectionState::Failed
                | RTCIceConnectionState::Disconnected
                | RTCIceConnectionState::Closed
        ) {
            let _ = abort_ice.send(label);
        }
        Box::pin(async {})
    }));

    // Track overall PeerConnection state changes
    let emit_pc = Arc::clone(&emit);
    let abort_pc = abort_tx.clone();
    pc.on_peer_connection_state_change(Box::new(move |state: RTCPeerConnectionState| {
        let label = match state {
            RTCPeerConnectionState::New => "new",
            RTCPeerConnectionState::Connecting => "connecting",
            RTCPeerConnectionState::Connected => "connected",
            RTCPeerConnectionState::Disconnected => "disconnected",
            RTCPeerConnectionState::Failed => "failed",
            RTCPeerConnectionState::Closed => "closed",
            _ => "unknown",
        };
        emit_pc(TransportEvent::PeerStateChanged(label.to_string()));
        if matches!(
            state,
            RTCPeerConnectionState::Failed
                | RTCPeerConnectionState::Disconnected
                | RTCPeerConnectionState::Closed
        ) {
            let _ = abort_pc.send(label);
        }
        Box::pin(async {})
    }));

    // Track DTLS transport state transitions for diagnostics and early failure detection
    let abort_dtls = abort_tx.clone();
    pc.sctp().transport().on_state_change(Box::new(
        move |state: RTCDtlsTransportState| {
            let label = match state {
                RTCDtlsTransportState::New => "new",
                RTCDtlsTransportState::Connecting => "connecting",
                RTCDtlsTransportState::Connected => "connected",
                RTCDtlsTransportState::Closed => "closed",
                RTCDtlsTransportState::Failed => "failed",
                _ => "unknown",
            };
            logger::info("session.dtls_state", &[("state", label)]);
            if matches!(
                state,
                RTCDtlsTransportState::Failed | RTCDtlsTransportState::Closed
            ) {
                let _ = abort_dtls.send("dtls_failed");
            }
            Box::pin(async {})
        },
    ));

    // Create negotiated ordered DataChannel "oai-events" (id: 0) matching macOS v0.2.4
    let dc_init = RTCDataChannelInit {
        ordered: Some(true),
        negotiated: Some(0),
        ..Default::default()
    };
    let dc: Arc<RTCDataChannel> = match pc.create_data_channel("oai-events", Some(dc_init)).await {
        Ok(d) => d,
        Err(e) => {
            emit(TransportEvent::Error(format!("DataChannel 创建失败: {}", e)));
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };

    // Start DXGI Desktop Duplication + OpenH264 capture pipeline
    let capture_pipeline = ScreenCapturePipeline::start(Arc::clone(&video_track));
    let (cap_w, cap_h) = capture_pipeline.dimensions();

    let session_start = Arc::new(Mutex::new(Instant::now()));
    let seen_cmds = Arc::new(Mutex::new(HashSet::<String>::new()));

    {
        let start_ref = Arc::clone(&session_start);
        let emit_open = Arc::clone(&emit);
        let open_flag = Arc::clone(&dc_open_seen);
        dc.on_open(Box::new(move || {
            open_flag.store(true, Ordering::Relaxed);
            if let Ok(mut guard) = start_ref.lock() {
                *guard = Instant::now();
            }
            logger::info("datachannel.open", &[("label", "oai-events")]);
            emit_open(TransportEvent::DataChannelOpen);
            Box::pin(async {})
        }));
    }

    {
        dc.on_close(Box::new(|| {
            logger::info("datachannel.close", &[("label", "oai-events")]);
            Box::pin(async {})
        }));
    }

    {
        dc.on_error(Box::new(|err| {
            logger::warn("datachannel.error", &[("error", &err.to_string())]);
            Box::pin(async {})
        }));
    }

    {
        let emit_dc = Arc::clone(&emit);
        let seen_ref = Arc::clone(&seen_cmds);
        let start_ref = Arc::clone(&session_start);
        let audio_clear_ref = Arc::clone(&audio_pipeline);
        let ready_flag = Arc::clone(&ready_seen);
        dc.on_message(Box::new(move |msg: DataChannelMessage| {
            let emit_dc = Arc::clone(&emit_dc);
            let seen_ref = Arc::clone(&seen_ref);
            let start_ref = Arc::clone(&start_ref);
            let audio_clear_ref = Arc::clone(&audio_clear_ref);
            let ready_flag = Arc::clone(&ready_flag);
            Box::pin(async move {
                let Ok(text) = std::str::from_utf8(&msg.data) else {
                    return;
                };
                let Ok(ev) = serde_json::from_str::<Value>(text) else {
                    return;
                };
                let ev_type = ev.get("type").and_then(|v| v.as_str()).unwrap_or("");
                match ev_type {
                    "session.created" => {
                        ready_flag.store(true, Ordering::Relaxed);
                        emit_dc(TransportEvent::Ready);
                    }
                    "audio_clear" => {
                        audio_clear_ref.clear_playback_buffer();
                        emit_dc(TransportEvent::AudioClear);
                    }
                    "computer.commands" => {
                        let Some(arr) = ev.get("updates").and_then(|v| v.as_array()) else {
                            return;
                        };
                        let mut updates = Vec::new();
                        if let Ok(mut seen) = seen_ref.lock() {
                            for u in arr {
                                let op = u.get("op").and_then(|v| v.as_str()).unwrap_or("");
                                let cid =
                                    u.get("command_id").and_then(|v| v.as_str()).unwrap_or("");
                                if op == "ready" && !cid.is_empty() && seen.insert(cid.to_string())
                                {
                                    updates.push(u.clone());
                                }
                            }
                        }
                        if !updates.is_empty() {
                            let elapsed_us = start_ref
                                .lock()
                                .map(|s| s.elapsed().as_micros() as i64)
                                .unwrap_or(0);
                            emit_dc(TransportEvent::Commands {
                                updates,
                                video_width: cap_w,
                                video_height: cap_h,
                                elapsed_us,
                            });
                        }
                    }
                    "error" => {
                        let message = ev
                            .get("error")
                            .and_then(|e| e.get("message"))
                            .and_then(|m| m.as_str())
                            .or_else(|| ev.get("message").and_then(|m| m.as_str()))
                            .unwrap_or("Realtime protocol error");
                        emit_dc(TransportEvent::Error(message.to_string()));
                    }
                    _ => {}
                }
            })
        }));
    }

    // Create SDP Offer & wait for ICE gathering (max 2.5s)
    emit(TransportEvent::Status("握手中…".to_string()));
    let offer = match pc.create_offer(None).await {
        Ok(o) => o,
        Err(e) => {
            emit(TransportEvent::Error(format!("SDP Offer 生成失败: {}", e)));
            capture_pipeline.stop();
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };
    let mut gather_complete = pc.gathering_complete_promise().await;
    if let Err(e) = pc.set_local_description(offer).await {
        emit(TransportEvent::Error(format!("设置 LocalDescription 失败: {}", e)));
        capture_pipeline.stop();
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }
    let _ = tokio::time::timeout(Duration::from_millis(2500), gather_complete.recv()).await;

    let local_sdp = match pc.local_description().await {
        Some(d) => d.sdp,
        None => {
            emit(TransportEvent::Error("缺少 LocalDescription SDP".to_string()));
            capture_pipeline.stop();
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };
    logger::info("sdp.offer", &[("summary", &summarize_sdp(&local_sdp))]);

    let body = json!({
        "session": {
            "type": "skydive",
            "computer": {
                "platform": "windows",
                "command_extensions": ["hangup"],
                "drawing": {
                    "supported": ["ink", "box", "fill", "line", "arc", "polyline", "annotations.clear"]
                },
                "reasoning_effort": if params.effort.is_empty() { "low" } else { &params.effort },
                "timing": {
                    "sleep_mode": "relative",
                    "client_monotonic": true,
                    "client_action_freshness": true
                }
            },
            "context": format!(
                "You are HeyDive controlling a Windows desktop ({}x{}). Keep screen text1 callouts concise (short 1-line labels under 16 words) and clear or replace annotations between steps. Respond in Chinese when the user speaks or types Chinese.",
                cap_w, cap_h
            )
        },
        "transport": {
            "type": "webrtc",
            "dcid": 0,
            "sdp": local_sdp
        }
    });

    // Build signaling attempt order starting with chosen_base
    let mut sig_order = vec![chosen_base.clone()];
    for c in &candidates {
        let norm = c.trim_end_matches('/').to_string();
        if !sig_order.contains(&norm) {
            sig_order.push(norm);
        }
    }

    let mut active_base = chosen_base.clone();
    let mut answer_sdp = String::new();
    let mut session_id = String::new();
    let mut heartbeat_sec: u64 = hinted_hb_sec;
    let mut initial_billed_sec: u64 = hinted_hb_sec;
    let mut last_err = String::from("所有信令线路均不可达");

    for cand in &sig_order {
        let primary_url = format!("{}/v1/skydive/sessions", cand);
        let fallback_url = format!("{}/v1/realtime/sd", cand);

        let mut resp_res = http
            .post(&primary_url)
            .header("Authorization", format!("Bearer {}", params.api_key))
            .json(&body)
            .send()
            .await;

        if let Ok(ref r) = resp_res {
            if r.status().as_u16() == 404 {
                resp_res = http
                    .post(&fallback_url)
                    .header("Authorization", format!("Bearer {}", params.api_key))
                    .json(&body)
                    .send()
                    .await;
            }
        }

        match resp_res {
            Ok(resp) => {
                let code = resp.status().as_u16();
                let hdr_sid = resp
                    .headers()
                    .get("x-heyroute-skydive-session-id")
                    .and_then(|v| v.to_str().ok())
                    .unwrap_or("")
                    .to_string();
                let hdr_hb = resp
                    .headers()
                    .get("x-heyroute-skydive-heartbeat-sec")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.parse::<u64>().ok());

                let txt = resp.text().await.unwrap_or_default();
                if code == 401 {
                    last_err = "API Key 无效 (401)".to_string();
                    break;
                }
                if code == 402 {
                    last_err = "账户余额不足 (402)".to_string();
                    break;
                }
                if is_retryable_status(code) {
                    last_err = format!("网关错误 HTTP {}", code);
                    logger::warn(
                        "signaling.offer_failover",
                        &[("endpoint", cand), ("status", &code.to_string())],
                    );
                    continue;
                }
                if !(200..300).contains(&code) {
                    let preview: String = txt.chars().take(180).collect();
                    last_err = format!("HTTP {}: {}", code, preview);
                    break;
                }

                let Ok(data) = serde_json::from_str::<Value>(&txt) else {
                    last_err = "信令响应 JSON 解析失败".to_string();
                    break;
                };
                let Some(sdp) = data
                    .get("transport")
                    .and_then(|t| t.get("sdp"))
                    .and_then(|s| s.as_str())
                else {
                    last_err = "响应缺少 transport.sdp".to_string();
                    break;
                };

                active_base = cand.clone();
                answer_sdp = sdp.to_string();
                session_id = data
                    .get("heyroute")
                    .and_then(|h| h.get("session_id"))
                    .and_then(|s| s.as_str())
                    .map(|s| s.to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(hdr_sid);
                heartbeat_sec = data
                    .get("heyroute")
                    .and_then(|h| h.get("heartbeat_interval_sec"))
                    .and_then(|v| v.as_u64())
                    .or(hdr_hb)
                    .filter(|&v| v > 0)
                    .unwrap_or(10);
                initial_billed_sec = data
                    .get("heyroute")
                    .and_then(|h| h.get("initial_billed_sec"))
                    .and_then(|v| v.as_u64())
                    .unwrap_or(heartbeat_sec);
                break;
            }
            Err(e) => {
                last_err = format!("网络异常: {}", e);
                logger::warn(
                    "signaling.offer_network_failover",
                    &[("endpoint", cand), ("error", &e.to_string())],
                );
                continue;
            }
        }
    }

    if answer_sdp.is_empty() {
        emit(TransportEvent::Error(last_err));
        capture_pipeline.stop();
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }

    logger::info("sdp.answer", &[("summary", &summarize_sdp(&answer_sdp))]);
    let answer = match RTCSessionDescription::answer(answer_sdp) {
        Ok(a) => a,
        Err(e) => {
            emit(TransportEvent::Error(format!("SDP Answer 解析失败: {}", e)));
            capture_pipeline.stop();
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
    };

    if let Err(e) = pc.set_remote_description(answer).await {
        emit(TransportEvent::Error(format!("设置 RemoteDescription 失败: {}", e)));
        capture_pipeline.stop();
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    }

    emit(TransportEvent::SessionCreated {
        session_id: session_id.clone(),
        heartbeat_sec,
        initial_billed_sec,
    });

    // Main session control + 10s pulse heartbeat loop + handshake timeout watchdog
    let mut total_billed_sec = initial_billed_sec;
    let mut skip_hangup = false;
    let mut hb_interval =
        tokio::time::interval(Duration::from_millis(heartbeat_sec * 1000 + 250));
    hb_interval.tick().await; // consume immediate first tick
    let ready_timeout = tokio::time::sleep(Duration::from_secs(25));
    tokio::pin!(ready_timeout);

    loop {
        let ready_done = ready_seen.load(Ordering::Relaxed);
        tokio::select! {
            ctrl = cmd_rx.recv() => {
                match ctrl {
                    Some(SessionControl::SendText(text)) => {
                        let payload = json!({
                            "event_id": event_id(),
                            "type": "input.text.append",
                            "text": text,
                            "source": "typed",
                            "submission_id": Uuid::new_v4().to_string()
                        });
                        let _ = dc.send_text(payload.to_string()).await;
                    }
                    Some(SessionControl::AckCommands { results, held_modifiers }) => {
                        let payload = json!({
                            "event_id": event_id(),
                            "type": "computer.command.results",
                            "results": results,
                            "held_modifiers": held_modifiers
                        });
                        let _ = dc.send_text(payload.to_string()).await;
                    }
                    Some(SessionControl::Disconnect) | None => {
                        break;
                    }
                }
            }
            Some(reason) = abort_rx.recv() => {
                logger::warn("session.transport_abort", &[("session_id", &session_id), ("reason", reason)]);
                break;
            }
            _ = &mut ready_timeout, if !ready_done => {
                logger::warn(
                    "session.ready_timeout",
                    &[
                        ("session_id", &session_id),
                        ("dc_open", if dc_open_seen.load(Ordering::Relaxed) { "true" } else { "false" }),
                    ],
                );
                emit(TransportEvent::Error("语音数据通道握手超时".to_string()));
                break;
            }
            _ = hb_interval.tick(), if !session_id.is_empty() => {
                let hb_url = format!("{}/v1/skydive/sessions/{}/heartbeat", active_base, session_id);
                match http
                    .post(&hb_url)
                    .header("Authorization", format!("Bearer {}", params.api_key))
                    .json(&json!({}))
                    .send()
                    .await
                {
                    Ok(r) => {
                        let code = r.status().as_u16();
                        if r.status().is_success() {
                            let j = r.json::<Value>().await.unwrap_or_default();
                            let total = j
                                .get("total_billed_seconds")
                                .and_then(|v| v.as_u64())
                                .unwrap_or(total_billed_sec);
                            let delta = j
                                .get("billed_delta_seconds")
                                .and_then(|v| v.as_u64())
                                .unwrap_or_else(|| total.saturating_sub(total_billed_sec));
                            total_billed_sec = total;
                            emit(TransportEvent::Heartbeat {
                                session_id: session_id.clone(),
                                delta_sec: delta,
                                total_billed_sec,
                                status_code: code,
                            });
                        } else {
                            emit(TransportEvent::Heartbeat {
                                session_id: session_id.clone(),
                                delta_sec: 0,
                                total_billed_sec,
                                status_code: code,
                            });
                            if code == 402 || code == 403 {
                                emit(TransportEvent::Error("余额不足，会话已结束".to_string()));
                                break;
                            } else if code == 401 {
                                emit(TransportEvent::Error("API Key 无效 (401)".to_string()));
                                break;
                            } else if code == 404 {
                                logger::warn("session.heartbeat_not_found", &[("session_id", &session_id)]);
                                emit(TransportEvent::Error("会话已结束 (404)".to_string()));
                                skip_hangup = true;
                                break;
                            }
                        }
                    }
                    Err(e) => {
                        logger::warn("session.heartbeat_err", &[("error", &e.to_string())]);
                    }
                }
            }
        }
    }

    // Clean teardown + hangup billing settlement
    capture_pipeline.stop();
    audio_pipeline.stop();
    let _ = dc.close().await;
    let _ = pc.close().await;

    if !session_id.is_empty() && !skip_hangup {
        let hangup_url = format!("{}/v1/skydive/sessions/{}/hangup", active_base, session_id);
        if let Ok(r) = http
            .post(&hangup_url)
            .header("Authorization", format!("Bearer {}", params.api_key))
            .json(&json!({}))
            .send()
            .await
        {
            if r.status().is_success() {
                if let Ok(j) = r.json::<Value>().await {
                    if let Some(total) = j.get("total_billed_seconds").and_then(|v| v.as_u64()) {
                        total_billed_sec = total;
                    }
                }
            }
        }
    }

    emit(TransportEvent::Disconnected {
        session_id,
        total_billed_sec,
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_ice_servers_preserves_empty_relay_array() {
        let empty = json!({ "ice_servers": [] });
        assert!(parse_ice_servers(&empty).is_empty());

        let missing = json!({});
        assert!(parse_ice_servers(&missing).is_empty());

        let populated = json!({
            "ice_servers": [{
                "urls": ["turn:relay.example.com:3478"],
                "username": "u",
                "credential": "p"
            }]
        });
        let parsed = parse_ice_servers(&populated);
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].urls, vec!["turn:relay.example.com:3478"]);
    }

    #[test]
    fn test_summarize_sdp_redacts_ips_and_secrets() {
        let sdp = "v=0\r\na=ice-lite\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=ice-ufrag:secretufrag\r\na=fingerprint:sha-256 AA:BB\r\na=setup:passive\r\na=candidate:1 1 udp 2130706431 45.62.125.152 21424 typ host\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n";
        let sum = summarize_sdp(sdp);
        assert!(!sum.contains("45.62.125.152"));
        assert!(!sum.contains("secretufrag"));
        assert!(sum.contains("m=audio,application"));
        assert!(sum.contains("ice_lite=true"));
        assert!(sum.contains("setup=passive"));
        assert!(sum.contains("cand_host=1"));
    }
}
