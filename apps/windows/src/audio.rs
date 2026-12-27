use crate::logger;
use audiopus::coder::{Decoder as OpusDecoder, Encoder as OpusEncoder};
use audiopus::{Application, Channels, SampleRate};
use bytes::Bytes;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream, StreamConfig};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use webrtc::media::Sample;
use webrtc::track::track_local::track_local_static_sample::TrackLocalStaticSample;

const OPUS_SAMPLE_RATE: u32 = 48_000;
const OPUS_FRAME_SAMPLES_PER_CH: usize = 960; // 20ms @ 48kHz
const OPUS_STEREO_FRAME_LEN: usize = OPUS_FRAME_SAMPLES_PER_CH * 2;
const MAX_PLAYBACK_SAMPLES: usize = OPUS_SAMPLE_RATE as usize * 2 * 2; // 2 seconds stereo cap

pub struct AudioPipeline {
    stop_flag: Arc<AtomicBool>,
    playback_buf: Arc<Mutex<VecDeque<f32>>>,
    opus_decoder: Mutex<Option<OpusDecoder>>,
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
    ) -> Self {
        let stop_flag = Arc::new(AtomicBool::new(false));
        let playback_buf = Arc::new(Mutex::new(VecDeque::<f32>::with_capacity(
            OPUS_STEREO_FRAME_LEN * 8,
        )));
        let opus_decoder = OpusDecoder::new(SampleRate::Hz48000, Channels::Stereo).ok();
        let mut streams = Vec::new();

        let host = cpal::default_host();

        // 1. Start WASAPI default microphone capture -> resample 48kHz stereo -> Opus -> WebRTC track
        if let Some(input_dev) = host.default_input_device() {
            if let Ok(default_cfg) = input_dev.default_input_config() {
                let in_rate = default_cfg.sample_rate().0;
                let in_ch = default_cfg.channels() as usize;
                let cfg: StreamConfig = default_cfg.clone().into();
                let rt = tokio::runtime::Handle::current();

                if let Ok(encoder) =
                    OpusEncoder::new(SampleRate::Hz48000, Channels::Stereo, Application::Voip)
                {
                    let pcm_accum: Arc<Mutex<Vec<f32>>> =
                        Arc::new(Mutex::new(Vec::with_capacity(OPUS_STEREO_FRAME_LEN * 4)));
                    let stop_in = Arc::clone(&stop_flag);
                    let muted_in = Arc::clone(&mic_muted);
                    let track_in = Arc::clone(&audio_track);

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
                                    let t = Arc::clone(&track_in);
                                    rt.spawn(async move {
                                        let _ = t.write_sample(&sample).await;
                                    });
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
                        _ => Err(cpal::BuildStreamError::StreamConfigNotSupported),
                    };

                    if let Ok(stream) = stream_res {
                        if stream.play().is_ok() {
                            logger::info(
                                "audio.mic_started",
                                &[
                                    ("rate", &in_rate.to_string()),
                                    ("channels", &in_ch.to_string()),
                                ],
                            );
                            streams.push(SendStream(stream));
                        }
                    }
                }
            }
        }

        // 2. Start WASAPI default speaker output <- remote Opus decoded 48kHz stereo ring buffer
        if let Some(output_dev) = host.default_output_device() {
            if let Ok(default_cfg) = output_dev.default_output_config() {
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
                    _ => Err(cpal::BuildStreamError::StreamConfigNotSupported),
                };

                if let Ok(stream) = out_stream_res {
                    if stream.play().is_ok() {
                        logger::info(
                            "audio.speaker_started",
                            &[
                                ("rate", &out_rate.to_string()),
                                ("channels", &out_ch.to_string()),
                            ],
                        );
                        streams.push(SendStream(stream));
                    }
                }
            }
        }

        Self {
            stop_flag,
            playback_buf,
            opus_decoder: Mutex::new(opus_decoder),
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
    }

    pub fn stop(&self) {
        self.stop_flag.store(true, Ordering::Relaxed);
        self.clear_playback_buffer();
        if let Ok(mut streams) = self._streams.lock() {
            streams.clear();
        }
    }
}

fn resample_to_48k_stereo(input: &[f32], in_ch: usize, in_rate: u32) -> Vec<f32> {
    if in_ch == 0 || in_rate == 0 || input.is_empty() {
        return Vec::new();
    }
    let in_frames = input.len() / in_ch;
    if in_rate == OPUS_SAMPLE_RATE && in_ch == 2 {
        return input.to_vec();
    }
    let out_frames = ((in_frames as u64 * OPUS_SAMPLE_RATE as u64) / in_rate as u64).max(1) as usize;
    let mut out = Vec::with_capacity(out_frames * 2);
    for of in 0..out_frames {
        let pos = (of as f64) * (in_rate as f64) / (OPUS_SAMPLE_RATE as f64);
        let idx = (pos as usize).min(in_frames.saturating_sub(1));
        let base = idx * in_ch;
        let l = input[base];
        let r = if in_ch >= 2 { input[base + 1] } else { l };
        out.push(l);
        out.push(r);
    }
    out
}
