//! Speaker-side playout buffer for assistant speech (48 kHz interleaved stereo).
//!
//! Same rules as `VoiceTimelineCore.playoutJS` on macOS: speech is never thrown away. When a
//! network stall leaves a backlog, the buffer catches up by skipping silence and splicing out
//! single pitch periods (tempo +25% at most, pitch unchanged). A sender that is simply faster than
//! real time is left alone, because its backlog is early speech rather than delay.

use std::collections::VecDeque;

pub const RATE: u32 = 48_000;
const MS: usize = RATE as usize / 1000;
const FADE_FRAMES: usize = 64;
const MIN_TARGET: usize = 60 * MS;
const START_TARGET: usize = 80 * MS;
const MAX_TARGET: usize = 240 * MS;
/// Memory guard only; reaching it is counted in `Stats::dropped_ms`.
const MAX_FRAMES: usize = 120_000 * MS;
const LAG_MIN: usize = MS * 5 / 2;
const LAG_MAX: usize = 15 * MS;
const MATCH: usize = 10 * MS;
const OVERLAP: usize = 5 * MS;
/// The pitch search looks at every 4th sample: speech pitch is far below that rate.
const STRIDE: usize = 4;

#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct Stats {
    pub underruns: u32,
    pub dropped_ms: f64,
    pub compressed_ms: f64,
    pub silence_skipped_ms: f64,
}

pub struct Playout {
    buf: VecDeque<f32>,
    target: usize,
    clock: f64,
    buffering: bool,
    flushed: bool,
    frac: f64,
    fade_in: usize,
    fade_out: usize,
    last: (f32, f32),
    waited_since: Option<f64>,
    starved_at: Option<f64>,
    clean_since: f64,
    since_splice: usize,
    window_start: f64,
    window_min: usize,
    window_in: usize,
    excess: usize,
    stats: Stats,
}

impl Default for Playout {
    fn default() -> Self {
        Self::new()
    }
}

impl Playout {
    pub fn new() -> Self {
        Self {
            buf: VecDeque::with_capacity(RATE as usize),
            target: START_TARGET,
            clock: 0.0,
            buffering: true,
            flushed: false,
            frac: 0.0,
            fade_in: 0,
            fade_out: 0,
            last: (0.0, 0.0),
            waited_since: None,
            starved_at: None,
            clean_since: 0.0,
            since_splice: 0,
            window_start: 0.0,
            window_min: usize::MAX,
            window_in: 0,
            excess: 0,
            stats: Stats::default(),
        }
    }

    /// Frames waiting to be played.
    pub fn queued(&self) -> usize {
        self.buf.len() / 2
    }

    pub fn queued_ms(&self) -> f64 {
        self.queued() as f64 / MS as f64
    }

    pub fn stats(&self) -> Stats {
        self.stats
    }

    /// Drops everything not yet heard (the user interrupted). What is audible fades out in ~1 ms.
    pub fn clear(&mut self) {
        if !self.buffering && (self.last.0.abs() > 1e-5 || self.last.1.abs() > 1e-5) {
            self.fade_out = FADE_FRAMES;
        }
        self.buf.clear();
        self.buffering = true;
        self.flushed = false;
        self.frac = 0.0;
        self.waited_since = None;
        self.starved_at = None;
        self.excess = 0;
    }

    /// The reply is complete: play whatever is left without waiting for more.
    pub fn flush(&mut self) {
        self.flushed = true;
    }

    pub fn push(&mut self, stereo: &[f32]) {
        let frames = stereo.len() / 2;
        if frames == 0 {
            return;
        }
        if self.waited_since.is_none() {
            self.waited_since = Some(self.clock);
        }
        self.buf.extend(&stereo[..frames * 2]);
        self.window_in += frames;
        self.flushed = false;
        if let Some(at) = self.starved_at.take() {
            let gap = self.clock - at;
            if gap < 1.5 {
                self.stats.underruns += 1;
                // A cushion only helps against short gaps; it cannot bridge a long stall.
                if gap < 0.25 {
                    self.target = (self.target + 30 * MS).min(MAX_TARGET);
                }
                self.clean_since = self.clock;
            }
        }
        if self.queued() > MAX_FRAMES {
            let drop = self.queued() - MAX_FRAMES;
            self.skip(drop);
            self.stats.dropped_ms += drop as f64 / MS as f64;
        }
    }

    fn skip(&mut self, frames: usize) {
        self.buf.drain(..(frames * 2).min(self.buf.len()));
    }

    fn ready(&self) -> bool {
        if self.buf.is_empty() {
            return false;
        }
        if self.flushed || self.queued() >= self.target {
            return true;
        }
        // A short reply without an end marker must not wait forever.
        self.waited_since
            .is_some_and(|at| self.clock - at > self.target as f64 / f64::from(RATE) + 0.04)
    }

