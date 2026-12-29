use crate::config;
use crate::logger;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream, StreamConfig};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const DICTATION_SAMPLE_RATE: u32 = 16_000;
pub const DEFAULT_CONTEXT_WINDOW_CHARS: usize = 80;

/// Deterministic VAD chunking policy aligned with backend minimum billable transcription duration (10s)
/// to avoid billing amplification on short utterances while enabling automatic progressive commit on long speech.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DictationChunkPolicy {
    pub sample_rate: u32,
    pub min_final_duration_sec: f64,
    pub min_progressive_tail_sec: f64,
    pub min_auto_split_duration_sec: f64,
    pub max_chunk_duration_sec: f64,
    pub silence_hold_sec: f64,
    pub silence_rms_threshold: f32,
    pub overlap_duration_sec: f64,
}

impl Default for DictationChunkPolicy {
    fn default() -> Self {
        Self {
            sample_rate: DICTATION_SAMPLE_RATE,
            min_final_duration_sec: 0.35,
            min_progressive_tail_sec: 0.40,
            min_auto_split_duration_sec: 9.0,
            max_chunk_duration_sec: 25.0,
            silence_hold_sec: 0.55,
            silence_rms_threshold: 0.012,
            overlap_duration_sec: 0.15,
        }
    }
}

impl DictationChunkPolicy {
    pub fn overlap_samples(&self) -> usize {
        ((self.sample_rate as f64) * self.overlap_duration_sec)
            .round()
            .max(0.0) as usize
    }

    /// Returns `true` when buffered audio should be split into a progressive chunk mid-recording.
    pub fn should_auto_split(&self, buffered_samples: usize, silent_duration_sec: f64) -> bool {
        let dur = buffered_samples as f64 / (self.sample_rate.max(1) as f64);
        if dur >= self.max_chunk_duration_sec {
            return true;
        }
        dur >= self.min_auto_split_duration_sec && silent_duration_sec >= self.silence_hold_sec
    }
}

/// Pure, deterministic VAD segmenter that buffers 16kHz mono PCM16 samples and emits
/// standard 44-byte WAV chunks when VAD silence or the 25s hard cap triggers.
pub struct DictationSegmenter {
    policy: DictationChunkPolicy,
    pcm_samples: Vec<i16>,
    silent_duration_sec: f64,
}

impl DictationSegmenter {
    pub fn new(policy: DictationChunkPolicy) -> Self {
        Self {
            policy,
            pcm_samples: Vec::with_capacity(policy.sample_rate as usize * 12),
            silent_duration_sec: 0.0,
        }
    }

    pub fn reset(&mut self) {
        self.pcm_samples.clear();
        self.silent_duration_sec = 0.0;
    }

    /// Feed resampled 16kHz mono PCM16 samples along with the input buffer RMS level.
    /// Returns `Some((wav_bytes, duration_sec))` when an auto-split chunk is ready.
    pub fn push_pcm(&mut self, samples: &[i16], rms: f32) -> Option<(Vec<u8>, f64)> {
        if samples.is_empty() {
            return None;
        }
        let chunk_dur = samples.len() as f64 / (self.policy.sample_rate.max(1) as f64);
        self.pcm_samples.extend_from_slice(samples);
        if rms < self.policy.silence_rms_threshold {
            self.silent_duration_sec += chunk_dur;
        } else {
            self.silent_duration_sec = 0.0;
        }

        if self
            .policy
            .should_auto_split(self.pcm_samples.len(), self.silent_duration_sec)
        {
            let snapshot = std::mem::take(&mut self.pcm_samples);
            let keep_tail = self.policy.overlap_samples().min(snapshot.len());
            if keep_tail > 0 {
                self.pcm_samples = snapshot[snapshot.len() - keep_tail..].to_vec();
            }
            self.silent_duration_sec = 0.0;
            let dur = snapshot.len() as f64 / (self.policy.sample_rate.max(1) as f64);
            let wav = encode_wav_pcm16_mono(&snapshot, self.policy.sample_rate);
            return Some((wav, dur));
        }

        None
    }

    /// Flush remaining buffered audio on stop. Returns `None` if remaining audio is too short.
    pub fn finish(&mut self, had_progressive_chunks: bool) -> Option<(Vec<u8>, f64)> {
        let samples = std::mem::take(&mut self.pcm_samples);
        self.silent_duration_sec = 0.0;
        let min_sec = if had_progressive_chunks {
            self.policy.min_progressive_tail_sec
        } else {
            self.policy.min_final_duration_sec
        };
        let min_samples = ((self.policy.sample_rate as f64) * min_sec).round() as usize;
        if samples.len() < min_samples {
            return None;
        }
        let dur = samples.len() as f64 / (self.policy.sample_rate.max(1) as f64);
        let wav = encode_wav_pcm16_mono(&samples, self.policy.sample_rate);
        Some((wav, dur))
    }
}

