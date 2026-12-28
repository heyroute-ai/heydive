//! Outbound H.264 delivery: paced RTP sending, keyframe policy and RTCP feedback.
//!
//! Screen keyframes are large (~150-200 KB, well over 100 RTP packets). Sending one as a single
//! burst loses packets on long-haul UDP paths, and a single lost packet corrupts every following
//! frame until the next keyframe. So packets are paced, and the sender's RTCP is consumed so that
//! the NACK responder can retransmit and PLI/FIR can request a fresh keyframe.

use bytes::Bytes;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use webrtc::rtcp::payload_feedbacks::full_intra_request::FullIntraRequest;
use webrtc::rtcp::payload_feedbacks::picture_loss_indication::PictureLossIndication;
use webrtc::rtcp::transport_feedbacks::transport_layer_nack::TransportLayerNack;
use webrtc::rtp::codecs::h264::H264Payloader;
use webrtc::rtp::packetizer::{new_packetizer, Packetizer};
use webrtc::rtp::sequence::new_random_sequencer;
use webrtc::rtp_transceiver::rtp_sender::RTCRtpSender;
use webrtc::track::track_local::track_local_static_rtp::TrackLocalStaticRTP;
use webrtc::track::track_local::TrackLocalWriter;

const RTP_MTU: usize = 1200;
const VIDEO_CLOCK_RATE: u32 = 90_000;
/// Upper bound for the on-wire rate inside one frame.
pub const PACING_BITS_PER_SEC: u64 = 4_000_000;
/// Fallback refresh when the receiver never sends PLI.
pub const KEYFRAME_MAX_INTERVAL: Duration = Duration::from_secs(5);
/// Repeated PLIs within this window collapse into one keyframe.
pub const KEYFRAME_MIN_INTERVAL: Duration = Duration::from_secs(1);

/// State shared between the transport (RTCP, connection state) and the capture thread.
#[derive(Default)]
pub struct VideoControl {
    live: AtomicBool,
    keyframe_requested: AtomicBool,
    pli: AtomicU32,
    nack: AtomicU32,
}

impl VideoControl {
    /// The media transport is connected: frames written from now on reach the peer.
    pub fn set_live(&self) {
        if !self.live.swap(true, Ordering::AcqRel) {
            self.request_keyframe();
        }
    }

    pub fn is_live(&self) -> bool {
        self.live.load(Ordering::Acquire)
    }

    pub fn request_keyframe(&self) {
        self.keyframe_requested.store(true, Ordering::Release);
    }

    /// Whether the next frame must be a keyframe. Consumes a pending request when it says yes.
    pub fn take_keyframe_due(&self, since_last_keyframe: Option<Duration>) -> bool {
        let due = match since_last_keyframe {
            None => true,
            Some(age) => {
                age >= KEYFRAME_MAX_INTERVAL
                    || (age >= KEYFRAME_MIN_INTERVAL
                        && self.keyframe_requested.load(Ordering::Acquire))
            }
        };
        if due {
            self.keyframe_requested.store(false, Ordering::Release);
        }
        due
    }

    /// `(PLI/FIR count, NACK count)` received so far.
    pub fn feedback_counts(&self) -> (u32, u32) {
        (
            self.pli.load(Ordering::Relaxed),
            self.nack.load(Ordering::Relaxed),
        )
    }
}

/// Drain the sender's RTCP until the peer connection closes. Reading is what drives the
/// interceptor chain, including NACK retransmission. `control` is only set for the video sender.
pub fn spawn_rtcp_reader(sender: Arc<RTCRtpSender>, control: Option<Arc<VideoControl>>) {
    tokio::spawn(async move {
        while let Ok((packets, _)) = sender.read_rtcp().await {
            let Some(control) = control.as_ref() else {
                continue;
            };
            for packet in packets {
                let any = packet.as_any();
                if any.is::<PictureLossIndication>() || any.is::<FullIntraRequest>() {
                    control.pli.fetch_add(1, Ordering::Relaxed);
                    control.request_keyframe();
                } else if any.is::<TransportLayerNack>() {
                    control.nack.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
    });
}

/// How long to wait so that `sent_bytes` does not exceed `bits_per_sec` since the frame started.
fn pacing_delay(sent_bytes: usize, elapsed: Duration, bits_per_sec: u64) -> Option<Duration> {
    let budget = Duration::from_micros(sent_bytes as u64 * 8 * 1_000_000 / bits_per_sec.max(1));
    let ahead = budget.checked_sub(elapsed)?;
    // Below this the OS timer cannot help; let a few packets go back to back instead.
    (ahead >= Duration::from_millis(5)).then_some(ahead)
}

pub struct PacedH264Sender {
    track: Arc<TrackLocalStaticRTP>,
    packetizer: Box<dyn Packetizer + Send + Sync>,
}

impl PacedH264Sender {
    pub fn new(track: Arc<TrackLocalStaticRTP>) -> Self {
        // Payload type and SSRC are filled in per binding by the track.
        let packetizer = new_packetizer(
            RTP_MTU,
            0,
            0,
            Box::new(H264Payloader::default()),
            Box::new(new_random_sequencer()),
            VIDEO_CLOCK_RATE,
        );
        Self {
            track,
            packetizer: Box::new(packetizer),
        }
    }

    /// Send one Annex-B access unit. `since_previous` advances the RTP clock before this frame.
    pub async fn send(&mut self, access_unit: Bytes, since_previous: Duration) {
        self.packetizer
            .skip_samples((since_previous.as_secs_f64() * f64::from(VIDEO_CLOCK_RATE)) as u32);
        let Ok(packets) = self.packetizer.packetize(&access_unit, 0) else {
            return;
        };
        let started = Instant::now();
        let mut sent = 0usize;
        for packet in packets {
            sent += packet.payload.len() + 12;
            let _ = self.track.write_rtp(&packet).await;
            if let Some(wait) = pacing_delay(sent, started.elapsed(), PACING_BITS_PER_SEC) {
                tokio::time::sleep(wait).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_pacing_spreads_a_keyframe_over_time() {
        // 200 KB at 4 Mbps needs 400 ms.
        let wait = pacing_delay(200_000, Duration::ZERO, PACING_BITS_PER_SEC).unwrap();
        assert_eq!(wait, Duration::from_millis(400));
        assert!(pacing_delay(1_200, Duration::ZERO, PACING_BITS_PER_SEC).is_none());
        assert!(pacing_delay(200_000, Duration::from_secs(1), PACING_BITS_PER_SEC).is_none());
    }

    #[test]
    fn test_keyframe_policy() {
        let ctl = VideoControl::default();
        assert!(ctl.take_keyframe_due(None));
        assert!(!ctl.take_keyframe_due(Some(Duration::from_secs(2))));
        ctl.request_keyframe();
        // Rate limited, and the request is kept for later.
        assert!(!ctl.take_keyframe_due(Some(Duration::from_millis(200))));
        assert!(ctl.take_keyframe_due(Some(Duration::from_secs(1))));
        assert!(!ctl.take_keyframe_due(Some(Duration::from_secs(1))));
        assert!(ctl.take_keyframe_due(Some(KEYFRAME_MAX_INTERVAL)));
    }

    #[test]
    fn test_live_requests_a_keyframe_once() {
        let ctl = VideoControl::default();
        assert!(!ctl.is_live());
        ctl.set_live();
        assert!(ctl.is_live());
        assert!(ctl.take_keyframe_due(Some(Duration::from_secs(1))));
        ctl.set_live();
        assert!(!ctl.take_keyframe_due(Some(Duration::from_secs(1))));
    }
}