    pub fn fill(&mut self, out: &mut [f32], out_rate: u32, out_ch: usize) {
        let ch = out_ch.max(1);
        let frames = out.len() / ch;
        let step = f64::from(RATE) / f64::from(out_rate.max(1));
        self.clock += frames as f64 / f64::from(out_rate.max(1));
        self.maintain((frames as f64 * step) as usize);
        for frame in out.chunks_exact_mut(ch) {
            let (l, r) = self.next_frame(step);
            if ch == 1 {
                frame[0] = (l + r) * 0.5;
            } else {
                frame.fill(0.0);
                frame[0] = l;
                frame[1] = r;
            }
        }
    }

    fn next_frame(&mut self, step: f64) -> (f32, f32) {
        if self.fade_out > 0 {
            let g = self.fade_out as f32 / FADE_FRAMES as f32;
            self.fade_out -= 1;
            return (self.last.0 * g, self.last.1 * g);
        }
        if self.buffering {
            if !self.ready() {
                return (0.0, 0.0);
            }
            self.buffering = false;
            self.fade_in = 0;
            self.waited_since = None;
        }
        if self.buf.is_empty() {
            let level = self.last.0.abs().max(self.last.1.abs());
            if !self.flushed && level > 0.004 {
                self.starved_at = Some(self.clock);
            }
            if level > 1e-5 {
                self.fade_out = FADE_FRAMES;
            }
            self.buffering = true;
            self.flushed = false;
            self.frac = 0.0;
            self.waited_since = None;
            return (0.0, 0.0);
        }
        let (l0, r0) = (self.buf[0], self.buf[1]);
        let (l1, r1) = if self.buf.len() >= 4 {
            (self.buf[2], self.buf[3])
        } else {
            (l0, r0)
        };
        let frac = self.frac as f32;
        let mut out = (l0 + (l1 - l0) * frac, r0 + (r1 - r0) * frac);
        if self.fade_in < FADE_FRAMES {
            let g = self.fade_in as f32 / FADE_FRAMES as f32;
            out = (out.0 * g, out.1 * g);
            self.fade_in += 1;
        }
        self.last = out;
        self.frac += step;
        let advance = self.frac.floor();
        self.frac -= advance;
        self.skip(advance as usize);
        out
    }

    /// Decides how much of the backlog is real delay, then removes a little of it.
    fn maintain(&mut self, frames: usize) {
        self.since_splice += frames;
        if self.buffering {
            self.window_start = self.clock;
            self.window_min = usize::MAX;
            self.window_in = 0;
            self.excess = 0;
            return;
        }
        self.window_min = self.window_min.min(self.queued());
        let span = self.clock - self.window_start;
        if span >= 0.5 {
            let realtime = self.window_in as f64 <= span * f64::from(RATE) * 1.25;
            self.excess = if realtime {
                self.window_min.saturating_sub(self.target + 20 * MS)
            } else {
                0
            };
            self.window_start = self.clock;
            self.window_min = self.queued();
            self.window_in = 0;
        }
        if self.clock - self.clean_since > 5.0 && self.target > MIN_TARGET {
            self.target = (self.target - 10 * MS).max(MIN_TARGET);
            self.clean_since = self.clock;
        }
        if self.excess == 0 || self.flushed || self.queued() < self.target + LAG_MAX + MATCH {
            return;
        }
        if self.is_quiet() {
            self.splice(LAG_MAX);
            self.stats.silence_skipped_ms += LAG_MAX as f64 / MS as f64;
            return;
        }
        if self.since_splice < LAG_MAX * 3 / 2 {
            return;
        }
        if let Some(lag) = self.pitch_lag() {
            if self.since_splice >= lag * 4 {
                self.splice(lag);
                self.stats.compressed_ms += lag as f64 / MS as f64;
            }
        }
    }

    fn mono(&self, frame: usize) -> f32 {
        self.buf[frame * 2] + self.buf[frame * 2 + 1]
    }

    fn is_quiet(&self) -> bool {
        (0..LAG_MAX + OVERLAP)
            .step_by(STRIDE)
            .all(|i| self.mono(i).abs() <= 0.008)
    }

    fn pitch_lag(&self) -> Option<usize> {
        let head: Vec<f32> = (0..MATCH).step_by(STRIDE).map(|i| self.mono(i)).collect();
        let e0: f32 = head.iter().map(|a| a * a).sum::<f32>() + 1e-9;
        let mut best = (0.6f32, None);
        for lag in (LAG_MIN..=LAG_MAX).step_by(STRIDE) {
            let (mut dot, mut e1) = (0.0f32, 1e-9f32);
            for (k, a) in head.iter().enumerate() {
                let b = self.mono(k * STRIDE + lag);
                dot += a * b;
                e1 += b * b;
            }
            let score = dot / (e0 * e1).sqrt();
            if score > best.0 {
                best = (score, Some(lag));
            }
        }
        best.1
    }