/// Ensures transcribed chunks are committed strictly in capture order (`0, 1, 2...`),
/// discards stale responses from cancelled/previous sessions, skips failed chunks without deadlocking,
/// and maintains a rolling 80-char context prompt for consistent punctuation & terminology.
#[derive(Debug, Default)]
pub struct OrderedTranscriptCommitter {
    session_generation: u64,
    next_alloc_seq: usize,
    next_commit_seq: usize,
    pending_results: HashMap<usize, Option<String>>,
    full_transcript: String,
}

impl OrderedTranscriptCommitter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn session_generation(&self) -> u64 {
        self.session_generation
    }

    pub fn begin_new_session(&mut self) -> u64 {
        self.session_generation = self.session_generation.wrapping_add(1);
        self.next_alloc_seq = 0;
        self.next_commit_seq = 0;
        self.pending_results.clear();
        self.full_transcript.clear();
        self.session_generation
    }

    pub fn allocate_seq(&mut self, generation: u64) -> Option<usize> {
        if generation != self.session_generation {
            return None;
        }
        let seq = self.next_alloc_seq;
        self.next_alloc_seq += 1;
        Some(seq)
    }

    /// Returns up to the last `max_chars` Unicode scalar values of committed transcript
    /// to seed the next transcription `prompt`.
    pub fn recent_context_prompt(&self, max_chars: usize) -> String {
        if self.full_transcript.is_empty() || max_chars == 0 {
            return String::new();
        }
        let total = self.full_transcript.chars().count();
        if total <= max_chars {
            return self.full_transcript.clone();
        }
        self.full_transcript
            .chars()
            .skip(total - max_chars)
            .collect()
    }

    pub fn accumulated_text(&self) -> &str {
        &self.full_transcript
    }

    /// Records a chunk completion (`None` means chunk failed or was empty) and drains all
    /// contiguous ready chunks starting at `next_commit_seq` in strict ascending order.
    pub fn receive(&mut self, generation: u64, seq: usize, text: Option<String>) -> Vec<String> {
        if generation != self.session_generation || seq < self.next_commit_seq {
            return Vec::new();
        }
        let normalized = text
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty());
        self.pending_results.insert(seq, normalized);

        let mut ready = Vec::new();
        while let Some(entry) = self.pending_results.remove(&self.next_commit_seq) {
            self.next_commit_seq += 1;
            if let Some(valid) = entry {
                self.full_transcript.push_str(&valid);
                ready.push(valid);
            }
        }
        ready
    }

    pub fn has_in_flight_chunks(&self) -> bool {
        self.next_commit_seq < self.next_alloc_seq
    }
}

/// Encode 16-bit signed mono PCM samples into a standard 44-byte RIFF/WAVE payload.
pub fn encode_wav_pcm16_mono(samples: &[i16], sample_rate: u32) -> Vec<u8> {
    let data_size = (samples.len() * 2) as u32;
    let chunk_size = 36u32.saturating_add(data_size);
    let byte_rate = sample_rate.saturating_mul(2);
    let mut out = Vec::with_capacity(44 + data_size as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&chunk_size.to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes()); // PCM fmt chunk size
    out.extend_from_slice(&1u16.to_le_bytes()); // AudioFormat = 1 (PCM)
    out.extend_from_slice(&1u16.to_le_bytes()); // NumChannels = 1 (mono)
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&byte_rate.to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes()); // BlockAlign = 2
    out.extend_from_slice(&16u16.to_le_bytes()); // BitsPerSample = 16
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_size.to_le_bytes());
    for &s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

/// Box-filter downsample interleaved f32 PCM to 16kHz mono i16 PCM and compute buffer RMS.
pub fn resample_to_16k_mono_i16(input: &[f32], in_ch: usize, in_rate: u32) -> (Vec<i16>, f32) {
    if in_ch == 0 || in_rate == 0 || input.is_empty() {
        return (Vec::new(), 0.0);
    }
    let in_frames = input.len() / in_ch;
    if in_frames == 0 {
        return (Vec::new(), 0.0);
    }

    let mut sum_sq: f64 = 0.0;
    for fi in 0..in_frames {
        let base = fi * in_ch;
        let mut mono = 0.0f32;
        for ch in 0..in_ch {
            mono += input[base + ch];
        }
        mono /= in_ch as f32;
        sum_sq += (mono as f64) * (mono as f64);
    }
    let rms = (sum_sq / in_frames as f64).sqrt() as f32;

    let max_idx = in_frames.saturating_sub(1);
    let out_frames =
        ((in_frames as u64 * DICTATION_SAMPLE_RATE as u64) / in_rate as u64).max(1) as usize;
    let ratio = (in_rate as f64) / (DICTATION_SAMPLE_RATE as f64);
    let mut out = Vec::with_capacity(out_frames);
    for of in 0..out_frames {
        let start = ((of as f64) * ratio).floor() as usize;
        let end = (((of + 1) as f64) * ratio)
            .floor()
            .max((start + 1) as f64) as usize;
        let start = start.min(max_idx);
        let end = end.min(in_frames).max(start + 1);
        let mut acc = 0.0f32;
        for fi in start..end {
            let base = fi * in_ch;
            let mut sum = 0.0f32;
            for ch in 0..in_ch {
                sum += input[base + ch];
            }
            acc += sum / in_ch as f32;
        }
        let avg = (acc / (end - start) as f32).clamp(-1.0, 1.0);
        out.push((avg * 32767.0) as i16);
    }
    (out, rms)
}

