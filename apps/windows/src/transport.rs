use crate::audio::AudioPipeline;
use crate::capture::{percentile, ScreenCapturePipeline};
use crate::config;
use crate::logger;
use crate::path_mux::{self, PathEvent, PathMux};
use crate::video::{self, VideoControl};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant, SystemTime};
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
use webrtc::rtp_transceiver::RTCPFeedback;
use webrtc::stats::StatsReportType;
use webrtc::track::track_local::track_local_static_rtp::TrackLocalStaticRTP;
use webrtc::track::track_local::track_local_static_sample::TrackLocalStaticSample;
use webrtc::track::track_local::TrackLocal;

const MAX_DC_MESSAGE_BYTES: usize = 64 * 1024;
const MAX_USER_TEXT_BYTES: usize = 8 * 1024;
const HEARTBEAT_CONSECUTIVE_FAIL_LIMIT: u32 = 3;
/// Some UDP flows to the relay are black-holed. A new attempt uses new local and relay ports, and
/// a session that never became ready is not billed, so reconnecting is free for the user.
const MAX_TRANSPORT_ATTEMPTS: u32 = 4;
/// webrtc-ice sends 8 checks per candidate pair, 200 ms apart, and then stays silent for good, so
/// waiting much longer than that for the first answer cannot succeed. Reconnecting sends new ones.
const ICE_CONNECT_TIMEOUT: Duration = Duration::from_millis(2500);
/// Once ICE is up the session is normally ready within 4 seconds.
const RETRY_READY_TIMEOUT: Duration = Duration::from_secs(6);
const FINAL_READY_TIMEOUT: Duration = Duration::from_secs(10);
/// Port 443 needs a TCP and a TLS handshake before the first check can even be sent.
const MULTIPATH_ICE_TIMEOUT: Duration = Duration::from_millis(4000);
/// webrtc-rs itself reports "disconnected" 5 s after the last answer.
const LIVE_DISCONNECT_GRACE: Duration = Duration::from_millis(1500);
const RESUME_WINDOW: Duration = Duration::from_secs(30);
/// How long a path may take to answer once the network is back.
const RECOVERY_CHECK: Duration = Duration::from_millis(700);
/// A live session that keeps losing its network this often within `RESUME_MEMORY` will not stay up.
const MAX_RESUMES: u32 = 5;
const RESUME_MEMORY: Duration = Duration::from_secs(600);
/// The clock jumped: the computer was asleep, and nobody expects it to be controlled on wake-up.
const SLEEP_GAP: Duration = Duration::from_secs(20);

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
    /// Also sent when a session that lost its network is running again.
    Ready,
    /// A running session lost every path; it is being recovered or replaced by one that continues it.
    SessionResuming,
    Disconnected {
        session_id: String,
        total_billed_sec: u64,
    },
    Notice(String),
    Error(String),
    Commands {
        updates: Vec<Value>,
        /// Ids the provider withdrew before they ran.
        cancelled: Vec<String>,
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
    pub mode: config::SessionMode,
    pub voice: String,
}

#[derive(Clone)]
pub struct RealtimeSessionHandle {
    cmd_tx: mpsc::UnboundedSender<SessionControl>,
    done: Arc<(Mutex<bool>, Condvar)>,
}

enum SessionControl {
    SendText(String),
    AckCommands {
        results: Vec<Value>,
        held_modifiers: Vec<String>,
    },
    Disconnect,
}

struct DoneSignalGuard(Arc<(Mutex<bool>, Condvar)>);
impl Drop for DoneSignalGuard {
    fn drop(&mut self) {
        let (lock, cvar) = &*self.0;
        let mut finished = lock.lock().unwrap_or_else(|e| e.into_inner());
        *finished = true;
        cvar.notify_all();
    }
}

#[derive(Debug, PartialEq, Eq)]
enum SessionOutcome {
    Finished,
    RetryTransport,
    /// A running session is gone for good; start another one that continues it.
    Resume,
    /// Could not reach the gateway while resuming.
    RetryResume,
}

struct Resume {
    count: u32,
    until: Instant,
}

impl Resume {
    fn recent(previous: Option<&Self>) -> u32 {
        previous.filter(|r| r.until.elapsed() < RESUME_MEMORY).map_or(0, |r| r.count)
    }
}