    /// Cross-fades the audio at the head into the audio `lag` frames later and jumps there.
    fn splice(&mut self, lag: usize) {
        for i in 0..OVERLAP {
            let g = (i + 1) as f32 / (OVERLAP + 1) as f32;
            for c in 0..2 {
                let (from, to) = (i * 2 + c, (lag + i) * 2 + c);
                self.buf[to] = self.buf[from] * (1.0 - g) + self.buf[to] * g;
            }
        }
        self.skip(lag);
        self.excess = self.excess.saturating_sub(lag);
        self.since_splice = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CHUNK_MS: usize = 20;

    fn speech(offset: usize, frames: usize) -> Vec<f32> {
        let tau = std::f32::consts::TAU;
        (offset..offset + frames)
            .flat_map(|n| {
                let t = n as f32 / RATE as f32;
                let syllable = (tau * 3.1 * t).sin();
                let env = if syllable > -0.55 { 0.25 * (syllable + 0.55) } else { 0.0 };
                let v = env * ((tau * 140.0 * t).sin() + 0.5 * (tau * 280.0 * t).sin());
                [v, v]
            })
            .collect()
    }

    /// Plays 60 s of speech through a network that stalls for `stall_ms` every `every_ms`.
    /// Returns the delay each chunk had when it arrived (P50, P95) and the stats.
    fn simulate(jitter_ms: f64, stall_ms: f64, every_ms: f64) -> (f64, f64, Stats) {
        let mut seed = 7u64;
        let mut rnd = || {
            seed = seed * 16_807 % 2_147_483_647;
            seed as f64 / 2_147_483_647.0
        };
        let (mut last, mut next_stall, mut blocked) = (0.0f64, every_ms * 0.7, 0.0f64);
        let arrivals: Vec<f64> = (0..3000)
            .map(|k| {
                let at = (k * CHUNK_MS) as f64;
                if stall_ms > 0.0 && at > next_stall {
                    blocked = next_stall + stall_ms;
                    next_stall += every_ms * (0.7 + 0.6 * rnd());
                }
                last = last.max(blocked).max(at - jitter_ms * (1.0 - rnd()).ln());
                last
            })
            .collect();
        let mut p = Playout::new();
        let mut out = vec![0.0f32; 10 * MS * 2];
        let (mut now, mut i, mut delays) = (0.0, 0, Vec::new());
        while i < arrivals.len() {
            while i < arrivals.len() && arrivals[i] <= now {
                delays.push(p.queued_ms());
                p.push(&speech(i * CHUNK_MS * MS, CHUNK_MS * MS));
                i += 1;
            }
            p.fill(&mut out, RATE, 2);
            now += 10.0;
        }
        delays.sort_by(f64::total_cmp);
        let pct = |q: f64| delays[((delays.len() - 1) as f64 * q) as usize];
        (pct(0.5), pct(0.95), p.stats())
    }

    #[test]
    fn test_speech_survives_every_network_with_bounded_delay() {
        for (name, jitter, stall, every, p95_limit) in [
            ("clean", 1.0, 0.0, 1e9, 120.0),
            ("jitter", 18.0, 0.0, 1e9, 260.0),
            ("stall300", 4.0, 300.0, 4000.0, 360.0),
            // A stall cannot leave less backlog than its own length.
            ("stall700", 4.0, 700.0, 6000.0, 700.0),
        ] {
            let (p50, p95, stats) = simulate(jitter, stall, every);
            println!("voice.{name} queued_p50={p50:.0}ms p95={p95:.0}ms {stats:?}");
            assert_eq!(stats.dropped_ms, 0.0, "{name}: speech must never be dropped");
            assert!(p95 <= p95_limit, "{name}: P95 {p95} ms");
        }
    }

    #[test]
    fn test_faster_than_realtime_speech_is_kept_whole() {
        let mut p = Playout::new();
        let mut out = vec![0.0f32; 10 * MS * 2];
        for k in 0..300 {
            p.push(&speech(k * 60 * MS, 60 * MS));
            for _ in 0..2 {
                p.fill(&mut out, RATE, 2);
            }
        }
        let stats = p.stats();
        assert_eq!((stats.dropped_ms, stats.compressed_ms, stats.silence_skipped_ms), (0.0, 0.0, 0.0));
        assert!(p.queued_ms() > 11_000.0);
    }

    #[test]
    fn test_short_reply_starts_on_flush_or_timeout() {
        let mut out = vec![0.0f32; 10 * MS * 2];
        let short = vec![0.5f32; 20 * MS * 2];

        let mut p = Playout::new();
        p.push(&short);
        p.fill(&mut out, RATE, 2);
        assert!(out.iter().all(|&v| v == 0.0), "waits for a cushion first");
        p.flush();
        p.fill(&mut out, RATE, 2);
        assert!(out.iter().any(|&v| v > 0.0));

        let mut p = Playout::new();
        p.push(&short);
        let started = (0..20).any(|_| {
            p.fill(&mut out, RATE, 2);
            out.iter().any(|&v| v > 0.0)
        });
        assert!(started, "a reply without an end marker must still play");
    }

    #[test]
    fn test_interrupt_is_silent_within_a_few_ms() {
        let mut p = Playout::new();
        let mut out = vec![0.0f32; 10 * MS * 2];
        p.push(&vec![0.3f32; 1000 * MS * 2]);
        for _ in 0..5 {
            p.fill(&mut out, RATE, 2);
        }
        p.clear();
        p.fill(&mut out, RATE, 2);
        assert!(out[FADE_FRAMES * 2..].iter().all(|&v| v == 0.0));
        assert_eq!(p.queued(), 0);
    }
}
