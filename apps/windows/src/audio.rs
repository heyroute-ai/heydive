use crate::logger;
use audiopus::coder::{Decoder as OpusDecoder, Encoder as OpusEncoder};
use audiopus::{Application, Channels, SampleRate};
use bytes::Bytes;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream, StreamConfig};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;
use webrtc::media::Sample;
use webrtc::track::track_local::track_local_static_sample::TrackLocalStaticSample;

const OPUS_SAMPLE_RATE: u32 = 48_000;
const OPUS_FRAME_SAMPLES_PER_CH: usize = 960; // 20ms @ 48kHz
const OPUS_STEREO_FRAME_LEN: usize = OPUS_FRAME_SAMPLES_PER_CH * 2;
const MAX_PLAYBACK_SAMPLES: usize = OPUS_SAMPLE_RATE as usize * 2 * 10; // 10 seconds stereo cap
const VOICE_PREBUFFER_STEREO_SAMPLES: usize = (OPUS_SAMPLE_RATE as usize * 100 / 1000) * 2; // 100ms
const VOICE_MAX_LATENCY_STEREO_SAMPLES: usize = (OPUS_SAMPLE_RATE as usize * 360 / 1000) * 2; // 360ms cap
const VOICE_TRIM_TARGET_STEREO_SAMPLES: usize = (OPUS_SAMPLE_RATE as usize * 150 / 1000) * 2; // 150ms target
const VOICE_FADE_FRAMES: usize = 64;
const MIC_QUEUE_CAPACITY: usize = 64; // bounded queue (~1.28s) for strict ordering and backpressure

struct PlaybackPlayoutState {
    buf: VecDeque<f32>,
    prebuffering: bool,
    flushed: bool,
    read_pos_frames: f64,
    fade_in_frames: usize,
    fade_out_left: usize,
    last_l: f32,
    last_r: f32,
}

impl PlaybackPlayoutState {
    fn new() -> Self {
        Self {
            buf: VecDeque::with_capacity(OPUS_STEREO_FRAME_LEN * 8),
            prebuffering: true,
            flushed: false,
            read_pos_frames: 0.0,
            fade_in_frames: 0,
            fade_out_left: 0,
            last_l: 0.0,
            last_r: 0.0,
        }
    }

    fn clear(&mut self) {
        if !self.buf.is_empty() {
            self.fade_out_left = VOICE_FADE_FRAMES;
        }
        self.buf.clear();
        self.prebuffering = true;
        self.flushed = false;
        self.read_pos_frames = 0.0;
    }

    fn push_stereo(&mut self, samples: &[f32]) {
        if self.buf.len() + samples.len() > MAX_PLAYBACK_SAMPLES {
            let drop_n = (self.buf.len() + samples.len()).saturating_sub(MAX_PLAYBACK_SAMPLES);
            let to_drain = (drop_n.min(self.buf.len()) / 2) * 2;
            self.buf.drain(..to_drain);
        }
        self.buf.extend(samples);
        if self.buf.len() > VOICE_MAX_LATENCY_STEREO_SAMPLES {
            let drop_n = self.buf.len() - VOICE_TRIM_TARGET_STEREO_SAMPLES;
            let to_drain = (drop_n / 2) * 2;
            self.buf.drain(..to_drain);
            self.fade_in_frames = 0;
        }
    }