/// Foreground window guard: prevents accidental Ctrl+V paste into a different window
/// if the user switched focus while transcription was in flight.
pub fn should_commit_to_window(origin_hwnd: isize, current_hwnd: isize) -> bool {
    if origin_hwnd == 0 || current_hwnd == 0 {
        return true;
    }
    origin_hwnd == current_hwnd
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PasteOutcome {
    Pasted,
    WindowChanged,
    ClipboardFailed,
}

#[cfg(windows)]
pub fn current_foreground_window_id() -> isize {
    use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
    unsafe { GetForegroundWindow().0 as isize }
}

#[cfg(not(windows))]
pub fn current_foreground_window_id() -> isize {
    0
}

#[cfg(windows)]
pub fn paste_text_safely(text: &str, origin_hwnd: isize) -> PasteOutcome {
    use crate::input::SYNTHETIC_EXTRA_INFO_TAG;
    use windows::Win32::Foundation::{GlobalFree, HANDLE, HGLOBAL, HWND};
    use windows::Win32::System::DataExchange::{
        CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable,
        OpenClipboard, SetClipboardData,
    };
    use windows::Win32::System::Memory::{
        GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE,
    };
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP, VIRTUAL_KEY,
    };

    const CF_UNICODETEXT_FMT: u32 = 13;
    const VK_CONTROL: u16 = 0x11;
    const VK_V: u16 = 0x56;

    if !should_commit_to_window(origin_hwnd, current_foreground_window_id()) {
        return PasteOutcome::WindowChanged;
    }

    unsafe fn open_clipboard_with_retry() -> bool {
        for _ in 0..5 {
            if OpenClipboard(HWND::default()).is_ok() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        false
    }

    unsafe fn read_clipboard_text() -> Option<String> {
        if IsClipboardFormatAvailable(CF_UNICODETEXT_FMT).is_err() {
            return None;
        }
        let handle = GetClipboardData(CF_UNICODETEXT_FMT).ok()?;
        if handle.0.is_null() {
            return None;
        }
        let hglob = HGLOBAL(handle.0);
        let ptr = GlobalLock(hglob) as *const u16;
        if ptr.is_null() {
            return None;
        }
        let max_u16 = GlobalSize(hglob) / 2;
        let mut len = 0usize;
        while len < max_u16 && *ptr.add(len) != 0 {
            len += 1;
        }
        let slice = std::slice::from_raw_parts(ptr, len);
        let text = String::from_utf16_lossy(slice);
        let _ = GlobalUnlock(hglob);
        Some(text)
    }

    unsafe fn write_clipboard_text(text: &str) -> bool {
        if EmptyClipboard().is_err() {
            return false;
        }
        let wide: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
        let byte_len = wide.len() * std::mem::size_of::<u16>();
        let Ok(hglob) = GlobalAlloc(GMEM_MOVEABLE, byte_len) else {
            return false;
        };
        let dst = GlobalLock(hglob) as *mut u16;
        if dst.is_null() {
            let _ = GlobalFree(hglob);
            return false;
        }
        std::ptr::copy_nonoverlapping(wide.as_ptr(), dst, wide.len());
        let _ = GlobalUnlock(hglob);
        if SetClipboardData(CF_UNICODETEXT_FMT, HANDLE(hglob.0)).is_err() {
            let _ = GlobalFree(hglob);
            return false;
        }
        // Ownership of `hglob` transfers to the OS once SetClipboardData succeeds.
        true
    }

    unsafe {
        if !open_clipboard_with_retry() {
            return PasteOutcome::ClipboardFailed;
        }
        let previous = read_clipboard_text();
        let wrote = write_clipboard_text(text);
        let _ = CloseClipboard();
        if !wrote {
            return PasteOutcome::ClipboardFailed;
        }

        // Re-check foreground window right before synthetic Ctrl+V.
        if !should_commit_to_window(origin_hwnd, current_foreground_window_id()) {
            if let Some(prev) = previous {
                if open_clipboard_with_retry() {
                    let _ = write_clipboard_text(&prev);
                    let _ = CloseClipboard();
                }
            }
            return PasteOutcome::WindowChanged;
        }

        let inputs = [
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(VK_CONTROL),
                        wScan: 0,
                        dwFlags: Default::default(),
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            },
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(VK_V),
                        wScan: 0,
                        dwFlags: Default::default(),
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            },
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(VK_V),
                        wScan: 0,
                        dwFlags: KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            },
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(VK_CONTROL),
                        wScan: 0,
                        dwFlags: KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: SYNTHETIC_EXTRA_INFO_TAG,
                    },
                },
            },
        ];
        let _ = SendInput(&inputs, std::mem::size_of::<INPUT>() as i32);

        // Give the target app 120ms to read CF_UNICODETEXT before restoring the user's clipboard.
        std::thread::sleep(Duration::from_millis(120));
        if let Some(prev) = previous {
            if open_clipboard_with_retry() {
                let _ = write_clipboard_text(&prev);
                let _ = CloseClipboard();
            }
        }
        PasteOutcome::Pasted
    }
}