/// What happened so far, so that a session rebuilt after a network loss can carry on.
#[derive(Default)]
struct SessionLog(VecDeque<(&'static str, String)>);

impl SessionLog {
    fn remember(&mut self, who: &'static str, line: String) {
        self.0.push_back((who, line));
        // Capped separately: a burst of drawing commands must not push out what the user asked for.
        let cap = if who == "user" { 8 } else { 12 };
        if self.0.iter().filter(|e| e.0 == who).count() > cap {
            if let Some(oldest) = self.0.iter().position(|e| e.0 == who) {
                self.0.remove(oldest);
            }
        }
    }

    fn command(&mut self, command: &Value) {
        let field = |name: &str| command.get(name).and_then(|v| v.as_str()).unwrap_or("");
        let kind = field("type").trim_start_matches("computer.");
        let detail: String = [field("text"), field("keys")].concat().chars().take(80).collect();
        let line = match (kind, detail.is_empty()) {
            ("text", _) => format!("typed {} characters", field("text").chars().count()),
            (_, true) => kind.to_string(),
            _ => format!("{} {:?}", kind, detail),
        };
        self.remember("assistant", format!("did {}", line));
    }

    fn context(&self) -> String {
        let events: Vec<String> = self.0.iter().map(|(who, line)| format!("{} {}", who, line)).collect();
        let events = if events.is_empty() {
            String::new()
        } else {
            format!(" Most recent events, oldest first: {}.", events.join("; "))
        };
        format!(" The connection dropped and this session continues the previous one.{} Look at the current screen before acting, do not repeat actions that already took effect, and carry on from there.", events)
    }
}

enum AbortSignal {
    Immediate(&'static str),
    IceDisconnected,
    IceRecovered,
    PcDisconnected,
    PcRecovered,
    PathsLost,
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

    pub fn disconnect_and_wait(&self, timeout: Duration) {
        let _ = self.cmd_tx.send(SessionControl::Disconnect);
        let (lock, cvar) = &*self.done;
        let guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        let _ = cvar.wait_timeout_while(guard, timeout, |done| !*done);
    }
}

fn event_id() -> String {
    format!("evt_{}", Uuid::new_v4().simple())
}

fn is_retryable_status(status: u16) -> bool {
    matches!(status, 502 | 503 | 504)
}

fn is_quota_error_text(raw: &str) -> bool {
    let s = raw.to_ascii_lowercase();
    s.contains("insufficient_user_quota")
        || s.contains("insufficient_quota")
        || s.contains("quota")
        || raw.contains("余额")
}

fn check_cancelled(cmd_rx: &mut mpsc::UnboundedReceiver<SessionControl>) -> bool {
    loop {
        match cmd_rx.try_recv() {
            Ok(SessionControl::Disconnect) => return true,
            Ok(_) => continue,
            Err(mpsc::error::TryRecvError::Disconnected) => return true,
            Err(mpsc::error::TryRecvError::Empty) => return false,
        }
    }
}

async fn send_hangup(
    http: &reqwest::Client,
    active_base: &str,
    session_id: &str,
    api_key: &str,
    fallback_total: u64,
) -> u64 {
    if session_id.is_empty() || active_base.is_empty() {
        return fallback_total;
    }
    let hangup_url = format!("{}/v1/skydive/sessions/{}/hangup", active_base, session_id);
    if let Ok(r) = http
        .post(&hangup_url)
        .timeout(Duration::from_millis(2200))
        .header("Authorization", format!("Bearer {}", api_key))
        .json(&json!({}))
        .send()
        .await
    {
        if r.status().is_success() {
            if let Ok(j) = r.json::<Value>().await {
                if let Some(total) = j.get("total_billed_seconds").and_then(|v| v.as_u64()) {
                    return total;
                }
            }
        }
    }
    fallback_total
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
    let done = Arc::new((Mutex::new(false), Condvar::new()));
    let done_task = Arc::clone(&done);
    rt.spawn(async move {
        let _guard = DoneSignalGuard(done_task);
        if params.mode == config::SessionMode::Voice {
            run_voice_ws_session(params, cmd_rx, event_cb).await;
            return;
        }
        let mut cmd_rx = cmd_rx;
        let mut attempt = 1;
        let mut resume: Option<Resume> = None;
        let log = Arc::new(Mutex::new(SessionLog::default()));
        loop {
            let emit = Arc::clone(&event_cb);
            match run_session(&params, &mut cmd_rx, emit, attempt, resume.as_ref(), &log).await {
                SessionOutcome::Finished => break,
                SessionOutcome::RetryTransport => {
                    attempt += 1;
                    event_cb(TransportEvent::Status("换线重连…".to_string()));
                }
                SessionOutcome::Resume => {
                    attempt = 1;
                    let count = Resume::recent(resume.as_ref()) + 1;
                    resume = Some(Resume { count, until: Instant::now() + RESUME_WINDOW });
                }
                SessionOutcome::RetryResume => {
                    attempt = 1;
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            }
        }
    });
    RealtimeSessionHandle { cmd_tx, done }
}

fn to_ws_base(endpoint: &str) -> String {
    let s = endpoint.trim().trim_end_matches('/');
    if let Some(rest) = s.strip_prefix("https://") {
        format!("wss://{}", rest)
    } else if let Some(rest) = s.strip_prefix("http://") {
        format!("ws://{}", rest)
    } else {
        format!("wss://{}", s)
    }
}

async fn run_voice_ws_session(
    params: ConnectParams,
    mut cmd_rx: mpsc::UnboundedReceiver<SessionControl>,
    emit: Arc<dyn Fn(TransportEvent) + Send + Sync>,
) {
    use base64::Engine as _;
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::tungstenite::http::HeaderValue;
    use tokio_tungstenite::tungstenite::Message;

    let candidates = if params.fallback_urls.is_empty() {
        config::fallback_endpoints(&params.base_url)
    } else {
        params.fallback_urls.clone()
    };

    emit(TransportEvent::Status("连接语音线路…".to_string()));
    let mut connected_ws = None;
    let mut last_err = "所有语音线路均不可达".to_string();

    for cand in &candidates {
        if check_cancelled(&mut cmd_rx) {
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return;
        }
        let voice = if params.voice.trim().is_empty() {
            "marin"
        } else {
            params.voice.trim()
        };
        let ws_url = format!("{}/v1/realtime?model=gpt-realtime&voice={}", to_ws_base(cand), voice);
        let Ok(mut req) = ws_url.into_client_request() else {
            last_err = "无效的 WebSocket 地址".to_string();
            continue;
        };
        if let Ok(v) = HeaderValue::from_str(&format!("Bearer {}", params.api_key)) {
            req.headers_mut().insert("Authorization", v);
        }
        if let Ok(v) = HeaderValue::from_str(voice) {
            req.headers_mut().insert("X-Heyroute-Realtime-Voice", v);
        }
        req.headers_mut()
            .insert("OpenAI-Beta", HeaderValue::from_static("realtime=v1"));
        req.headers_mut()
            .insert("Sec-WebSocket-Protocol", HeaderValue::from_static("realtime"));

        match tokio::time::timeout(
            Duration::from_secs(8),
            tokio_tungstenite::connect_async(req),
        )
        .await
        {
            Ok(Ok((ws_stream, _))) => {
                connected_ws = Some(ws_stream);
                break;
            }
            Ok(Err(e)) => {
                last_err = e.to_string();
            }
            Err(_) => {
                last_err = "连接超时".to_string();
            }
        }
    }

    let Some(ws_stream) = connected_ws else {
        emit(TransportEvent::Error(last_err));
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return;
    };

    let (mut ws_write, mut ws_read) = ws_stream.split();
    let notice_emit = Arc::clone(&emit);
    let (audio, mut mic_rx) = AudioPipeline::start_pcm24k_mono(
        Arc::clone(&params.mic_muted),
        Arc::new(move |msg| notice_emit(TransportEvent::Notice(msg))),
    );

    let init_msg = json!({
        "type": "session.update",
        "session": {
            "input_audio_format": "pcm16",
            "output_audio_format": "pcm16"
        }
    });
    let _ = ws_write.send(Message::Text(init_msg.to_string().into())).await;

    let mut session_id = String::new();
    let b64 = base64::engine::general_purpose::STANDARD;
    // Frames of a reply the user interrupted can still be in flight; they must not be played.
    let mut current_reply = String::new();
    let mut interrupted_reply = String::new();
    let mut stats_timer = tokio::time::interval(Duration::from_secs(10));
    let mut buffered_ms: Vec<f64> = Vec::new();

    loop {
        tokio::select! {
            ctrl = cmd_rx.recv() => {
                match ctrl {
                    Some(SessionControl::SendText(text)) => {
                        let ev = json!({
                            "type": "conversation.item.create",
                            "item": {
                                "type": "message",
                                "role": "user",
                                "content": [{ "type": "input_text", "text": text }]
                            }
                        });
                        if ws_write.send(Message::Text(ev.to_string().into())).await.is_err() {
                            break;
                        }
                    }
                    Some(SessionControl::Disconnect) | None => {
                        let _ = ws_write.send(Message::Close(None)).await;
                        break;
                    }
                    Some(SessionControl::AckCommands { .. }) => {}
                }
            }
            _ = stats_timer.tick() => {
                log_playback_stats(&audio, &mut buffered_ms, &session_id);
            }
            mic_opt = mic_rx.recv() => {
                let Some(chunk) = mic_opt else { continue };
                let ev = json!({
                    "type": "input_audio_buffer.append",
                    "audio": b64.encode(chunk),
                });
                if ws_write.send(Message::Text(ev.to_string().into())).await.is_err() {
                    break;
                }
            }
            msg_opt = ws_read.next() => {
                let Some(Ok(msg)) = msg_opt else { break };
                let Message::Text(txt) = msg else { continue };
                let Ok(val) = serde_json::from_str::<Value>(&txt) else { continue };
                let ev_type = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
                match ev_type {
                    "session.created" => {
                        if let Some(id) = val.pointer("/session/id").and_then(|v| v.as_str()) {
                            session_id = id.to_string();
                        }
                        emit(TransportEvent::SessionCreated {
                            session_id: session_id.clone(),
                            heartbeat_sec: 10,
                            initial_billed_sec: 10,
                        });
                        emit(TransportEvent::DataChannelOpen);
                        emit(TransportEvent::Ready);
                    }
                    "response.audio.delta" | "response.output_audio.delta" => {
                        let reply = val.get("response_id").and_then(|v| v.as_str()).unwrap_or("");
                        if !reply.is_empty() && reply == interrupted_reply {
                            continue;
                        }
                        if reply != current_reply {
                            current_reply = reply.to_string();
                        }
                        buffered_ms.push(audio.playback_stats().0);
                        let raw_b64 = val
                            .get("delta")
                            .or_else(|| val.get("audio"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        if let Ok(pcm) = b64.decode(raw_b64) {
                            audio.push_pcm24k_mono(&pcm);
                        }
                    }
                    "response.audio.done" | "response.output_audio.done" => {
                        audio.flush_playback_buffer();
                    }
                    "input_audio_buffer.speech_started" => {
                        interrupted_reply = std::mem::take(&mut current_reply);
                        audio.clear_playback_buffer();
                        emit(TransportEvent::AudioClear);
                    }
                    "error" => {
                        let code = val
                            .pointer("/error/code")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_ascii_lowercase();
                        let is_fatal = matches!(
                            code.as_str(),
                            "insufficient_quota"
                                | "quota_exceeded"
                                | "insufficient_user_quota"
                                | "invalid_api_key"
                                | "model_not_allowed"
                                | "realtime_calls_disabled"
                                | "upstream_connect_failed"
                                | "upstream_transport"
                        );
                        if !is_fatal {
                            continue;
                        }
                        let em = val
                            .pointer("/error/message")
                            .or_else(|| val.pointer("/error/code"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("语音会话异常");
                        emit(TransportEvent::Error(em.to_string()));
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    audio.stop();
    emit(TransportEvent::Disconnected {
        session_id,
        total_billed_sec: 0,
    });
}

async fn run_session(
    params: &ConnectParams,
    cmd_rx: &mut mpsc::UnboundedReceiver<SessionControl>,
    emit: Arc<dyn Fn(TransportEvent) + Send + Sync>,
    attempt: u32,
    resume: Option<&Resume>,
    log: &Arc<Mutex<SessionLog>>,
) -> SessionOutcome {
    let can_retry = attempt < MAX_TRANSPORT_ATTEMPTS;
    let can_resume_again = || resume.is_some_and(|r| Instant::now() < r.until);
    let ready_seen = Arc::new(AtomicBool::new(false));
    // While a retry is still possible, a dying transport is not the UI's business: it would
    // otherwise stop the whole call. `muted` silences the teardown of an abandoned attempt.
    let muted = Arc::new(AtomicBool::new(false));
    let emit = gated_emitter(emit, Arc::clone(&muted), Arc::clone(&ready_seen), can_retry || resume.is_some());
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
            return SessionOutcome::Finished;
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
    let mut ice_discovered = false;

    for cand in &candidates {
        if check_cancelled(cmd_rx) {
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return SessionOutcome::Finished;
        }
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
                    return SessionOutcome::Finished;
                }
                if code == 402 {
                    emit(TransportEvent::Error("账户余额不足 (402)".to_string()));
                    emit(TransportEvent::Disconnected {
                        session_id: String::new(),
                        total_billed_sec: 0,
                    });
                    return SessionOutcome::Finished;
                }
                if code == 403 {
                    let body_txt = resp.text().await.unwrap_or_default();
                    let msg = if is_quota_error_text(&body_txt) {
                        "账户余额不足 (403 insufficient_user_quota)"
                    } else {
                        "权限被拒 (403)"
                    };
                    emit(TransportEvent::Error(msg.to_string()));
                    emit(TransportEvent::Disconnected {
                        session_id: String::new(),
                        total_billed_sec: 0,
                    });
                    return SessionOutcome::Finished;
                }
                if is_retryable_status(code) {
                    logger::warn(
                        "signaling.ice_failover",
                        &[("endpoint", cand), ("status", &code.to_string())],
                    );
                    continue;
                }
                if code == 404 {
                    chosen_base = cand.trim_end_matches('/').to_string();
                    ice_discovered = true;
                    logger::info(
                        "signaling.ice_endpoint_missing_fallback",
                        &[("endpoint", &chosen_base)],
                    );
                    break;
                }
                if resp.status().is_success() {
                    chosen_base = cand.trim_end_matches('/').to_string();
                    ice_discovered = true;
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
                            return SessionOutcome::Finished;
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
                logger::warn(
                    "signaling.ice_unexpected_status",
                    &[("endpoint", cand), ("status", &code.to_string())],
                );
                continue;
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

    if !ice_discovered && can_resume_again() && !check_cancelled(cmd_rx) {
        return SessionOutcome::RetryResume;
    }
    if !ice_discovered {
        emit(TransportEvent::Error("所有信令线路均不可达".to_string()));
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    if check_cancelled(cmd_rx) {
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    // 2. Build pure-Rust WebRTC PeerConnection
    let mut m = MediaEngine::default();
    if let Err(e) = m.register_default_codecs() {
        emit(TransportEvent::Error(format!("WebRTC 编解码器注册失败: {}", e)));
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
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
            return SessionOutcome::Finished;
        }
    };

    let mut setting_engine = SettingEngine::default();
    // Explicitly advertise standard WebRTC DTLS-SRTP profiles for Realtime API interoperability.
    setting_engine.set_srtp_protection_profiles(vec![
        SrtpProtectionProfile::Srtp_Aead_Aes_128_Gcm,
        SrtpProtectionProfile::Srtp_Aes128_Cm_Hmac_Sha1_80,
    ]);

    // With TURN servers WebRTC must see the real addresses, so there is no path layer in between.
    let use_paths = ice_servers.is_empty();
    setting_engine.set_include_loopback_candidate(use_paths);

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
            return SessionOutcome::Finished;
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
    let audio_sender = pc
        .add_track(Arc::clone(&audio_track) as Arc<dyn TrackLocal + Send + Sync>)
        .await;
    if let Err(e) = audio_sender
        .map(|s| video::spawn_rtcp_reader(s, None))
    {
        emit(TransportEvent::Error(format!("音频轨挂载失败: {}", e)));
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    // Add outbound H.264 video track second (m=video) with standard NACK/PLI RTCP feedback
    let video_track = Arc::new(TrackLocalStaticRTP::new(
        RTCRtpCodecCapability {
            mime_type: MIME_TYPE_H264.to_owned(),
            clock_rate: 90000,
            channels: 0,
            sdp_fmtp_line: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"
                .to_owned(),
            rtcp_feedback: vec![
                RTCPFeedback {
                    typ: "nack".to_owned(),
                    parameter: "".to_owned(),
                },
                RTCPFeedback {
                    typ: "nack".to_owned(),
                    parameter: "pli".to_owned(),
                },
            ],
        },
        "screen".to_owned(),
        "heydive".to_owned(),
    ));
    let video_control = Arc::new(VideoControl::default());
    let video_sender = pc
        .add_track(Arc::clone(&video_track) as Arc<dyn TrackLocal + Send + Sync>)
        .await;
    if let Err(e) = video_sender
        .map(|s| video::spawn_rtcp_reader(s, Some(Arc::clone(&video_control))))
    {
        emit(TransportEvent::Error(format!("视频轨挂载失败: {}", e)));
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    // Start WASAPI audio pipeline (mic -> audio_track, remote Opus -> speaker)
    let emit_audio_notice = Arc::clone(&emit);
    let audio_pipeline = Arc::new(AudioPipeline::start(
        Arc::clone(&audio_track),
        Arc::clone(&params.mic_muted),
        Arc::new(move |msg| {
            emit_audio_notice(TransportEvent::Notice(msg));
        }),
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
                    let mut buffered_ms = Vec::new();
                    let mut reported = Instant::now();
                    while let Ok((rtp, _)) = track.read_rtp().await {
                        if rtp.payload.is_empty() {
                            continue;
                        }
                        buffered_ms.push(audio.playback_stats().0);
                        audio.push_remote_opus(&rtp.payload);
                        if reported.elapsed() >= Duration::from_secs(10) {
                            reported = Instant::now();
                            log_playback_stats(&audio, &mut buffered_ms, "");
                        }
                    }
                });
            }
        })
    }));

    let (abort_tx, mut abort_rx) = mpsc::unbounded_channel::<AbortSignal>();
    let dc_open_seen = Arc::new(AtomicBool::new(false));
    let ice_connected = Arc::new(AtomicBool::new(false));

    // Track ICE state changes
    let ice_connected_cb = Arc::clone(&ice_connected);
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
        match state {
            RTCIceConnectionState::Connected | RTCIceConnectionState::Completed => {
                ice_connected_cb.store(true, Ordering::Release);
                let _ = abort_ice.send(AbortSignal::IceRecovered);
            }
            RTCIceConnectionState::Disconnected => {
                ice_connected_cb.store(false, Ordering::Release);
                let _ = abort_ice.send(AbortSignal::IceDisconnected);
            }
            RTCIceConnectionState::Failed => {
                let _ = abort_ice.send(AbortSignal::Immediate("ice_failed"));
            }
            RTCIceConnectionState::Closed => {
                let _ = abort_ice.send(AbortSignal::Immediate("ice_closed"));
            }
            _ => {}
        }
        Box::pin(async {})
    }));

    // Track overall PeerConnection state changes
    let emit_pc = Arc::clone(&emit);
    let abort_pc = abort_tx.clone();
    let video_on_pc = Arc::clone(&video_control);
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
        match state {
            RTCPeerConnectionState::Connected => {
                video_on_pc.set_live();
                let _ = abort_pc.send(AbortSignal::PcRecovered);
            }
            RTCPeerConnectionState::Disconnected => {
                let _ = abort_pc.send(AbortSignal::PcDisconnected);
            }
            RTCPeerConnectionState::Failed => {
                let _ = abort_pc.send(AbortSignal::Immediate("pc_failed"));
            }
            RTCPeerConnectionState::Closed => {
                let _ = abort_pc.send(AbortSignal::Immediate("pc_closed"));
            }
            _ => {}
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
            match state {
                RTCDtlsTransportState::Failed => {
                    let _ = abort_dtls.send(AbortSignal::Immediate("dtls_failed"));
                }
                RTCDtlsTransportState::Closed => {
                    let _ = abort_dtls.send(AbortSignal::Immediate("dtls_closed"));
                }
                _ => {}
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
            return SessionOutcome::Finished;
        }
    };

    // Start DXGI Desktop Duplication + OpenH264 capture pipeline
    let capture_pipeline =
        ScreenCapturePipeline::start(Arc::clone(&video_track), Arc::clone(&video_control));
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
        let log = Arc::clone(log);
        let video_on_ready = Arc::clone(&video_control);
        dc.on_message(Box::new(move |msg: DataChannelMessage| {
            let emit_dc = Arc::clone(&emit_dc);
            let seen_ref = Arc::clone(&seen_ref);
            let start_ref = Arc::clone(&start_ref);
            let audio_clear_ref = Arc::clone(&audio_clear_ref);
            let ready_flag = Arc::clone(&ready_flag);
            let log = Arc::clone(&log);
            let video_on_ready = Arc::clone(&video_on_ready);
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
                        ready_flag.store(true, Ordering::Release);
                        video_on_ready.request_keyframe();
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
                        let mut cancelled = Vec::new();
                        if let Ok(mut seen) = seen_ref.lock() {
                            for u in arr {
                                let op = u.get("op").and_then(|v| v.as_str()).unwrap_or("");
                                let cid =
                                    u.get("command_id").and_then(|v| v.as_str()).unwrap_or("");
                                if op == "ready" && !cid.is_empty() && seen.insert(cid.to_string())
                                {
                                    updates.push(u.clone());
                                } else if op == "cancelled" && !cid.is_empty() {
                                    seen.insert(cid.to_string());
                                    cancelled.push(cid.to_string());
                                }
                            }
                        }
                        if let Ok(mut log) = log.lock() {
                            updates.iter().filter_map(|u| u.get("command")).for_each(|c| log.command(c));
                        }
                        if !updates.is_empty() || !cancelled.is_empty() {
                            let elapsed_us = start_ref
                                .lock()
                                .map(|s| s.elapsed().as_micros() as i64)
                                .unwrap_or(0);
                            emit_dc(TransportEvent::Commands {
                                updates,
                                cancelled,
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
            capture_pipeline.stop_async().await;
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return SessionOutcome::Finished;
        }
    };
    let mut gather_complete = pc.gathering_complete_promise().await;
    if let Err(e) = pc.set_local_description(offer).await {
        emit(TransportEvent::Error(format!("设置 LocalDescription 失败: {}", e)));
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }
    let _ = tokio::time::timeout(Duration::from_millis(2500), gather_complete.recv()).await;

    if check_cancelled(cmd_rx) {
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    let local_sdp = match pc.local_description().await {
        Some(d) => d.sdp,
        None => {
            emit(TransportEvent::Error("缺少 LocalDescription SDP".to_string()));
            capture_pipeline.stop_async().await;
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return SessionOutcome::Finished;
        }
    };
    let local_sdp = path_mux::without_loopback(&local_sdp);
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
                "{}{}", format_args!("You are HeyDive controlling a Windows desktop ({}x{}). Keep screen text1 callouts concise (short 1-line labels under 16 words) and clear or replace annotations between steps. Respond in Chinese when the user speaks or types Chinese.",
                cap_w, cap_h),
                if resume.is_some() { log.lock().map(|l| l.context()).unwrap_or_default() } else { String::new() }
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
    let mut media_paths = Value::Null;
    let mut refused = false;

    for cand in &sig_order {
        if check_cancelled(cmd_rx) {
            capture_pipeline.stop_async().await;
            audio_pipeline.stop();
            let _ = pc.close().await;
            emit(TransportEvent::Disconnected {
                session_id: String::new(),
                total_billed_sec: 0,
            });
            return SessionOutcome::Finished;
        }

        let primary_url = format!("{}/v1/skydive/sessions", cand);
        let fallback_url = format!("{}/v1/realtime/sd", cand);

        let mut resp_res = http
            .post(&primary_url)
            .header("X-Heyroute-Media-Paths", "1")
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
                // Anything but a gateway hiccup will be refused again.
                refused = !(200..300).contains(&code) && !is_retryable_status(code);
                if code == 401 {
                    last_err = "API Key 无效 (401)".to_string();
                    break;
                }
                if code == 402 {
                    last_err = "账户余额不足 (402)".to_string();
                    break;
                }
                if code == 403 {
                    last_err = if is_quota_error_text(&txt) {
                        "账户余额不足 (403 insufficient_user_quota)".to_string()
                    } else {
                        "权限被拒 (403)".to_string()
                    };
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
                    if check_cancelled(cmd_rx) && !hdr_sid.is_empty() {
                        let total =
                            send_hangup(&http, cand, &hdr_sid, &params.api_key, hinted_hb_sec).await;
                        capture_pipeline.stop_async().await;
                        audio_pipeline.stop();
                        let _ = pc.close().await;
                        emit(TransportEvent::Disconnected {
                            session_id: hdr_sid,
                            total_billed_sec: total,
                        });
                        return SessionOutcome::Finished;
                    }
                    last_err = "信令响应 JSON 解析失败".to_string();
                    break;
                };
                let parsed_sid = data
                    .get("heyroute")
                    .and_then(|h| h.get("session_id"))
                    .and_then(|s| s.as_str())
                    .map(|s| s.to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(hdr_sid);
                let Some(sdp) = data
                    .get("transport")
                    .and_then(|t| t.get("sdp"))
                    .and_then(|s| s.as_str())
                else {
                    if !parsed_sid.is_empty() {
                        let _ = send_hangup(&http, cand, &parsed_sid, &params.api_key, 0).await;
                    }
                    last_err = "响应缺少 transport.sdp".to_string();
                    break;
                };

                active_base = cand.clone();
                answer_sdp = sdp.to_string();
                media_paths = data.pointer("/heyroute/media_paths").cloned().unwrap_or_default();
                session_id = parsed_sid;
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

    if answer_sdp.is_empty() && !refused && can_resume_again() && !check_cancelled(cmd_rx) {
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        return SessionOutcome::RetryResume;
    }
    if answer_sdp.is_empty() {
        emit(TransportEvent::Error(last_err));
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        emit(TransportEvent::Disconnected {
            session_id: String::new(),
            total_billed_sec: 0,
        });
        return SessionOutcome::Finished;
    }

    if check_cancelled(cmd_rx) {
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        let settled =
            send_hangup(&http, &active_base, &session_id, &params.api_key, initial_billed_sec)
                .await;
        emit(TransportEvent::Disconnected {
            session_id,
            total_billed_sec: settled,
        });
        return SessionOutcome::Finished;
    }

    logger::info("sdp.answer", &[("summary", &summarize_sdp(&answer_sdp))]);
    let paths_lost = Arc::new(AtomicBool::new(false));
    let mux = use_paths
        .then(|| path_mux::paths_from(Some(&media_paths), &answer_sdp))
        .and_then(|paths| {
            let (lost, abort) = (Arc::clone(&paths_lost), abort_tx.clone());
            let sid = session_id.clone();
            PathMux::start(paths, &local_sdp, &answer_sdp, move |event| match event {
                PathEvent::Path { id, reason, rtt_ms } => logger::info(
                    "session.path",
                    &[("session_id", &sid), ("path", &id), ("reason", reason), ("rtt_ms", &format!("{:.0}", rtt_ms))],
                ),
                PathEvent::Recovered => lost.store(false, Ordering::Release),
                PathEvent::Lost => {
                    lost.store(true, Ordering::Release);
                    let _ = abort.send(AbortSignal::PathsLost);
                }
            })
        });
    if let Some(mux) = &mux {
        answer_sdp = mux.answer.clone();
    }
    let answer = match RTCSessionDescription::answer(answer_sdp) {
        Ok(a) => a,
        Err(e) => {
            emit(TransportEvent::Error(format!("SDP Answer 解析失败: {}", e)));
            capture_pipeline.stop_async().await;
            audio_pipeline.stop();
            let _ = pc.close().await;
            let settled = send_hangup(
                &http,
                &active_base,
                &session_id,
                &params.api_key,
                initial_billed_sec,
            )
            .await;
            emit(TransportEvent::Disconnected {
                session_id,
                total_billed_sec: settled,
            });
            return SessionOutcome::Finished;
        }
    };

    if check_cancelled(cmd_rx) {
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        let settled =
            send_hangup(&http, &active_base, &session_id, &params.api_key, initial_billed_sec)
                .await;
        emit(TransportEvent::Disconnected {
            session_id,
            total_billed_sec: settled,
        });
        return SessionOutcome::Finished;
    }

    if let Err(e) = pc.set_remote_description(answer).await {
        emit(TransportEvent::Error(format!("设置 RemoteDescription 失败: {}", e)));
        capture_pipeline.stop_async().await;
        audio_pipeline.stop();
        let _ = pc.close().await;
        let settled =
            send_hangup(&http, &active_base, &session_id, &params.api_key, initial_billed_sec)
                .await;
        emit(TransportEvent::Disconnected {
            session_id,
            total_billed_sec: settled,
        });
        return SessionOutcome::Finished;
    }

    emit(TransportEvent::SessionCreated {
        session_id: session_id.clone(),
        heartbeat_sec,
        initial_billed_sec,
    });

    // Main session control + 10s pulse heartbeat loop + handshake timeout watchdog + 6s disconnect grace
    let mut total_billed_sec = initial_billed_sec;
    let mut skip_hangup = false;
    let mut hb_fail_count: u32 = 0;
    let mut ice_disc = false;
    let mut pc_disc = false;
    let mut disconnect_deadline: Option<tokio::time::Instant> = None;
    let mut hb_interval =
        tokio::time::interval(Duration::from_millis(heartbeat_sec * 1000 + 250));
    hb_interval.tick().await; // consume immediate first tick
    let ready_timeout = tokio::time::sleep(if can_retry {
        RETRY_READY_TIMEOUT
    } else {
        FINAL_READY_TIMEOUT
    });
    let ice_timeout = tokio::time::sleep(if mux.is_some() { MULTIPATH_ICE_TIMEOUT } else { ICE_CONNECT_TIMEOUT });
    let mut ice_checked = false;
    let mut retry = false;
    let mut resuming = false;
    // Why the transport under a running session has to be recovered or replaced.
    let mut trouble: Option<&'static str> = None;
    let mut transport_dead = false;
    let mut last_seen_clock = SystemTime::now();
    let mut clock_check = tokio::time::interval(Duration::from_secs(1));
    tokio::pin!(ready_timeout);
    tokio::pin!(ice_timeout);

    loop {
        let ready_done = ready_seen.load(Ordering::Acquire);
        if let Some(reason) = trouble.take() {
            logger::warn("session.recovering", &[("session_id", &session_id), ("reason", reason)]);
            emit(TransportEvent::SessionResuming);
            let media_is_back = || {
                !transport_dead
                    && if mux.is_some() {
                        !paths_lost.load(Ordering::Acquire)
                    } else {
                        ice_connected.load(Ordering::Acquire)
                    }
            };
            match wait_for_network(&http, &active_base, &params.api_key, cmd_rx, media_is_back).await {
                Verdict::MediaIsBack => {
                    logger::info("session.recovered", &[("session_id", &session_id)]);
                    disconnect_deadline = None;
                    last_seen_clock = SystemTime::now();
                    emit(TransportEvent::Ready);
                    continue;
                }
                Verdict::NeedsNewSession if Resume::recent(resume) < MAX_RESUMES => {
                    retry = true;
                    resuming = true;
                }
                Verdict::Cancelled => {}
                _ => emit(TransportEvent::Error("连接断开".to_string())),
            }
            break;
        }
        let deadline_opt = disconnect_deadline;
        tokio::select! {
            ctrl = cmd_rx.recv() => {
                match ctrl {
                    Some(SessionControl::SendText(text)) => {
                        if text.len() > MAX_USER_TEXT_BYTES {
                            logger::warn(
                                "datachannel.text_too_large",
                                &[("bytes", &text.len().to_string())],
                            );
                            emit(TransportEvent::Notice("文本超限".to_string()));
                            continue;
                        }
                        let payload = json!({
                            "event_id": event_id(),
                            "type": "input.text.append",
                            "text": text,
                            "source": "typed",
                            "submission_id": Uuid::new_v4().to_string()
                        })
                        .to_string();
                        if let Ok(mut log) = log.lock() {
                            let short: String = text.chars().take(300).collect();
                            log.remember("user", format!("typed {:?}", short));
                        }
                        if payload.len() > MAX_DC_MESSAGE_BYTES {
                            logger::warn(
                                "datachannel.payload_too_large",
                                &[("op", "text"), ("bytes", &payload.len().to_string())],
                            );
                            emit(TransportEvent::Notice("消息过长".to_string()));
                            continue;
                        }
                        if let Err(e) = dc.send_text(payload).await {
                            logger::warn(
                                "datachannel.send_failed",
                                &[("op", "text"), ("error", &e.to_string())],
                            );
                        }
                    }
                    Some(SessionControl::AckCommands { results, held_modifiers }) => {
                        let payload = json!({
                            "event_id": event_id(),
                            "type": "computer.command.results",
                            "results": results,
                            "held_modifiers": held_modifiers
                        })
                        .to_string();
                        if payload.len() > MAX_DC_MESSAGE_BYTES {
                            logger::warn(
                                "datachannel.payload_too_large",
                                &[("op", "ack"), ("bytes", &payload.len().to_string())],
                            );
                            continue;
                        }
                        if let Err(e) = dc.send_text(payload).await {
                            logger::warn(
                                "datachannel.send_failed",
                                &[("op", "ack"), ("error", &e.to_string())],
                            );
                        }
                    }
                    Some(SessionControl::Disconnect) | None => {
                        break;
                    }
                }
            }
            Some(sig) = abort_rx.recv() => {
                match sig {
                    AbortSignal::Immediate(reason) => {
                        logger::warn("session.transport_abort", &[("session_id", &session_id), ("reason", reason)]);
                        if ready_seen.load(Ordering::Acquire) {
                            transport_dead = true;
                            trouble = Some(reason);
                            continue;
                        }
                        retry = can_retry;
                        resuming = !can_retry && can_resume_again();
                        break;
                    }
                    AbortSignal::PathsLost => {
                        // It may have recovered while this signal was waiting its turn.
                        if ready_seen.load(Ordering::Acquire) && paths_lost.load(Ordering::Acquire) {
                            trouble = Some("paths_lost");
                        }
                    }
                    AbortSignal::IceDisconnected => {
                        ice_disc = true;
                        if disconnect_deadline.is_none() {
                            disconnect_deadline = Some(
                                tokio::time::Instant::now() + LIVE_DISCONNECT_GRACE,
                            );
                            logger::warn("session.ice_disconnect_grace_started", &[("session_id", &session_id)]);
                            emit(TransportEvent::Notice("网络波动…".to_string()));
                        }
                    }
                    AbortSignal::PcDisconnected => {
                        pc_disc = true;
                        if disconnect_deadline.is_none() {
                            disconnect_deadline = Some(
                                tokio::time::Instant::now() + LIVE_DISCONNECT_GRACE,
                            );
                            logger::warn("session.pc_disconnect_grace_started", &[("session_id", &session_id)]);
                            emit(TransportEvent::Notice("网络波动…".to_string()));
                        }
                    }
                    AbortSignal::IceRecovered => {
                        ice_disc = false;
                        if !pc_disc && disconnect_deadline.take().is_some() {
                            logger::info("session.ice_recovered", &[("session_id", &session_id)]);
                        }
                    }
                    AbortSignal::PcRecovered => {
                        pc_disc = false;
                        if !ice_disc && disconnect_deadline.take().is_some() {
                            logger::info("session.pc_recovered", &[("session_id", &session_id)]);
                        }
                    }
                }
            }
            _ = async {
                if let Some(deadline) = deadline_opt {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    std::future::pending::<()>().await;
                }
            }, if deadline_opt.is_some() => {
                logger::warn(
                    "session.disconnect_grace_expired",
                    &[
                        ("session_id", &session_id),
                        ("ice_disconnected", if ice_disc { "true" } else { "false" }),
                        ("pc_disconnected", if pc_disc { "true" } else { "false" }),
                    ],
                );
                disconnect_deadline = None;
                if ready_seen.load(Ordering::Acquire) {
                    trouble = Some("disconnected");
                }
            }
            _ = clock_check.tick() => {
                let now = SystemTime::now();
                let gap = now.duration_since(last_seen_clock).unwrap_or_default();
                last_seen_clock = now;
                if gap > SLEEP_GAP {
                    logger::warn("session.clock_jump", &[("session_id", &session_id), ("gap_sec", &gap.as_secs().to_string())]);
                    emit(TransportEvent::Error("连接断开".to_string()));
                    break;
                }
            }
            _ = &mut ice_timeout, if !ice_checked && !ready_done => {
                ice_checked = true;
                if ice_connected.load(Ordering::Acquire) {
                    continue;
                }
                logger::warn(
                    "session.ice_timeout",
                    &[("session_id", &session_id), ("attempt", &attempt.to_string())],
                );
                if can_retry {
                    retry = true;
                } else if can_resume_again() {
                    resuming = true;
                } else {
                    emit(TransportEvent::Error("语音线路连接超时".to_string()));
                }
                break;
            }
            _ = &mut ready_timeout, if !ready_done => {
                if ready_seen.load(Ordering::Acquire) {
                    continue;
                }
                logger::warn(
                    "session.ready_timeout",
                    &[
                        ("session_id", &session_id),
                        ("dc_open", if dc_open_seen.load(Ordering::Relaxed) { "true" } else { "false" }),
                        ("attempt", &attempt.to_string()),
                    ],
                );
                if can_retry {
                    retry = true;
                } else if can_resume_again() {
                    resuming = true;
                } else {
                    emit(TransportEvent::Error("语音数据通道握手超时".to_string()));
                }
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
                            hb_fail_count = 0;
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
                            let body_txt = if code == 403 {
                                r.text().await.unwrap_or_default()
                            } else {
                                String::new()
                            };
                            emit(TransportEvent::Heartbeat {
                                session_id: session_id.clone(),
                                delta_sec: 0,
                                total_billed_sec,
                                status_code: code,
                            });
                            if code == 401 {
                                emit(TransportEvent::Error("API Key 无效 (401)".to_string()));
                                skip_hangup = true;
                                break;
                            } else if code == 402 {
                                emit(TransportEvent::Error("余额不足，会话已结束 (402)".to_string()));
                                skip_hangup = true;
                                break;
                            } else if code == 403 {
                                let msg = if is_quota_error_text(&body_txt) {
                                    "余额不足，会话已结束 (403 insufficient_user_quota)"
                                } else {
                                    "权限受限，会话已结束 (403)"
                                };
                                emit(TransportEvent::Error(msg.to_string()));
                                skip_hangup = true;
                                break;
                            } else if code == 404 {
                                logger::warn("session.heartbeat_not_found", &[("session_id", &session_id)]);
                                emit(TransportEvent::Error("会话已结束 (404)".to_string()));
                                skip_hangup = true;
                                break;
                            } else if code == 429 || code >= 500 {
                                hb_fail_count += 1;
                                logger::warn(
                                    "session.heartbeat_retryable_fail",
                                    &[
                                        ("session_id", &session_id),
                                        ("status", &code.to_string()),
                                        ("streak", &hb_fail_count.to_string()),
                                    ],
                                );
                                if hb_fail_count >= HEARTBEAT_CONSECUTIVE_FAIL_LIMIT {
                                    emit(TransportEvent::Error("心跳连续失败，会话已结束".to_string()));
                                    break;
                                }
                            }
                        }
                    }
                    Err(e) => {
                        hb_fail_count += 1;
                        logger::warn(
                            "session.heartbeat_err",
                            &[
                                ("error", &e.to_string()),
                                ("streak", &hb_fail_count.to_string()),
                            ],
                        );
                        if hb_fail_count >= HEARTBEAT_CONSECUTIVE_FAIL_LIMIT {
                            emit(TransportEvent::Error("心跳网络连续失败，会话已结束".to_string()));
                            break;
                        }
                    }
                }
            }
        }
    }

    // Clean teardown + hangup billing settlement
    if !ready_seen.load(Ordering::Acquire) {
        log_ice_stats(&pc, &session_id).await;
    }
    if retry || resuming {
        muted.store(true, Ordering::Release);
    }
    drop(mux);
    capture_pipeline.stop_async().await;
    audio_pipeline.stop();
    let _ = dc.close().await;
    let _ = pc.close().await;

    if !session_id.is_empty() && !skip_hangup {
        if retry || resuming {
            // Release the abandoned session in the background: the user is waiting for the next one.
            let (http, base, sid, key) =
                (http.clone(), active_base.clone(), session_id.clone(), params.api_key.clone());
            tokio::spawn(async move {
                send_hangup(&http, &base, &sid, &key, 0).await;
            });
        } else {
            total_billed_sec = send_hangup(
                &http,
                &active_base,
                &session_id,
                &params.api_key,
                total_billed_sec,
            )
            .await;
        }
    }

    if (retry || resuming) && !check_cancelled(cmd_rx) {
        return match (retry, resuming) {
            (true, true) => SessionOutcome::Resume,
            (true, false) => SessionOutcome::RetryTransport,
            _ => SessionOutcome::RetryResume,
        };
    }
    muted.store(false, Ordering::Release);

    emit(TransportEvent::Disconnected {
        session_id,
        total_billed_sec,
    });
    SessionOutcome::Finished
}

enum Verdict {
    MediaIsBack,
    NeedsNewSession,
    GaveUp,
    Cancelled,
}

/// The network under a running session is gone. If it comes back soon the session simply goes on. If
/// the gateway answers but the media does not, only a new session helps: the provider cannot move a
/// session to a new connection.
async fn wait_for_network(
    http: &reqwest::Client,
    base: &str,
    api_key: &str,
    cmd_rx: &mut mpsc::UnboundedReceiver<SessionControl>,
    media_is_back: impl Fn() -> bool,
) -> Verdict {
    let until = Instant::now() + RESUME_WINDOW;
    let started = SystemTime::now();
    while Instant::now() < until && started.elapsed().unwrap_or_default() < RESUME_WINDOW + SLEEP_GAP {
        let reachable = http
            .get(format!("{}/v1/skydive/ice-servers", base))
            .timeout(Duration::from_millis(2500))
            .header("Authorization", format!("Bearer {}", api_key))
            .send()
            .await
            .is_ok();
        tokio::time::sleep(RECOVERY_CHECK).await;
        if check_cancelled(cmd_rx) {
            return Verdict::Cancelled;
        }
        if media_is_back() {
            return Verdict::MediaIsBack;
        }
        if reachable {
            return Verdict::NeedsNewSession;
        }
    }
    Verdict::GaveUp
}

/// Forward events to the UI, holding back what only concerns an attempt that will be retried.
fn gated_emitter(
    emit: Arc<dyn Fn(TransportEvent) + Send + Sync>,
    muted: Arc<AtomicBool>,
    ready_seen: Arc<AtomicBool>,
    can_retry: bool,
) -> Arc<dyn Fn(TransportEvent) + Send + Sync> {
    Arc::new(move |event| {
        if muted.load(Ordering::Acquire) {
            return;
        }
        // Once the session runs, `run_session` itself recovers it or ends it with an error.
        let handled = can_retry || ready_seen.load(Ordering::Acquire);
        if handled && is_transport_failure(&event) {
            return;
        }
        emit(event);
    })
}

fn is_transport_failure(event: &TransportEvent) -> bool {
    match event {
        TransportEvent::IceStateChanged(state) | TransportEvent::PeerStateChanged(state) => {
            matches!(state.as_str(), "failed" | "closed" | "disconnected")
        }
        _ => false,
    }
}

/// Speech playback health for the last interval. Numbers only.
fn log_playback_stats(audio: &AudioPipeline, buffered_ms: &mut Vec<f64>, session_id: &str) {
    if buffered_ms.is_empty() {
        return;
    }
    let (_, stats) = audio.playback_stats();
    let samples = std::mem::take(buffered_ms);
    logger::info(
        "session.latency",
        &[
            ("session_id", session_id),
            ("voice_buffer_ms_p50", &format!("{:.0}", percentile(&samples, 0.5))),
            ("voice_buffer_ms_p95", &format!("{:.0}", percentile(&samples, 0.95))),
            ("voice_underruns", &stats.underruns.to_string()),
            ("voice_dropped_ms", &format!("{:.0}", stats.dropped_ms)),
            ("voice_compressed_ms", &format!("{:.0}", stats.compressed_ms)),
            ("voice_silence_skipped_ms", &format!("{:.0}", stats.silence_skipped_ms)),
        ],
    );
}

/// Aggregate STUN counters tell apart "nothing went out", "nothing came back" and a local fault.
async fn log_ice_stats(pc: &RTCPeerConnection, session_id: &str) {
    let (mut pairs, mut sent, mut answered, mut inbound) = (0u64, 0u64, 0u64, 0u64);
    for report in pc.get_stats().await.reports.values() {
        if let StatsReportType::CandidatePair(pair) = report {
            pairs += 1;
            sent += pair.requests_sent;
            answered += pair.responses_received;
            inbound += u64::from(pair.packets_received);
        }
    }
    logger::warn(
        "session.ice_stats",
        &[
            ("session_id", session_id),
            ("pairs", &pairs.to_string()),
            ("requests_sent", &sent.to_string()),
            ("responses_received", &answered.to_string()),
            ("packets_received", &inbound.to_string()),
        ],
    );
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
    fn test_gated_emitter_hides_failures_of_a_retryable_attempt() {
        let seen = Arc::new(Mutex::new(0usize));
        let sink = Arc::clone(&seen);
        let muted = Arc::new(AtomicBool::new(false));
        let ready = Arc::new(AtomicBool::new(false));
        let emit = gated_emitter(
            Arc::new(move |_| *sink.lock().unwrap() += 1),
            Arc::clone(&muted),
            Arc::clone(&ready),
            true,
        );
        emit(TransportEvent::IceStateChanged("failed".into()));
        emit(TransportEvent::PeerStateChanged("closed".into()));
        assert_eq!(*seen.lock().unwrap(), 0);
        emit(TransportEvent::IceStateChanged("connected".into()));
        ready.store(true, Ordering::Release);
        emit(TransportEvent::IceStateChanged("failed".into()));
        assert_eq!(*seen.lock().unwrap(), 1, "a running session is recovered, not ended by the UI");
        emit(TransportEvent::Ready);
        assert_eq!(*seen.lock().unwrap(), 2);
        muted.store(true, Ordering::Release);
        emit(TransportEvent::Ready);
        assert_eq!(*seen.lock().unwrap(), 2);
    }

    #[test]
    fn test_session_log_keeps_what_the_user_asked_for() {
        let mut log = SessionLog::default();
        assert!(!log.context().contains("Most recent events"));
        log.remember("user", "typed \"打开设置\"".into());
        for _ in 0..40 {
            log.command(&json!({ "type": "computer.box" }));
        }
        log.command(&json!({ "type": "computer.text", "text": "hunter2" }));
        let context = log.context();
        assert!(context.contains("打开设置") && context.contains("assistant did box"));
        assert!(context.contains("typed 7 characters") && !context.contains("hunter2"));
        assert_eq!(log.0.len(), 13);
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