    fn fill_output(&mut self, out: &mut [f32], out_rate: u32, out_ch: usize) {
        let ch = out_ch.max(1);
        let frames = out.len() / ch;
        let step = OPUS_SAMPLE_RATE as f64 / out_rate.max(1) as f64;
        for fi in 0..frames {
            let (l, r) = if self.fade_out_left > 0 {
                let g = self.fade_out_left as f32 / VOICE_FADE_FRAMES as f32;
                self.fade_out_left -= 1;
                (self.last_l * g, self.last_r * g)
            } else {
                if self.prebuffering {
                    if self.buf.len() >= VOICE_PREBUFFER_STEREO_SAMPLES
                        || (self.flushed && self.buf.len() >= 2)
                    {
                        self.prebuffering = false;
                        self.fade_in_frames = 0;
                    } else {
                        let o = fi * ch;
                        out[o..o + ch].fill(0.0);
                        continue;
                    }
                }
                if self.buf.len() < 2 {
                    if !self.flushed && (self.last_l.abs() > 1e-5 || self.last_r.abs() > 1e-5) {
                        self.fade_out_left = VOICE_FADE_FRAMES;
                    }
                    self.prebuffering = true;
                    self.flushed = false;
                    self.read_pos_frames = 0.0;
                    let o = fi * ch;
                    out[o..o + ch].fill(0.0);
                    continue;
                }
                let frac = self.read_pos_frames as f32;
                let l0 = self.buf[0];
                let r0 = self.buf[1];
                let (l1, r1) = if self.buf.len() >= 4 {
                    (self.buf[2], self.buf[3])
                } else {
                    (l0, r0)
                };
                let mut l = l0 + (l1 - l0) * frac;
                let mut r = r0 + (r1 - r0) * frac;
                if self.fade_in_frames < VOICE_FADE_FRAMES {
                    let g = self.fade_in_frames as f32 / VOICE_FADE_FRAMES as f32;
                    l *= g;
                    r *= g;
                    self.fade_in_frames += 1;
                }
                self.last_l = l;
                self.last_r = r;
                self.read_pos_frames += step;
                let adv_frames = self.read_pos_frames.floor() as usize;
                if adv_frames > 0 {
                    self.read_pos_frames -= adv_frames as f64;
                    let drain = (adv_frames * 2).min(self.buf.len());
                    self.buf.drain(..drain);
                }
                (l, r)
            };
            let o = fi * ch;
            if ch == 1 {
                out[o] = (l + r) * 0.5;
            } else {
                out[o] = l;
                out[o + 1] = r;
                for c in 2..ch {
                    out[o + c] = 0.0;
                }
            }
        }
    }
}

pub struct AudioPipeline {
    stop_flag: Arc<AtomicBool>,
    playback_buf: Arc<Mutex<VecDeque<f32>>>,
    playout_state: Arc<Mutex<PlaybackPlayoutState>>,
    opus_decoder: Mutex<Option<OpusDecoder>>,
    mic_tx: Mutex<Option<mpsc::Sender<Sample>>>,
    _streams: Mutex<Vec<SendStream>>,
}

#[allow(dead_code)]
struct SendStream(Stream);
// SAFETY: cpal::Stream on Windows WASAPI is only held to keep the audio thread alive and dropped on stop.
unsafe impl Send for SendStream {}