#[cfg(not(windows))]
pub fn paste_text_safely(_text: &str, origin_hwnd: isize) -> PasteOutcome {
    if !should_commit_to_window(origin_hwnd, current_foreground_window_id()) {
        return PasteOutcome::WindowChanged;
    }
    PasteOutcome::Pasted
}

/// Build an RFC 7578 `multipart/form-data` payload for `/v1/audio/transcriptions`.
pub fn build_transcription_multipart(
    boundary: &str,
    model: &str,
    language: &str,
    prompt: &str,
    wav_data: &[u8],
) -> Vec<u8> {
    let mut body = Vec::with_capacity(wav_data.len() + 512);
    let append_field = |buf: &mut Vec<u8>, name: &str, value: &str| {
        buf.extend_from_slice(format!("--{}\r\n", boundary).as_bytes());
        buf.extend_from_slice(
            format!("Content-Disposition: form-data; name=\"{}\"\r\n\r\n", name).as_bytes(),
        );
        buf.extend_from_slice(value.as_bytes());
        buf.extend_from_slice(b"\r\n");
    };

    append_field(&mut body, "model", model);
    if !language.is_empty() {
        append_field(&mut body, "language", language);
    }
    if !prompt.is_empty() {
        append_field(&mut body, "prompt", prompt);
    }

    body.extend_from_slice(format!("--{}\r\n", boundary).as_bytes());
    body.extend_from_slice(
        b"Content-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\n",
    );
    body.extend_from_slice(b"Content-Type: audio/wav\r\n\r\n");
    body.extend_from_slice(wav_data);
    body.extend_from_slice(format!("\r\n--{}--\r\n", boundary).as_bytes());
    body
}

/// One client for the whole process, so its connections are reused between uploads.
fn http_client() -> Result<reqwest::Client, String> {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    if let Some(client) = CLIENT.get() {
        return Ok(client.clone());
    }
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|e| format!("HTTP 客户端初始化失败: {}", e))?;
    Ok(CLIENT.get_or_init(|| client).clone())
}

/// Opens the HTTPS connection while the user is still talking, so the upload does not have to wait
/// for the TCP and TLS handshakes. Carries no credentials.
fn warm_up_connection(rt: &tokio::runtime::Handle, endpoint: Option<&String>) {
    let (Some(url), Ok(client)) = (endpoint.cloned(), http_client()) else {
        return;
    };
    rt.spawn(async move {
        let _ = client.head(url).send().await;
    });
}

/// Upload WAV audio to `{endpoint}/v1/audio/transcriptions` with automatic model fallback
/// (`gpt-4o-mini-transcribe` -> `whisper-1`) and multi-endpoint failover.
pub async fn transcribe_wav(
    wav_data: Vec<u8>,
    endpoints: &[String],
    api_key: &str,
    language: &str,
    prompt: &str,
) -> Result<String, String> {
    let client = http_client()?;

    let models = ["gpt-4o-mini-transcribe", "whisper-1"];
    let user_agent = format!("HeyDive/{} (Windows)", config::VERSION);
    let mut last_error = "语音识别服务不可达".to_string();

    for ep in endpoints {
        let base = ep.trim_end_matches('/');
        if base.is_empty() {
            continue;
        }
        let url = format!("{}/v1/audio/transcriptions", base);

        for model_name in models {
            let boundary = format!("----HeyDiveDictate{}", Uuid::new_v4().simple());
            let body =
                build_transcription_multipart(&boundary, model_name, language, prompt, &wav_data);
            let content_type = format!("multipart/form-data; boundary={}", boundary);

            let resp = client
                .post(&url)
                .header("Authorization", format!("Bearer {}", api_key))
                .header("X-HeyDive-Dictation", "1")
                .header("User-Agent", user_agent.as_str())
                .header("Content-Type", content_type)
                .body(body)
                .send()
                .await;

            match resp {
                Ok(r) => {
                    let code = r.status().as_u16();
                    let raw_text = r.text().await.unwrap_or_default();
                    if (200..300).contains(&code) {
                        if let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw_text) {
                            if let Some(txt) = val.get("text").and_then(|v| v.as_str()) {
                                return Ok(txt.trim().to_string());
                            }
                        }
                        return Ok(raw_text.trim().to_string());
                    } else if matches!(code, 401 | 402 | 403) {
                        return Err(format!("HTTP {}", code));
                    } else if code == 404 {
                        last_error = "当前线路暂不支持语音输入 (404)".to_string();
                        continue;
                    } else {
                        last_error = format!("识别失败 (HTTP {})", code);
                    }
                }
                Err(e) => {
                    last_error = format!("网络异常: {}", e);
                }
            }
        }
    }

    Err(last_error)
}

#[derive(Debug, Clone)]
pub enum DictationEvent {
    Started,
    ChunkCommitted { chars: usize },
    WindowChangedSkipped,
    Error(String),
    Finished,
}