impl AudioPipeline {
    pub fn start(
        audio_track: Arc<TrackLocalStaticSample>,
        mic_muted: Arc<AtomicBool>,
        on_notice: Arc<dyn Fn(String) + Send + Sync>,
    ) -> Self {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let playback_buf = Arc::new(Mutex::new(VecDeque::<f32>::with_capacity(
            OPUS_STEREO_FRAME_LEN * 8,
        )));
        let opus_decoder = OpusDecoder::new(SampleRate::Hz48000, Channels::Stereo).ok();
        let mut streams = Vec::new();
        let mut mic_tx_holder: Option<mpsc::Sender<Sample>> = None;

        let host = cpal::default_host();

        // 1. Start WASAPI default microphone capture -> linear resample 48kHz stereo -> Opus -> bounded mpsc -> single async writer
        match host.default_input_device() {
            Some(input_dev) => match input_dev.default_input_config() {
                Ok(default_cfg) => {
                    let in_rate = default_cfg.sample_rate().0;
                    let in_ch = default_cfg.channels() as usize;
                    let cfg: StreamConfig = default_cfg.clone().into();
                    let rt = tokio::runtime::Handle::current();

                    match OpusEncoder::new(SampleRate::Hz48000, Channels::Stereo, Application::Voip)
                    {
                        Ok(encoder) => {
                            let (mic_tx, mut mic_rx) = mpsc::channel::<Sample>(MIC_QUEUE_CAPACITY);
                            let stop_writer = Arc::clone(&stop_flag);
                            let track_writer = Arc::clone(&audio_track);
                            rt.spawn(async move {
                                while let Some(sample) = mic_rx.recv().await {
                                    if stop_writer.load(Ordering::Relaxed) {
                                        break;
                                    }
                                    if let Err(e) = track_writer.write_sample(&sample).await {
                                        logger::warn(
                                            "audio.mic_write_failed",
                                            &[("error", &e.to_string())],
                                        );
                                    }
                                }
                            });

                            let pcm_accum: Arc<Mutex<Vec<f32>>> =
                                Arc::new(Mutex::new(Vec::with_capacity(OPUS_STEREO_FRAME_LEN * 4)));
                            let stop_in = Arc::clone(&stop_flag);
                            let muted_in = Arc::clone(&mic_muted);
                            let tx_in = mic_tx.clone();
                            let dropped_frames = Arc::new(AtomicU64::new(0));

                            let handle_f32 = move |samples: &[f32]| {
                                if stop_in.load(Ordering::Relaxed) {
                                    return;
                                }
                                let muted = muted_in.load(Ordering::Relaxed);
                                let resampled = resample_to_48k_stereo(samples, in_ch, in_rate);
                                let mut acc = pcm_accum.lock().unwrap_or_else(|e| e.into_inner());
                                if muted {
                                    let new_len = acc.len() + resampled.len();
                                    acc.resize(new_len, 0.0);
                                } else {
                                    acc.extend_from_slice(&resampled);
                                }

                                let mut encoded = [0u8; 4000];
                                while acc.len() >= OPUS_STEREO_FRAME_LEN {
                                    let frame: Vec<f32> = acc.drain(..OPUS_STEREO_FRAME_LEN).collect();
                                    if let Ok(len) = encoder.encode_float(&frame, &mut encoded) {
                                        if len > 0 {
                                            let sample = Sample {
                                                data: Bytes::copy_from_slice(&encoded[..len]),
                                                duration: Duration::from_millis(20),
                                                ..Default::default()
                                            };
                                            if let Err(mpsc::error::TrySendError::Full(_)) =
                                                tx_in.try_send(sample)
                                            {
                                                let n = dropped_frames.fetch_add(1, Ordering::Relaxed) + 1;
                                                if n == 1 || n % 50 == 0 {
                                                    logger::warn(
                                                        "audio.mic_queue_full",
                                                        &[("dropped", &n.to_string())],
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                            };

                            let stream_res = match default_cfg.sample_format() {
                                SampleFormat::F32 => input_dev.build_input_stream(
                                    &cfg,
                                    move |data: &[f32], _| handle_f32(data),
                                    |err| logger::warn("audio.mic_err", &[("error", &err.to_string())]),
                                    None,
                                ),
                                SampleFormat::I16 => input_dev.build_input_stream(
                                    &cfg,
                                    move |data: &[i16], _| {
                                        let f: Vec<f32> =
                                            data.iter().map(|&s| s as f32 / 32768.0).collect();
                                        handle_f32(&f);
                                    },
                                    |err| logger::warn("audio.mic_err", &[("error", &err.to_string())]),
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
                                    |err| logger::warn("audio.mic_err", &[("error", &err.to_string())]),
                                    None,
                                ),
                                other => {
                                    logger::warn(
                                        "audio.mic_unsupported_format",
                                        &[("format", &format!("{:?}", other))],
                                    );
                                    Err(cpal::BuildStreamError::StreamConfigNotSupported)
                                }
                            };

                            match stream_res {
                                Ok(stream) => match stream.play() {
                                    Ok(()) => {
                                        logger::info(
                                            "audio.mic_started",
                                            &[
                                                ("rate", &in_rate.to_string()),
                                                ("channels", &in_ch.to_string()),
                                            ],
                                        );
                                        mic_tx_holder = Some(mic_tx);
                                        streams.push(SendStream(stream));
                                    }
                                    Err(e) => {
                                        logger::warn(
                                            "audio.mic_play_failed",
                                            &[("error", &e.to_string())],
                                        );
                                        on_notice("无麦·仅听".to_string());
                                    }
                                },
                                Err(e) => {
                                    logger::warn(
                                        "audio.mic_build_failed",
                                        &[("error", &e.to_string())],
                                    );
                                    on_notice("无麦·仅听".to_string());
                                }
                            }
                        }
                        Err(e) => {
                            logger::warn(
                                "audio.opus_encoder_init_failed",
                                &[("error", &e.to_string())],
                            );
                            on_notice("无麦·仅听".to_string());
                        }
                    }
                }
                Err(e) => {
                    logger::warn("audio.mic_config_failed", &[("error", &e.to_string())]);
                    on_notice("无麦·仅听".to_string());
                }
            },
            None => {
                logger::warn("audio.mic_unavailable", &[("reason", "no_default_input_device")]);
                on_notice("无麦·仅听".to_string());
            }
        }

        // 2. Start WASAPI default speaker output <- remote Opus decoded 48kHz stereo ring buffer
        match host.default_output_device() {
            Some(output_dev) => match output_dev.default_output_config() {
                Ok(default_cfg) => {
                    let out_rate = default_cfg.sample_rate().0;
                    let out_ch = default_cfg.channels() as usize;
                    let cfg: StreamConfig = default_cfg.clone().into();
                    let pb = Arc::clone(&playback_buf);
                    let stop_out = Arc::clone(&stop_flag);

                    let fill_output = move |out: &mut [f32]| {
                        if stop_out.load(Ordering::Relaxed) {
                            out.fill(0.0);
                            return;
                        }
                        let mut guard = pb.lock().unwrap_or_else(|e| e.into_inner());
                        let frames = out.len() / out_ch.max(1);
                        let ratio = OPUS_SAMPLE_RATE as f64 / out_rate.max(1) as f64;
                        let needed_src_frames = ((frames as f64) * ratio).ceil() as usize;

                        if guard.len() < 2 {
                            out.fill(0.0);
                            return;
                        }

                        let avail_src_frames = (guard.len() / 2).min(needed_src_frames);
                        let mut src_stereo = Vec::with_capacity(avail_src_frames * 2);
                        for _ in 0..(avail_src_frames * 2) {
                            src_stereo.push(guard.pop_front().unwrap_or(0.0));
                        }
                        drop(guard);

                        for f in 0..frames {
                            let sf = ((f as f64) * ratio) as usize;
                            let (l, r) = if sf < avail_src_frames {
                                (src_stereo[sf * 2], src_stereo[sf * 2 + 1])
                            } else {
                                (0.0, 0.0)
                            };
                            let base = f * out_ch;
                            if out_ch == 1 {
                                out[base] = (l + r) * 0.5;
                            } else {
                                out[base] = l;
                                out[base + 1] = r;
                                for c in 2..out_ch {
                                    out[base + c] = 0.0;
                                }
                            }
                        }
                    };

                    let out_stream_res = match default_cfg.sample_format() {
                        SampleFormat::F32 => output_dev.build_output_stream(
                            &cfg,
                            move |data: &mut [f32], _| fill_output(data),
                            |err| logger::warn("audio.speaker_err", &[("error", &err.to_string())]),
                            None,
                        ),
                        SampleFormat::I16 => output_dev.build_output_stream(
                            &cfg,
                            move |data: &mut [i16], _| {
                                let mut tmp = vec![0.0f32; data.len()];
                                fill_output(&mut tmp);
                                for (dst, &src) in data.iter_mut().zip(tmp.iter()) {
                                    *dst = (src.clamp(-1.0, 1.0) * 32767.0) as i16;
                                }
                            },
                            |err| logger::warn("audio.speaker_err", &[("error", &err.to_string())]),
                            None,
                        ),
                        other => {
                            logger::warn(
                                "audio.speaker_unsupported_format",
                                &[("format", &format!("{:?}", other))],
                            );
                            Err(cpal::BuildStreamError::StreamConfigNotSupported)
                        }
                    };

                    match out_stream_res {
                        Ok(stream) => match stream.play() {
                            Ok(()) => {
                                logger::info(
                                    "audio.speaker_started",
                                    &[
                                        ("rate", &out_rate.to_string()),
                                        ("channels", &out_ch.to_string()),
                                    ],
                                );
                                streams.push(SendStream(stream));
                            }
                            Err(e) => {
                                logger::warn(
                                    "audio.speaker_play_failed",
                                    &[("error", &e.to_string())],
                                );
                                on_notice("无扬声器".to_string());
                            }
                        },
                        Err(e) => {
                            logger::warn(
                                "audio.speaker_build_failed",
                                &[("error", &e.to_string())],
                            );
                            on_notice("无扬声器".to_string());
                        }
                    }
                }
                Err(e) => {
                    logger::warn("audio.speaker_config_failed", &[("error", &e.to_string())]);
                    on_notice("无扬声器".to_string());
                }
            },
            None => {
                logger::warn(
                    "audio.speaker_unavailable",
                    &[("reason", "no_default_output_device")],
                );
                on_notice("无扬声器".to_string());
            }
        }

        Self {
            stop_flag,
            playback_buf,
            playout_state: Arc::new(Mutex::new(PlaybackPlayoutState::new())),
            opus_decoder: Mutex::new(opus_decoder),
            mic_tx: Mutex::new(mic_tx_holder),
            _streams: Mutex::new(streams),
        }
    }

    pub fn push_remote_opus(&self, packet: &[u8]) {
        if self.stop_flag.load(Ordering::Relaxed) || packet.is_empty() {
            return;
        }
        let mut dec_guard = self.opus_decoder.lock().unwrap_or_else(|e| e.into_inner());
        let Some(ref mut decoder) = *dec_guard else {
            return;
        };
        let mut pcm = [0.0f32; OPUS_STEREO_FRAME_LEN * 2];
        if let Ok(samples_per_ch) = decoder.decode_float(Some(packet), &mut pcm[..], false) {
            let total = samples_per_ch * 2;
            let mut pb = self.playback_buf.lock().unwrap_or_else(|e| e.into_inner());
            if pb.len() + total > MAX_PLAYBACK_SAMPLES {
                let drop_n = (pb.len() + total).saturating_sub(MAX_PLAYBACK_SAMPLES);
                let to_drain = drop_n.min(pb.len());
                pb.drain(..to_drain);
            }
            pb.extend(&pcm[..total]);
        }
    }

    pub fn clear_playback_buffer(&self) {
        if let Ok(mut pb) = self.playback_buf.lock() {
            pb.clear();
        }
        if let Ok(mut st) = self.playout_state.lock() {
            st.clear();
        }
    }

    pub fn flush_playback_buffer(&self) {
        if let Ok(mut st) = self.playout_state.lock() {
            st.flushed = true;
        }
    }

    pub fn push_pcm24k_mono(&self, pcm_le_bytes: &[u8]) {
        if self.stop_flag.load(Ordering::Relaxed) || pcm_le_bytes.len() < 2 {
            return;
        }
        let samples_24k: Vec<f32> = pcm_le_bytes
            .chunks_exact(2)
            .map(|b| i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0)
            .collect();
        let stereo_48k = resample_to_48k_stereo(&samples_24k, 1, 24_000);
        let mut st = self.playout_state.lock().unwrap_or_else(|e| e.into_inner());
        st.push_stereo(&stereo_48k);
    }

    pub fn start_pcm24k_mono(
        mic_muted: Arc<AtomicBool>,
        on_notice: Arc<dyn Fn(String) + Send + Sync>,
    ) -> (Self, mpsc::Receiver<Vec<u8>>) {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let playback_buf = Arc::new(Mutex::new(VecDeque::<f32>::new()));
        let playout_state = Arc::new(Mutex::new(PlaybackPlayoutState::new()));
        let (pcm_tx, pcm_rx) = mpsc::channel::<Vec<u8>>(MIC_QUEUE_CAPACITY);
        let mut streams = Vec::new();
        let host = cpal::default_host();

        if let Some(input_dev) = host.default_input_device() {
            if let Ok(default_cfg) = input_dev.default_input_config() {
                let in_rate = default_cfg.sample_rate().0;
                let in_ch = default_cfg.channels() as usize;
                let cfg: StreamConfig = default_cfg.clone().into();
                let acc = Arc::new(Mutex::new(Vec::<u8>::with_capacity(1920 * 4)));
                let stop_in = Arc::clone(&stop_flag);
                let muted_in = Arc::clone(&mic_muted);
                let tx_in = pcm_tx.clone();
                let push_f32 = move |samples: &[f32]| {
                    if stop_in.load(Ordering::Relaxed) || muted_in.load(Ordering::Relaxed) {
                        return;
                    }
                    let pcm24 = resample_to_24k_mono_i16_le(samples, in_ch, in_rate);
                    let mut buf = acc.lock().unwrap_or_else(|e| e.into_inner());
                    buf.extend_from_slice(&pcm24);
                    while buf.len() >= 1920 {
                        let chunk: Vec<u8> = buf.drain(..1920).collect();
                        let _ = tx_in.try_send(chunk);
                    }
                };
                let stream_res = match default_cfg.sample_format() {
                    SampleFormat::F32 => input_dev.build_input_stream(
                        &cfg,
                        move |data: &[f32], _| push_f32(data),
                        |err| logger::warn("audio.voice_mic_err", &[("error", &err.to_string())]),
                        None,
                    ),
                    SampleFormat::I16 => input_dev.build_input_stream(
                        &cfg,
                        move |data: &[i16], _| {
                            let f: Vec<f32> = data.iter().map(|&s| s as f32 / 32768.0).collect();
                            push_f32(&f);
                        },
                        |err| logger::warn("audio.voice_mic_err", &[("error", &err.to_string())]),
                        None,
                    ),
                    SampleFormat::U16 => input_dev.build_input_stream(
                        &cfg,
                        move |data: &[u16], _| {
                            let f: Vec<f32> =
                                data.iter().map(|&s| (s as f32 - 32768.0) / 32768.0).collect();
                            push_f32(&f);
                        },
                        |err| logger::warn("audio.voice_mic_err", &[("error", &err.to_string())]),
                        None,
                    ),
                    _ => Err(cpal::BuildStreamError::StreamConfigNotSupported),
                };
                if let Ok(stream) = stream_res {
                    if stream.play().is_ok() {
                        streams.push(SendStream(stream));
                    }
                }
            } else {
                on_notice("无法读取麦克风配置".to_string());
            }
        } else {
            on_notice("未检测到可用麦克风".to_string());
        }

        if let Some(output_dev) = host.default_output_device() {
            if let Ok(default_cfg) = output_dev.default_output_config() {
                let out_rate = default_cfg.sample_rate().0;
                let out_ch = default_cfg.channels() as usize;
                let cfg: StreamConfig = default_cfg.clone().into();
                let st = Arc::clone(&playout_state);
                let stop_out = Arc::clone(&stop_flag);
                let fill = move |out: &mut [f32]| {
                    if stop_out.load(Ordering::Relaxed) {
                        out.fill(0.0);
                        return;
                    }
                    let mut guard = st.lock().unwrap_or_else(|e| e.into_inner());
                    guard.fill_output(out, out_rate, out_ch);
                };
                if let Ok(stream) = output_dev.build_output_stream(
                    &cfg,
                    move |data: &mut [f32], _| fill(data),
                    |err| logger::warn("audio.voice_out_err", &[("error", &err.to_string())]),
                    None,
                ) {
                    if stream.play().is_ok() {
                        streams.push(SendStream(stream));
                    }
                }
            }
        }

        (
            Self {
                stop_flag,
                playback_buf,
                playout_state,
                opus_decoder: Mutex::new(None),
                mic_tx: Mutex::new(None),
                _streams: Mutex::new(streams),
            },
            pcm_rx,
        )
    }

    pub fn stop(&self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        self.clear_playback_buffer();
        if let Ok(mut tx) = self.mic_tx.lock() {
            tx.take();
        }
        if let Ok(mut streams) = self._streams.lock() {
            streams.clear();
        }
    }
}

impl Drop for AudioPipeline {
    fn drop(&mut self) {
        self.stop();
    }
}

fn resample_to_24k_mono_i16_le(input: &[f32], in_ch: usize, in_rate: u32) -> Vec<u8> {
    if in_ch == 0 || in_rate == 0 || input.is_empty() {
        return Vec::new();
    }
    let in_frames = input.len() / in_ch;
    if in_frames == 0 {
        return Vec::new();
    }
    let max_idx = in_frames.saturating_sub(1);
    let out_frames = ((in_frames as u64 * 24_000u64) / in_rate as u64).max(1) as usize;
    let ratio = (in_rate as f64) / 24_000.0;
    let mut out = Vec::with_capacity(out_frames * 2);
    for of in 0..out_frames {
        let start = ((of as f64) * ratio).floor() as usize;
        let end = (((of + 1) as f64) * ratio)
            .floor()
            .max((start + 1) as f64) as usize;
        let start = start.min(max_idx);
        let end = end.min(in_frames).max(start + 1);
        let mut mono = 0.0f32;
        for fi in start..end {
            let base = fi * in_ch;
            let mut sum = 0.0f32;
            for ch in 0..in_ch {
                sum += input[base + ch];
            }
            mono += sum / in_ch as f32;
        }
        mono = (mono / (end - start) as f32).clamp(-1.0, 1.0);
        let sample = (mono * 32767.0) as i16;
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

fn resample_to_48k_stereo(input: &[f32], in_ch: usize, in_rate: u32) -> Vec<f32> {
    if in_ch == 0 || in_rate == 0 || input.is_empty() {
        return Vec::new();
    }
    let in_frames = input.len() / in_ch;
    if in_frames == 0 {
        return Vec::new();
    }
    if in_rate == OPUS_SAMPLE_RATE && in_ch == 2 {
        return input.to_vec();
    }
    let max_idx = in_frames.saturating_sub(1);
    let out_frames =
        ((in_frames as u64 * OPUS_SAMPLE_RATE as u64) / in_rate as u64).max(1) as usize;
    let mut out = Vec::with_capacity(out_frames * 2);
    let ratio = (in_rate as f64) / (OPUS_SAMPLE_RATE as f64);
    for of in 0..out_frames {
        let pos = (of as f64) * ratio;
        let idx0 = (pos.floor() as usize).min(max_idx);
        let idx1 = (idx0 + 1).min(max_idx);
        let frac = (pos - idx0 as f64).clamp(0.0, 1.0) as f32;
        let b0 = idx0 * in_ch;
        let b1 = idx1 * in_ch;
        let l0 = input[b0];
        let r0 = if in_ch >= 2 { input[b0 + 1] } else { l0 };
        let l1 = input[b1];
        let r1 = if in_ch >= 2 { input[b1 + 1] } else { l1 };
        out.push(l0 + (l1 - l0) * frac);
        out.push(r0 + (r1 - r0) * frac);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_linear_resample_mono_24k_to_stereo_48k() {
        let input = [0.0f32, 1.0f32];
        let out = resample_to_48k_stereo(&input, 1, 24_000);
        // 2 input frames @ 24k -> 4 output frames @ 48k stereo (8 samples)
        assert_eq!(out.len(), 8);
        assert!((out[0] - 0.0).abs() < 1e-5);
        assert!((out[2] - 0.5).abs() < 1e-5);
        assert!((out[4] - 1.0).abs() < 1e-5);
        assert!((out[6] - 1.0).abs() < 1e-5);
    }

    #[test]
    fn test_playback_prebuffer_and_flush() {
        let mut st = PlaybackPlayoutState::new();
        let short_chunk = vec![0.5f32; 200];
        st.push_stereo(&short_chunk);
        let mut out = vec![0.0f32; 128];
        st.fill_output(&mut out, 48_000, 2);
        assert!(out.iter().all(|&v| v == 0.0), "should stay silent until 180ms prebuffer or flush");

        st.flushed = true;
        st.fill_output(&mut out, 48_000, 2);
        assert!(out.iter().any(|&v| v > 0.0), "flush should release buffered short reply");
    }
}