#[allow(dead_code)]
struct SendStream(Stream);
// SAFETY: cpal::Stream on Windows WASAPI is only held to keep the capture thread alive and dropped on stop.
unsafe impl Send for SendStream {}

struct DictationRecorder {
    stop_flag: Arc<AtomicBool>,
    segmenter: Arc<Mutex<DictationSegmenter>>,
    _stream: SendStream,
}

impl DictationRecorder {
    fn start(
        policy: DictationChunkPolicy,
        on_chunk_ready: Arc<dyn Fn(Vec<u8>, f64) + Send + Sync>,
    ) -> Result<Self, String> {
        let host = cpal::default_host();
        let input_dev = host
            .default_input_device()
            .ok_or_else(|| "未检测到可用麦克风".to_string())?;
        let default_cfg = input_dev
            .default_input_config()
            .map_err(|e| format!("无法读取麦克风配置: {}", e))?;
        let in_rate = default_cfg.sample_rate().0;
        let in_ch = default_cfg.channels() as usize;
        let cfg: StreamConfig = default_cfg.clone().into();

        let stop_flag = Arc::new(AtomicBool::new(false));
        let segmenter = Arc::new(Mutex::new(DictationSegmenter::new(policy)));

        let stop_in = Arc::clone(&stop_flag);
        let seg_in = Arc::clone(&segmenter);
        let cb_in = Arc::clone(&on_chunk_ready);

        let handle_f32 = move |samples: &[f32]| {
            if stop_in.load(Ordering::Relaxed) {
                return;
            }
            let (pcm16, rms) = resample_to_16k_mono_i16(samples, in_ch, in_rate);
            if pcm16.is_empty() {
                return;
            }
            let split = {
                let mut guard = seg_in.lock().unwrap_or_else(|e| e.into_inner());
                guard.push_pcm(&pcm16, rms)
            };
            if let Some((wav, dur)) = split {
                cb_in(wav, dur);
            }
        };

        let stream = match default_cfg.sample_format() {
            SampleFormat::F32 => input_dev.build_input_stream(
                &cfg,
                move |data: &[f32], _| handle_f32(data),
                |err| logger::warn("dictation.mic_err", &[("error", &err.to_string())]),
                None,
            ),
            SampleFormat::I16 => input_dev.build_input_stream(
                &cfg,
                move |data: &[i16], _| {
                    let f: Vec<f32> = data.iter().map(|&s| s as f32 / 32768.0).collect();
                    handle_f32(&f);
                },
                |err| logger::warn("dictation.mic_err", &[("error", &err.to_string())]),
                None,
            ),
            SampleFormat::U16 => input_dev.build_input_stream(
                &cfg,
                move |data: &[u16], _| {
                    let f: Vec<f32> = data
                        .iter()
                        .map(|&s| (s as f32 - 32768.0) / 32768.0)
                        .collect();
                    handle_f32(&f);
                },
                |err| logger::warn("dictation.mic_err", &[("error", &err.to_string())]),
                None,
            ),
            other => {
                return Err(format!("不支持的麦克风采样格式: {:?}", other));
            }
        }
        .map_err(|e| format!("无法打开麦克风流: {}", e))?;

        stream
            .play()
            .map_err(|e| format!("无法启动麦克风采集: {}", e))?;

        logger::info(
            "dictation.mic_started",
            &[
                ("rate", &in_rate.to_string()),
                ("channels", &in_ch.to_string()),
            ],
        );

        Ok(Self {
            stop_flag,
            segmenter,
            _stream: SendStream(stream),
        })
    }

    fn finish(self, had_progressive_chunks: bool) -> Option<(Vec<u8>, f64)> {
        self.stop_flag.store(true, Ordering::Relaxed);
        drop(self._stream);
        let mut guard = self.segmenter.lock().unwrap_or_else(|e| e.into_inner());
        guard.finish(had_progressive_chunks)
    }

    fn cancel(self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        drop(self._stream);
        let mut guard = self.segmenter.lock().unwrap_or_else(|e| e.into_inner());
        guard.reset();
    }
}

/// High-level dictation session controller integrated with `capsule.rs`.
pub struct DictationController {
    recorder: Option<DictationRecorder>,
    committer: Arc<Mutex<OrderedTranscriptCommitter>>,
    origin_hwnd: isize,
    generation: u64,
    had_progressive_chunks: Arc<AtomicBool>,
    is_recording: Arc<AtomicBool>,
    finished_emitted: Arc<AtomicBool>,
}

impl Default for DictationController {
    fn default() -> Self {
        Self::new()
    }
}

impl DictationController {
    pub fn new() -> Self {
        Self {
            recorder: None,
            committer: Arc::new(Mutex::new(OrderedTranscriptCommitter::new())),
            origin_hwnd: 0,
            generation: 0,
            had_progressive_chunks: Arc::new(AtomicBool::new(false)),
            is_recording: Arc::new(AtomicBool::new(false)),
            finished_emitted: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn is_recording(&self) -> bool {
        self.is_recording.load(Ordering::Relaxed)
    }

    pub fn start(
        &mut self,
        rt: tokio::runtime::Handle,
        endpoints: Vec<String>,
        api_key: String,
        on_event: Arc<dyn Fn(DictationEvent) + Send + Sync>,
    ) -> Result<(), String> {
        if self.is_recording() {
            return Ok(());
        }
        let origin_hwnd = current_foreground_window_id();
        let generation = {
            let mut c = self.committer.lock().unwrap_or_else(|e| e.into_inner());
            c.begin_new_session()
        };
        self.origin_hwnd = origin_hwnd;
        self.generation = generation;
        self.had_progressive_chunks.store(false, Ordering::Relaxed);
        self.finished_emitted.store(false, Ordering::Relaxed);

        let committer_cb = Arc::clone(&self.committer);
        let had_prog_cb = Arc::clone(&self.had_progressive_chunks);
        let recording_cb = Arc::clone(&self.is_recording);
        let finished_cb = Arc::clone(&self.finished_emitted);
        let rt_cb = rt.clone();
        let endpoints_cb = endpoints.clone();
        let api_key_cb = api_key.clone();
        let on_event_cb = Arc::clone(&on_event);

        let recorder = DictationRecorder::start(
            DictationChunkPolicy::default(),
            Arc::new(move |wav, dur| {
                had_prog_cb.store(true, Ordering::Relaxed);
                let (seq_opt, prompt) = {
                    let mut c = committer_cb.lock().unwrap_or_else(|e| e.into_inner());
                    let seq = c.allocate_seq(generation);
                    let p = c.recent_context_prompt(DEFAULT_CONTEXT_WINDOW_CHARS);
                    (seq, p)
                };
                if let Some(seq) = seq_opt {
                    logger::info(
                        "dictation.chunk_split",
                        &[
                            ("seq", &seq.to_string()),
                            ("duration_sec", &format!("{:.2}", dur)),
                            ("bytes", &wav.len().to_string()),
                        ],
                    );
                    spawn_transcribe_and_commit(
                        &rt_cb,
                        Arc::clone(&committer_cb),
                        Arc::clone(&recording_cb),
                        Arc::clone(&finished_cb),
                        generation,
                        seq,
                        origin_hwnd,
                        wav,
                        endpoints_cb.clone(),
                        api_key_cb.clone(),
                        prompt,
                        Arc::clone(&on_event_cb),
                    );
                }
            }),
        )?;

        warm_up_connection(&rt, endpoints.first());
        self.recorder = Some(recorder);
        self.is_recording.store(true, Ordering::Relaxed);
        on_event(DictationEvent::Started);
        Ok(())
    }

    pub fn stop(
        &mut self,
        rt: &tokio::runtime::Handle,
        endpoints: Vec<String>,
        api_key: String,
        on_event: Arc<dyn Fn(DictationEvent) + Send + Sync>,
    ) {
        if !self.is_recording() {
            return;
        }
        self.is_recording.store(false, Ordering::Relaxed);
        let had_prog = self.had_progressive_chunks.load(Ordering::Relaxed);
        let tail = self.recorder.take().and_then(|r| r.finish(had_prog));

        if let Some((wav, dur)) = tail {
            let (seq_opt, prompt) = {
                let mut c = self.committer.lock().unwrap_or_else(|e| e.into_inner());
                let seq = c.allocate_seq(self.generation);
                let p = c.recent_context_prompt(DEFAULT_CONTEXT_WINDOW_CHARS);
                (seq, p)
            };
            if let Some(seq) = seq_opt {
                logger::info(
                    "dictation.tail_flush",
                    &[
                        ("seq", &seq.to_string()),
                        ("duration_sec", &format!("{:.2}", dur)),
                        ("bytes", &wav.len().to_string()),
                    ],
                );
                spawn_transcribe_and_commit(
                    rt,
                    Arc::clone(&self.committer),
                    Arc::clone(&self.is_recording),
                    Arc::clone(&self.finished_emitted),
                    self.generation,
                    seq,
                    self.origin_hwnd,
                    wav,
                    endpoints,
                    api_key,
                    prompt,
                    on_event,
                );
                return;
            }
        }

        let still_in_flight = self
            .committer
            .lock()
            .map(|c| c.has_in_flight_chunks())
            .unwrap_or(false);
        if !still_in_flight && !self.finished_emitted.swap(true, Ordering::Relaxed) {
            on_event(DictationEvent::Finished);
        }
    }

    pub fn cancel(&mut self) {
        self.is_recording.store(false, Ordering::Relaxed);
        self.finished_emitted.store(true, Ordering::Relaxed);
        if let Some(rec) = self.recorder.take() {
            rec.cancel();
        }
        if let Ok(mut c) = self.committer.lock() {
            c.begin_new_session();
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn spawn_transcribe_and_commit(
    rt: &tokio::runtime::Handle,
    committer: Arc<Mutex<OrderedTranscriptCommitter>>,
    is_recording: Arc<AtomicBool>,
    finished_emitted: Arc<AtomicBool>,
    generation: u64,
    seq: usize,
    origin_hwnd: isize,
    wav: Vec<u8>,
    endpoints: Vec<String>,
    api_key: String,
    prompt: String,
    on_event: Arc<dyn Fn(DictationEvent) + Send + Sync>,
) {
    rt.spawn(async move {
        let submitted = Instant::now();
        let res = transcribe_wav(wav, &endpoints, &api_key, "zh", &prompt).await;
        logger::info(
            "dictation.latency",
            &[
                ("seq", &seq.to_string()),
                ("transcribe_ms", &submitted.elapsed().as_millis().to_string()),
            ],
        );
        let (ready_chunks, in_flight, is_current_gen, err_msg) = match res {
            Ok(txt) => {
                let mut c = committer.lock().unwrap_or_else(|e| e.into_inner());
                let cur = c.session_generation() == generation;
                let ready = c.receive(generation, seq, Some(txt));
                (ready, c.has_in_flight_chunks(), cur, None)
            }
            Err(e) => {
                logger::warn(
                    "dictation.transcribe_failed",
                    &[("seq", &seq.to_string()), ("error", &e)],
                );
                let mut c = committer.lock().unwrap_or_else(|e| e.into_inner());
                let cur = c.session_generation() == generation;
                let ready = c.receive(generation, seq, None);
                (ready, c.has_in_flight_chunks(), cur, Some(e))
            }
        };

        if !is_current_gen {
            return;
        }

        if let Some(err) = err_msg {
            on_event(DictationEvent::Error(err));
        }

        if !ready_chunks.is_empty() {
            let combined = ready_chunks.join("");
            let chars = combined.chars().count();
            let paste_res = tokio::task::spawn_blocking(move || {
                paste_text_safely(&combined, origin_hwnd)
            })
            .await
            .unwrap_or(PasteOutcome::ClipboardFailed);

            match paste_res {
                PasteOutcome::Pasted => {
                    logger::info("dictation.committed", &[("chars", &chars.to_string())]);
                    on_event(DictationEvent::ChunkCommitted { chars });
                }
                PasteOutcome::WindowChanged => {
                    logger::warn("dictation.window_changed_skipped", &[("chars", &chars.to_string())]);
                    on_event(DictationEvent::WindowChangedSkipped);
                }
                PasteOutcome::ClipboardFailed => {
                    logger::warn("dictation.clipboard_failed", &[]);
                    on_event(DictationEvent::Error("剪贴板写入失败".to_string()));
                }
            }
        }

        if !is_recording.load(Ordering::Relaxed)
            && !in_flight
            && !finished_emitted.swap(true, Ordering::Relaxed)
        {
            on_event(DictationEvent::Finished);
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_wav_header_encoding() {
        let samples = vec![0i16, 16384i16, -16384i16, 32767i16];
        let wav = encode_wav_pcm16_mono(&samples, 16_000);
        assert_eq!(wav.len(), 44 + samples.len() * 2);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(u32::from_le_bytes([wav[4], wav[5], wav[6], wav[7]]), 36 + 8);
        assert_eq!(&wav[8..16], b"WAVEfmt ");
        assert_eq!(u32::from_le_bytes([wav[16], wav[17], wav[18], wav[19]]), 16);
        assert_eq!(u16::from_le_bytes([wav[20], wav[21]]), 1); // PCM
        assert_eq!(u16::from_le_bytes([wav[22], wav[23]]), 1); // mono
        assert_eq!(u32::from_le_bytes([wav[24], wav[25], wav[26], wav[27]]), 16_000);
        assert_eq!(u32::from_le_bytes([wav[28], wav[29], wav[30], wav[31]]), 32_000);
        assert_eq!(u16::from_le_bytes([wav[32], wav[33]]), 2); // block align
        assert_eq!(u16::from_le_bytes([wav[34], wav[35]]), 16); // bits per sample
        assert_eq!(&wav[36..40], b"data");
        assert_eq!(u32::from_le_bytes([wav[40], wav[41], wav[42], wav[43]]), 8);
        assert_eq!(i16::from_le_bytes([wav[46], wav[47]]), 16384);
        assert_eq!(i16::from_le_bytes([wav[48], wav[49]]), -16384);
    }

    #[test]
    fn test_vad_no_split_under_9s() {
        let mut seg = DictationSegmenter::new(DictationChunkPolicy::default());
        // 8.0s speech
        let speech_1s = vec![2000i16; 16_000];
        for _ in 0..8 {
            assert!(seg.push_pcm(&speech_1s, 0.08).is_none());
        }
        // 0.8s silence (total 8.8s < 9.0s) must NOT split
        let silence_08s = vec![0i16; 12_800];
        assert!(seg.push_pcm(&silence_08s, 0.002).is_none());
    }

    #[test]
    fn test_vad_splits_at_9s_with_silence() {
        let mut seg = DictationSegmenter::new(DictationChunkPolicy::default());
        let speech_1s = vec![2000i16; 16_000];
        for _ in 0..9 {
            assert!(seg.push_pcm(&speech_1s, 0.08).is_none());
        }
        // 0.30s silence -> below 0.55s threshold, no split yet
        let silence_03s = vec![0i16; 4_800];
        assert!(seg.push_pcm(&silence_03s, 0.005).is_none());
        // Another 0.30s silence -> total 0.60s >= 0.55s, triggers split!
        let split = seg.push_pcm(&silence_03s, 0.005);
        assert!(split.is_some());
        let (wav, dur) = split.unwrap();
        assert!(wav.len() > 44);
        assert!((dur - 9.6).abs() < 0.05);
    }

    #[test]
    fn test_vad_hard_cap_25s_without_silence() {
        let mut seg = DictationSegmenter::new(DictationChunkPolicy::default());
        let speech_1s = vec![3000i16; 16_000];
        for _ in 0..24 {
            assert!(seg.push_pcm(&speech_1s, 0.12).is_none());
        }
        // 25th second with loud speech (no silence) must force hard split
        let split = seg.push_pcm(&speech_1s, 0.12);
        assert!(split.is_some());
        let (_, dur) = split.unwrap();
        assert!((dur - 25.0).abs() < 0.05);
    }

    #[test]
    fn test_ordered_committer_reorders_2_1_0() {
        let mut c = OrderedTranscriptCommitter::new();
        let gen = c.begin_new_session();
        let s0 = c.allocate_seq(gen).unwrap();
        let s1 = c.allocate_seq(gen).unwrap();
        let s2 = c.allocate_seq(gen).unwrap();
        assert_eq!((s0, s1, s2), (0, 1, 2));

        // Out-of-order responses: 2 -> 1 -> 0
        assert!(c.receive(gen, s2, Some("第三段。".to_string())).is_empty());
        assert!(c.receive(gen, s1, Some("第二段，".to_string())).is_empty());
        let drained = c.receive(gen, s0, Some("第一段，".to_string()));
        assert_eq!(drained, vec!["第一段，", "第二段，", "第三段。"]);
        assert_eq!(c.accumulated_text(), "第一段，第二段，第三段。");
        assert!(!c.has_in_flight_chunks());
    }

    #[test]
    fn test_ordered_committer_skips_failed_chunk_without_deadlock() {
        let mut c = OrderedTranscriptCommitter::new();
        let gen = c.begin_new_session();
        let s0 = c.allocate_seq(gen).unwrap();
        let s1 = c.allocate_seq(gen).unwrap();
        let s2 = c.allocate_seq(gen).unwrap();

        assert!(c.receive(gen, s1, Some("继续正常落字".to_string())).is_empty());
        assert!(c.receive(gen, s2, Some("不卡死。".to_string())).is_empty());
        // Chunk 0 failed (None) -> must unblock chunks 1 and 2 immediately
        let drained = c.receive(gen, s0, None);
        assert_eq!(drained, vec!["继续正常落字", "不卡死。"]);
        assert!(!c.has_in_flight_chunks());
    }

    #[test]
    fn test_ordered_committer_discards_stale_session() {
        let mut c = OrderedTranscriptCommitter::new();
        let old_gen = c.begin_new_session();
        let old_seq = c.allocate_seq(old_gen).unwrap();

        let new_gen = c.begin_new_session();
        assert_ne!(old_gen, new_gen);
        assert!(c.allocate_seq(old_gen).is_none());
        assert!(c
            .receive(old_gen, old_seq, Some("旧会话迟到回包".to_string()))
            .is_empty());
        assert_eq!(c.accumulated_text(), "");
    }

    #[test]
    fn test_ordered_committer_80_char_sliding_window() {
        let mut c = OrderedTranscriptCommitter::new();
        let gen = c.begin_new_session();
        let s0 = c.allocate_seq(gen).unwrap();
        let long_text: String = (0..100).map(|i| if i < 20 { '甲' } else { '乙' }).collect();
        let _ = c.receive(gen, s0, Some(long_text));
        let prompt = c.recent_context_prompt(80);
        assert_eq!(prompt.chars().count(), 80);
        assert!(prompt.chars().all(|ch| ch == '乙'));
    }

    #[test]
    fn test_foreground_window_guard() {
        assert!(should_commit_to_window(1001, 1001));
        assert!(!should_commit_to_window(1001, 2002));
        assert!(should_commit_to_window(0, 2002));
    }

    #[test]
    fn test_multipart_body_format() {
        let wav = encode_wav_pcm16_mono(&[100, -100], 16_000);
        let body = build_transcription_multipart(
            "TESTBOUNDARY",
            "gpt-4o-mini-transcribe",
            "zh",
            "前文上下文",
            &wav,
        );
        let text = String::from_utf8_lossy(&body);
        assert!(text.contains("name=\"model\"\r\n\r\ngpt-4o-mini-transcribe"));
        assert!(text.contains("name=\"language\"\r\n\r\nzh"));
        assert!(text.contains("name=\"prompt\"\r\n\r\n前文上下文"));
        assert!(text.contains("filename=\"dictation.wav\""));
        assert!(text.contains("Content-Type: audio/wav"));
        assert!(text.ends_with("--TESTBOUNDARY--\r\n"));
    }
}
