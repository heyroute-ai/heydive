//! Carries one WebRTC connection over several network paths at once. WebRTC sees a single peer on
//! the loopback interface; this module checks every path to the relay (UDP to each entry, plus port
//! 443 for networks that drop UDP), sends the media over the best one, and moves it to another
//! within about a second when that one goes quiet. The call itself does not notice.
//!
//! webrtc-rs cannot do this alone: once it has picked a path it stops testing the others.
//! Mirrors `PathSelector.swift` and `MediaPathMux.swift`.

use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::time::{Duration, Instant};
use tokio::net::UdpSocket;
use tokio::sync::mpsc;
use tokio::task::JoinSet;
use tokio_tungstenite::tungstenite::Message;

type TxId = [u8; 12];

const WARMUP: f64 = 3000.0; // probe fast and settle on the best link early in the call
const FAST_PROBE: f64 = 200.0;
const SLOW_PROBE: f64 = 1000.0;
const PROBE_TIMEOUT: f64 = 1500.0;
const SUSPECT_AFTER: f64 = 400.0;
const STALLED_AFTER: f64 = 900.0;
const LOST_AFTER: f64 = 4000.0;
const BETTER_BY: f64 = 40.0;

struct Link {
    /// Port 443 over TCP: works almost everywhere but queues behind lost packets, so UDP wins when close.
    is_fallback: bool,
    is_open: bool,
    last_inbound: Option<f64>,
    rtt: Option<f64>,
    outcomes: VecDeque<bool>,
    /// Grows each time the call had to flee this link, so it does not keep coming back to a flaky one.
    distrust: f64,
    last_probe: f64,
}

impl Link {
    fn score(&self) -> Option<f64> {
        let rtt = self.rtt.filter(|_| self.is_open && self.outcomes.len() >= 3)?;
        let lost = self.outcomes.iter().filter(|ok| !**ok).count() as f64 / self.outcomes.len() as f64;
        Some(rtt + 400.0 * lost + if self.is_fallback { 150.0 } else { 0.0 } + self.distrust)
    }

    fn record(&mut self, answered: bool) {
        self.outcomes.push_back(answered);
        if self.outcomes.len() > 10 {
            self.outcomes.pop_front();
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Decision {
    Selected { link: usize, reason: &'static str },
    /// Nothing answers on any link any more; only a new session can help.
    Lost,
    /// Something answers again after `Lost`.
    Recovered,
}

/// Decides which link carries the media. Pure state machine on a caller-supplied clock (ms).
struct Selector {
    links: Vec<Link>,
    current: Option<usize>,
    started_at: f64,
    in_flight: HashMap<TxId, (usize, f64)>,
    better: Option<(usize, f64)>,
    reported_lost: bool,
}

impl Selector {
    /// One `(is_fallback, is_open)` per link.
    fn new(links: &[(bool, bool)], now: f64) -> Self {
        Self {
            links: links
                .iter()
                .map(|&(is_fallback, is_open)| Link {
                    is_fallback,
                    is_open,
                    last_inbound: None,
                    rtt: None,
                    outcomes: VecDeque::new(),
                    distrust: 0.0,
                    last_probe: f64::NEG_INFINITY,
                })
                .collect(),
            current: None,
            started_at: now,
            in_flight: HashMap::new(),
            better: None,
            reported_lost: false,
        }
    }

    fn set_open(&mut self, link: usize, open: bool) {
        self.links[link].is_open = open;
        if open {
            self.links[link].last_probe = f64::NEG_INFINITY;
        }
    }

    fn due_probes(&self, now: f64) -> Vec<usize> {
        let quiet = self
            .current
            .and_then(|c| self.links[c].last_inbound)
            .map_or(f64::INFINITY, |t| now - t);
        let interval = if now - self.started_at < WARMUP || quiet >= SUSPECT_AFTER {
            FAST_PROBE
        } else {
            SLOW_PROBE
        };
        (0..self.links.len())
            .filter(|&i| self.links[i].is_open && now - self.links[i].last_probe >= interval)
            .collect()
    }

    fn probe_sent(&mut self, tx: TxId, link: usize, now: f64) {
        self.in_flight.insert(tx, (link, now));
        self.links[link].last_probe = now;
    }

    /// True when the response answers one of our own checks and must not reach WebRTC.
    fn probe_answered(&mut self, tx: &TxId, now: f64) -> bool {
        let Some((link, at)) = self.in_flight.remove(tx) else {
            return false;
        };
        let sample = now - at;
        let l = &mut self.links[link];
        l.rtt = Some(l.rtt.map_or(sample, |old| old * 0.75 + sample * 0.25));
        if !l.outcomes.contains(&true) {
            // This link just came up: what was lost before that says nothing about it.
            l.outcomes.clear();
            self.in_flight.retain(|_, (other, sent)| *other != link || *sent > at);
        }
        self.links[link].record(true);
        true
    }

    fn inbound(&mut self, link: usize, now: f64) -> Option<Decision> {
        self.links[link].last_inbound = Some(now);
        if self.current.is_none() {
            return Some(self.select(link, "first"));
        }
        std::mem::take(&mut self.reported_lost).then_some(Decision::Recovered)
    }

    fn tick(&mut self, now: f64) -> Option<Decision> {
        let links = &mut self.links;
        self.in_flight.retain(|_, (link, at)| {
            let waiting = now - *at < PROBE_TIMEOUT;
            if !waiting {
                links[*link].record(false);
            }
            waiting
        });
        let newest = self
            .links
            .iter()
            .filter_map(|l| l.last_inbound)
            .fold(self.started_at, f64::max);
        if now - newest >= LOST_AFTER {
            return (!std::mem::replace(&mut self.reported_lost, true)).then_some(Decision::Lost);
        }
        let cur = self.current?;

        let quiet = now - self.links[cur].last_inbound.unwrap_or(self.started_at);
        if quiet >= STALLED_AFTER || !self.links[cur].is_open {
            let score = |i: &usize| self.links[*i].score().unwrap_or(1e6);
            let next = (0..self.links.len())
                .filter(|&i| {
                    let l = &self.links[i];
                    i != cur && l.is_open && l.last_inbound.is_some_and(|t| now - t < 500.0)
                })
                .min_by(|a, b| score(a).total_cmp(&score(b)))?;
            self.links[cur].distrust += 100.0;
            return Some(self.select(next, "stalled"));
        }

        let best = (0..self.links.len())
            .filter_map(|i| self.links[i].score().map(|s| (i, s)))
            .min_by(|a, b| a.1.total_cmp(&b.1));
        let mine = self.links[cur].score();
        let Some((link, _)) = best.filter(|b| b.0 != cur && mine.is_some_and(|m| b.1 + BETTER_BY < m)) else {
            self.better = None;
            return None;
        };
        let since = match self.better {
            Some((l, since)) if l == link => since,
            _ => now,
        };
        self.better = Some((link, since));
        let patience = if now - self.started_at < WARMUP { 400.0 } else { 5000.0 };
        (now - since >= patience).then(|| self.select(link, "faster"))
    }

    fn select(&mut self, link: usize, reason: &'static str) -> Decision {
        self.current = Some(link);
        self.better = None;
        Decision::Selected { link, reason }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Path {
    pub id: String,
    pub udp: SocketAddrV4,
    pub wss: Option<String>,
}

/// Paths named by the gateway, or else the relay addresses in the answer itself.
pub fn paths_from(media_paths: Option<&Value>, answer: &str) -> Vec<Path> {
    let listed: Vec<Path> = media_paths
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .filter_map(|p| {
            Some(Path {
                id: p.get("id")?.as_str()?.to_string(),
                udp: p.get("udp")?.as_str()?.parse().ok()?,
                wss: p.get("wss").and_then(|v| v.as_str()).map(str::to_string),
            })
        })
        .collect();
    if !listed.is_empty() {
        return listed;
    }
    let mut seen = HashSet::new();
    answer
        .lines()
        .filter(|l| l.starts_with("a=candidate:"))
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            if f.len() < 8 || !f[2].eq_ignore_ascii_case("udp") || f[7] != "host" {
                return None;
            }
            format!("{}:{}", f[4], f[5]).parse::<SocketAddrV4>().ok()
        })
        .filter(|a| seen.insert(*a))
        .enumerate()
        .map(|(i, udp)| Path { id: format!("udp{}", i + 1), udp, wss: None })
        .collect()
}

pub fn sdp_attribute(sdp: &str, name: &str) -> Option<String> {
    let prefix = format!("a={}:", name);
    sdp.lines().find_map(|l| l.trim().strip_prefix(&prefix)).map(str::to_string)
}

/// The same answer with a loopback port as the only way to reach the peer.
fn pointing(answer: &str, port: u16) -> String {
    let mut out = String::new();
    let mut placed = false;
    for line in answer.lines().map(str::trim).filter(|l| !l.is_empty()) {
        if line.starts_with("m=") {
            placed = false;
        }
        if line.starts_with("a=candidate:") {
            if !std::mem::replace(&mut placed, true) {
                out += &format!("a=candidate:1 1 udp 2130706431 127.0.0.1 {} typ host\r\n", port);
            }
        } else if !line.starts_with("a=end-of-candidates") {
            out += line;
            out += "\r\n";
        }
    }
    out
}

/// Loopback addresses in an offer mean nothing to the peer.
pub fn without_loopback(offer: &str) -> String {
    offer
        .lines()
        .filter(|l| {
            let ip = l.split_whitespace().nth(4);
            !(l.starts_with("a=candidate:") && matches!(ip, Some(ip) if ip.starts_with("127.") || ip == "::1"))
        })
        .map(|l| format!("{}\r\n", l.trim_end()))
        .collect()
}

#[derive(Debug, Clone, PartialEq)]
pub enum PathEvent {
    Path { id: String, reason: &'static str, rtt_ms: f64 },
    Lost,
    Recovered,
}

/// Stops carrying packets when dropped.
pub struct PathMux {
    /// The answer to give WebRTC instead of the original one.
    pub answer: String,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for PathMux {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl PathMux {
    /// `None` when there is only one path and nothing to choose from.
    pub fn start(
        paths: Vec<Path>,
        offer: &str,
        answer: &str,
        on_event: impl Fn(PathEvent) + Send + 'static,
    ) -> Option<Self> {
        if paths.len() < 2 && paths.iter().all(|p| p.wss.is_none()) {
            return None;
        }
        let creds = Credentials {
            username: format!("{}:{}", sdp_attribute(answer, "ice-ufrag")?, sdp_attribute(offer, "ice-ufrag")?),
            password: sdp_attribute(answer, "ice-pwd")?,
        };
        let inner = bind_udp(Ipv4Addr::LOCALHOST).ok()?;
        let outer = bind_udp(Ipv4Addr::UNSPECIFIED).ok()?;
        let port = inner.local_addr().ok()?.port();

        let mut ids: Vec<String> = paths.iter().map(|p| p.id.clone()).collect();
        let mut carriers: Vec<Carrier> = paths.iter().map(|p| Carrier::Udp(p.udp)).collect();
        let (ws_tx, ws_rx) = mpsc::channel(256);
        let mut sockets = JoinSet::new();
        for path in &paths {
            let Some(url) = path.wss.clone().filter(|u| u.starts_with("wss://") || u.starts_with("ws://")) else {
                continue;
            };
            // Behaves like a full UDP queue: what does not fit is dropped instead of delaying the rest.
            let (tx, rx) = mpsc::channel(48);
            sockets.spawn(run_websocket(url, carriers.len(), rx, ws_tx.clone()));
            carriers.push(Carrier::WebSocket(tx));
            ids.push(format!("{}-443", path.id));
        }
        let udp = paths.len();
        let epoch = Instant::now();
        let selector = Selector::new(&(0..carriers.len()).map(|i| (i >= udp, i < udp)).collect::<Vec<_>>(), 0.0);
        let worker = Worker {
            inner,
            outer,
            creds,
            ids,
            carriers,
            selector,
            epoch,
            askers: HashMap::new(),
            asker_order: VecDeque::new(),
            peers: Vec::new(),
            media_peer: None,
            held: VecDeque::new(),
            last_media: None,
            on_event: Box::new(on_event),
        };
        let task = tokio::spawn(worker.run(ws_rx, sockets));
        Some(Self { answer: pointing(answer, port), task })
    }
}

enum Carrier {
    Udp(SocketAddrV4),
    WebSocket(mpsc::Sender<Vec<u8>>),
}

enum WsEvent {
    Open(bool),
    Data(Vec<u8>),
}

const MAX_HELD: usize = 8;

struct Worker {
    inner: UdpSocket, // loopback side, towards WebRTC
    outer: UdpSocket, // network side, shared by all UDP paths
    creds: Credentials,
    ids: Vec<String>,
    carriers: Vec<Carrier>,
    selector: Selector,
    epoch: Instant,
    // WebRTC checks from several local addresses at once, so answers go back to whoever asked.
    askers: HashMap<TxId, SocketAddr>,
    asker_order: VecDeque<TxId>,
    peers: Vec<SocketAddr>,
    media_peer: Option<SocketAddr>,
    held: VecDeque<Vec<u8>>,
    last_media: Option<Vec<u8>>,
    on_event: Box<dyn Fn(PathEvent) + Send>,
}

impl Worker {
    async fn run(mut self, mut ws_rx: mpsc::Receiver<(usize, WsEvent)>, _sockets: JoinSet<()>) {
        let mut a = vec![0u8; 65535];
        let mut b = vec![0u8; 65535];
        let mut tick = tokio::time::interval(Duration::from_millis(50));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                r = self.inner.recv_from(&mut a) => match r {
                    Ok((n, from)) => self.from_webrtc(&a[..n], from),
                    // Windows reports an unreachable port of an earlier send here; the socket is fine.
                    Err(_) => tokio::task::yield_now().await,
                },
                r = self.outer.recv_from(&mut b) => match r {
                    Ok((n, SocketAddr::V4(from))) => {
                        let link = self.carriers.iter().position(|c| matches!(c, Carrier::Udp(addr) if *addr == from));
                        if let Some(link) = link {
                            self.from_network(&b[..n], link);
                        }
                    }
                    Ok(_) => {}
                    Err(_) => tokio::task::yield_now().await,
                },
                Some((link, event)) = ws_rx.recv() => match event {
                    WsEvent::Data(data) => self.from_network(&data, link),
                    WsEvent::Open(open) => {
                        self.selector.set_open(link, open);
                        self.tick();
                    }
                },
                _ = tick.tick() => self.tick(),
            }
        }
    }

    fn now(&self) -> f64 {
        self.epoch.elapsed().as_secs_f64() * 1000.0
    }

    fn from_webrtc(&mut self, data: &[u8], from: SocketAddr) {
        if let Some(tx) = stun_tx(data) {
            if !self.peers.contains(&from) && self.peers.len() < 16 {
                self.peers.push(from);
            }
            if self.askers.insert(tx, from).is_none() {
                self.asker_order.push_back(tx);
                if self.asker_order.len() > 64 {
                    let old = self.asker_order.pop_front();
                    old.map(|tx| self.askers.remove(&tx));
                }
            }
        } else {
            self.media_peer = Some(from);
            self.last_media = Some(data.to_vec());
        }
        if let Some(current) = self.selector.current {
            self.send(data, current);
            return;
        }
        // No path is known to work yet: try all of them, and repeat on whichever answers first,
        // because webrtc-rs only asks a few times.
        self.held.push_back(data.to_vec());
        if self.held.len() > MAX_HELD {
            self.held.pop_front();
        }
        for link in 0..self.carriers.len() {
            self.send(data, link);
        }
    }

    fn from_network(&mut self, data: &[u8], link: usize) {
        let now = self.now();
        let had_path = self.selector.current.is_some();
        let decision = self.selector.inbound(link, now);
        if !had_path {
            // The first answer shows this path works. What WebRTC asked before may have been lost.
            for packet in std::mem::take(&mut self.held) {
                self.send(&packet, link);
            }
        }
        let tx = stun_tx(data).filter(|_| data[0] == 1 && data[1] == 1);
        let ours = tx.is_some_and(|tx| self.selector.probe_answered(&tx, now));
        self.report(decision);
        if ours {
            return;
        }
        if let Some(asker) = tx.and_then(|tx| self.askers.get(&tx)) {
            let _ = self.inner.try_send_to(data, *asker);
        } else if let Some(peer) = self.media_peer {
            let _ = self.inner.try_send_to(data, peer);
        } else {
            for peer in &self.peers {
                let _ = self.inner.try_send_to(data, *peer);
            }
        }
    }

    fn send(&self, data: &[u8], link: usize) {
        match &self.carriers[link] {
            Carrier::Udp(addr) => {
                let _ = self.outer.try_send_to(data, SocketAddr::V4(*addr));
            }
            Carrier::WebSocket(tx) => {
                if self.selector.links[link].is_open {
                    let _ = tx.try_send(data.to_vec());
                }
            }
        }
    }

    fn tick(&mut self) {
        let now = self.now();
        for link in self.selector.due_probes(now) {
            let (tx, packet) = self.creds.check();
            self.selector.probe_sent(tx, link, now);
            self.send(&packet, link);
        }
        let decision = self.selector.tick(now);
        self.report(decision);
    }

    fn report(&mut self, decision: Option<Decision>) {
        let event = match decision {
            None => return,
            Some(Decision::Lost) => PathEvent::Lost,
            Some(Decision::Recovered) => PathEvent::Recovered,
            Some(Decision::Selected { link, reason }) => {
                // The relay sends the peer's media to whoever sent media last. Repeating one packet
                // moves the return direction at once even while we are silent; the peer discards it.
                if let Some(media) = &self.last_media {
                    self.send(media, link);
                }
                PathEvent::Path {
                    id: self.ids[link].clone(),
                    reason,
                    rtt_ms: self.selector.links[link].rtt.unwrap_or(0.0),
                }
            }
        };
        (self.on_event)(event);
    }
}

/// One datagram per binary message over port 443. Reconnects by itself while the call lasts.
async fn run_websocket(
    url: String,
    link: usize,
    mut out: mpsc::Receiver<Vec<u8>>,
    events: mpsc::Sender<(usize, WsEvent)>,
) {
    loop {
        let connect = tokio_tungstenite::connect_async_with_config(&url, None, true);
        if let Ok(Ok((ws, _))) = tokio::time::timeout(Duration::from_secs(6), connect).await {
            while out.try_recv().is_ok() {}
            if events.send((link, WsEvent::Open(true))).await.is_err() {
                return;
            }
            let (mut write, mut read) = ws.split();
            let sending = async {
                while let Some(data) = out.recv().await {
                    if write.send(Message::Binary(data)).await.is_err() {
                        break;
                    }
                }
            };
            let receiving = async {
                while let Some(Ok(message)) = read.next().await {
                    if let Message::Binary(data) = message {
                        if events.send((link, WsEvent::Data(data))).await.is_err() {
                            break;
                        }
                    }
                }
            };
            tokio::select! { _ = sending => {}, _ = receiving => {} }
            if events.send((link, WsEvent::Open(false))).await.is_err() {
                return;
            }
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

fn bind_udp(ip: Ipv4Addr) -> std::io::Result<UdpSocket> {
    let socket = socket2::Socket::new(socket2::Domain::IPV4, socket2::Type::DGRAM, None)?;
    // A full-screen keyframe is a burst of over a hundred packets.
    let _ = socket.set_recv_buffer_size(2 << 20);
    let _ = socket.set_send_buffer_size(2 << 20);
    socket.set_nonblocking(true)?;
    socket.bind(&SocketAddr::from((ip, 0)).into())?;
    UdpSocket::from_std(socket.into())
}

const STUN_COOKIE: [u8; 4] = [0x21, 0x12, 0xA4, 0x42];

fn stun_tx(data: &[u8]) -> Option<TxId> {
    if data.len() < 20 || data[0] & 0xC0 != 0 || data[4..8] != STUN_COOKIE {
        return None;
    }
    data[8..20].try_into().ok()
}

struct Credentials {
    username: String,
    password: String,
}

impl Credentials {
    /// An ICE connectivity check (RFC 8445) that never asks the peer to switch to this path.
    fn check(&self) -> (TxId, Vec<u8>) {
        let random = uuid::Uuid::new_v4();
        let mut tx = [0u8; 12];
        tx.copy_from_slice(&random.as_bytes()[..12]);
        let mut m = vec![0, 1, 0, 0];
        m.extend(STUN_COOKIE);
        m.extend(tx);
        push_attribute(&mut m, 0x0006, self.username.as_bytes());
        push_attribute(&mut m, 0x0024, &[0x6E, 0x00, 0x1E, 0xFF]);
        push_attribute(&mut m, 0x802A, &tx[..8]);
        set_length(&mut m, 24);
        let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, self.password.as_bytes());
        let mac = ring::hmac::sign(&key, &m);
        push_attribute(&mut m, 0x0008, mac.as_ref());
        set_length(&mut m, 8);
        let crc = crc32(&m) ^ 0x5354_554E;
        push_attribute(&mut m, 0x8028, &crc.to_be_bytes());
        (tx, m)
    }
}

fn push_attribute(m: &mut Vec<u8>, kind: u16, value: &[u8]) {
    m.extend(kind.to_be_bytes());
    m.extend((value.len() as u16).to_be_bytes());
    m.extend(value);
    while m.len() % 4 != 0 {
        m.push(0);
    }
}

fn set_length(m: &mut [u8], extra: usize) {
    let length = (m.len() - 20 + extra) as u16;
    m[2..4].copy_from_slice(&length.to_be_bytes());
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0u32, |crc, byte| {
        (0..8).fold(crc ^ u32::from(*byte), |c, _| if c & 1 == 1 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 })
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Arc, Mutex};
    use webrtc::api::setting_engine::SettingEngine;
    use webrtc::api::APIBuilder;
    use webrtc::data_channel::data_channel_init::RTCDataChannelInit;
    use webrtc::peer_connection::sdp::session_description::RTCSessionDescription;
    use webrtc::peer_connection::RTCPeerConnection;

    /// Answers checks after `rtt` ms unless it is cut.
    #[derive(Clone, Default)]
    struct SimLink {
        rtt: f64,
        fallback: bool,
        cuts: Vec<(f64, f64)>,
        /// Every n-th packet is lost.
        lose_every: usize,
    }

    impl SimLink {
        fn new(rtt: f64, cuts: &[(f64, f64)]) -> Self {
            Self { rtt, cuts: cuts.to_vec(), ..Default::default() }
        }
        fn is_cut(&self, t: f64) -> bool {
            self.cuts.iter().any(|(a, b)| (*a..=*b).contains(&t))
        }
    }

    struct SimResult {
        events: Vec<(f64, Decision)>,
        current: Option<usize>,
        probes: usize,
    }

    impl SimResult {
        fn selections(&self) -> Vec<(f64, usize)> {
            self.events
                .iter()
                .filter_map(|(at, d)| match d {
                    Decision::Selected { link, .. } => Some((*at, *link)),
                    _ => None,
                })
                .collect()
        }
        fn order(&self) -> Vec<usize> {
            self.selections().into_iter().map(|s| s.1).collect()
        }
        fn lost(&self) -> Vec<f64> {
            self.events.iter().filter(|e| e.1 == Decision::Lost).map(|e| e.0).collect()
        }
    }

    /// Runs the selector on a virtual clock for a minute, with peer media flowing over the selected link.
    fn simulate(links: &[SimLink]) -> SimResult {
        let mut s = Selector::new(&links.iter().map(|l| (l.fallback, true)).collect::<Vec<_>>(), 0.0);
        let mut pending: Vec<(f64, usize, Option<TxId>)> = Vec::new();
        let (mut events, mut probes, mut t) = (Vec::new(), 0usize, 0.0);
        while t <= DAY {
            let (due, later): (Vec<_>, Vec<_>) = pending.into_iter().partition(|p| p.0 <= t);
            pending = later;
            for (_, link, tx) in due.into_iter().filter(|p| !links[p.1].is_cut(t)) {
                events.extend(s.inbound(link, t).map(|d| (t, d)));
                tx.map(|tx| s.probe_answered(&tx, t));
            }
            for i in s.due_probes(t) {
                probes += 1;
                let mut tx = [0u8; 12];
                tx[..8].copy_from_slice(&probes.to_be_bytes());
                s.probe_sent(tx, i, t);
                let l = &links[i];
                if !l.is_cut(t) && !(l.lose_every > 0 && probes % l.lose_every == 0) {
                    pending.push((t + l.rtt, i, Some(tx)));
                }
            }
            if let Some(cur) = s.current.filter(|c| t as u64 % 100 == 0 && !links[*c].is_cut(t)) {
                pending.push((t + links[cur].rtt / 2.0, cur, None));
            }
            events.extend(s.tick(t).map(|d| (t, d)));
            t += 50.0;
        }
        SimResult { events, current: s.current, probes }
    }

    const DAY: f64 = 60_000.0;

    #[test]
    fn healthy_call_stays_on_the_first_and_best_link() {
        let mut fallback = SimLink::new(220.0, &[]);
        fallback.fallback = true;
        let r = simulate(&[SimLink::new(200.0, &[]), SimLink::new(300.0, &[]), fallback]);
        assert_eq!(r.order(), [0]);
        assert!(r.lost().is_empty());
        assert!(r.probes < 400, "{} checks in a minute", r.probes);
    }

    #[test]
    fn better_link_is_taken_early_and_flaky_links_are_given_up() {
        let r = simulate(&[SimLink::new(300.0, &[]), SimLink::new(150.0, &[(0.0, 600.0)])]);
        assert_eq!(r.order(), [0, 1]);
        assert!(r.selections()[1].0 < 3000.0);

        let flaky: Vec<_> = (0..6).map(|i| 5000.0 + 10_000.0 * i as f64).map(|t| (t, t + 3000.0)).collect();
        let r = simulate(&[SimLink::new(150.0, &flaky), SimLink::new(300.0, &[])]);
        assert!(r.order().len() <= 6 && r.current == Some(1), "{:?}", r.order());

        let lossy = |rtt, lose_every| SimLink { rtt, lose_every, ..Default::default() };
        assert!(simulate(&[lossy(200.0, 9), lossy(205.0, 7)]).order().len() <= 2);
    }

    #[test]
    fn dying_link_is_left_within_1300_ms() {
        let r = simulate(&[SimLink::new(200.0, &[(20_000.0, DAY)]), SimLink::new(260.0, &[])]);
        assert_eq!(r.order(), [0, 1]);
        assert!(r.selections()[1].0 < 21_300.0 && r.lost().is_empty(), "{:?}", r.events);
        let r = simulate(&[SimLink::new(200.0, &[(20_000.0, 22_000.0)]), SimLink::new(210.0, &[])]);
        assert_eq!(r.order(), [0, 1], "does not bounce back to a link that is no better");
    }

    #[test]
    fn port_443_is_the_last_resort() {
        let fallback = |rtt| SimLink { rtt, fallback: true, ..Default::default() };
        let dead = SimLink::new(200.0, &[(0.0, DAY)]);
        assert_eq!(simulate(&[dead.clone(), dead, fallback(250.0)]).order(), [2]);
        assert_eq!(simulate(&[SimLink::new(260.0, &[(0.0, 900.0)]), fallback(200.0)]).current, Some(0));
    }

    #[test]
    fn losing_every_link_is_reported_once() {
        let cut = [(20_000.0, 40_000.0)];
        let r = simulate(&[SimLink::new(200.0, &cut), SimLink::new(260.0, &cut)]);
        assert_eq!(r.lost().len(), 1);
        assert!((23_800.0..24_300.0).contains(&r.lost()[0]));
        assert!(r.events.iter().any(|e| e.1 == Decision::Recovered && e.0 > 40_000.0));
    }

    #[test]
    fn sdp_helpers() {
        let answer = "v=0\r\na=ice-ufrag:u\r\na=ice-pwd:p\r\nm=audio 9 X\r\na=candidate:7 1 udp 1 45.62.125.152 20001 typ host ufrag u\r\na=candidate:71 1 udp 1 191.222.217.115 21001 typ host\r\na=end-of-candidates\r\nm=video 9 X\r\na=candidate:7 1 udp 1 45.62.125.152 20001 typ host\r\na=mid:1\r\n";
        let found = paths_from(None, answer);
        assert_eq!(found.iter().map(|p| p.udp.to_string()).collect::<Vec<_>>(), ["45.62.125.152:20001", "191.222.217.115:21001"]);
        let listed = serde_json::json!([{"id": "hk", "udp": "1.2.3.4:5", "wss": "wss://x/"}, {"id": "bad", "udp": "x"}]);
        assert_eq!(paths_from(Some(&listed), answer), [Path { id: "hk".into(), udp: "1.2.3.4:5".parse().unwrap(), wss: Some("wss://x/".into()) }]);
        let local = pointing(answer, 5000);
        assert_eq!(local.matches("127.0.0.1 5000 typ host").count(), 2);
        assert!(!local.contains("45.62") && !local.contains("end-of-candidates") && local.contains("a=mid:1\r\n"));
        let offer = without_loopback("a=candidate:1 1 udp 1 127.0.0.1 9 typ host\r\na=candidate:1 1 udp 1 192.168.1.2 9 typ host\r\na=mid:0\r\n");
        assert_eq!(offer, "a=candidate:1 1 udp 1 192.168.1.2 9 typ host\r\na=mid:0\r\n");
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
    }

    /// Sits in front of the peer as one network path that can be cut and healed.
    async fn faulty_link(target: SocketAddr) -> (SocketAddrV4, Arc<AtomicBool>) {
        let front = Arc::new(bind_udp(Ipv4Addr::LOCALHOST).unwrap());
        let back = Arc::new(bind_udp(Ipv4Addr::LOCALHOST).unwrap());
        let SocketAddr::V4(address) = front.local_addr().unwrap() else { unreachable!() };
        let cut = Arc::new(AtomicBool::new(false));
        let client = Arc::new(Mutex::new(None::<SocketAddr>));
        for forward in [true, false] {
            let (front, back, cut, client) = (front.clone(), back.clone(), cut.clone(), client.clone());
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                loop {
                    let received = if forward { front.recv_from(&mut buf).await } else { back.recv_from(&mut buf).await };
                    let Ok((n, from)) = received else { continue };
                    if forward {
                        *client.lock().unwrap() = Some(from);
                    }
                    if cut.load(Ordering::Relaxed) {
                        continue;
                    }
                    let to = *client.lock().unwrap();
                    if forward {
                        let _ = back.send_to(&buf[..n], target).await;
                    } else if let Some(to) = to {
                        let _ = front.send_to(&buf[..n], to).await;
                    }
                }
            });
        }
        (address, cut)
    }

    /// Port 443 stand-in: one datagram per WebSocket message.
    async fn bridge(target: SocketAddr) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("ws://{}/", listener.local_addr().unwrap());
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let (mut write, mut read) = tokio_tungstenite::accept_async(stream).await.unwrap().split();
                    let udp = bind_udp(Ipv4Addr::LOCALHOST).unwrap();
                    let mut buf = vec![0u8; 4096];
                    loop {
                        tokio::select! {
                            m = read.next() => match m {
                                Some(Ok(Message::Binary(d))) => { let _ = udp.send_to(&d, target).await; }
                                Some(Ok(_)) => {}
                                _ => return,
                            },
                            Ok((n, _)) = udp.recv_from(&mut buf) => {
                                if write.send(Message::Binary(buf[..n].to_vec())).await.is_err() { return }
                            }
                        }
                    }
                });
            }
        });
        url
    }

    /// What all paths lead to: one flow to the peer. Check answers go back to whoever asked, media
    /// goes to whoever sent media last.
    async fn relay(target: SocketAddr) -> SocketAddr {
        let front = bind_udp(Ipv4Addr::LOCALHOST).unwrap();
        let back = bind_udp(Ipv4Addr::LOCALHOST).unwrap();
        let address = front.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut a, mut b) = (vec![0u8; 4096], vec![0u8; 4096]);
            let (mut askers, mut media) = (HashMap::new(), None);
            loop {
                tokio::select! {
                    Ok((n, from)) = front.recv_from(&mut a) => {
                        match stun_tx(&a[..n]) {
                            Some(tx) => { askers.insert(tx, from); media.get_or_insert(from); }
                            None => media = Some(from),
                        }
                        let _ = back.send_to(&a[..n], target).await;
                    }
                    Ok((n, _)) = back.recv_from(&mut b) => {
                        let to = stun_tx(&b[..n]).and_then(|tx| askers.get(&tx).copied()).or(media);
                        if let Some(to) = to { let _ = front.send_to(&b[..n], to).await; }
                    }
                }
            }
        });
        address
    }

    async fn peer() -> RTCPeerConnection {
        let mut engine = SettingEngine::default();
        engine.set_include_loopback_candidate(true);
        let api = APIBuilder::new().with_setting_engine(engine).build();
        api.new_peer_connection(Default::default()).await.unwrap()
    }

    async fn gathered(pc: &RTCPeerConnection, sdp: RTCSessionDescription) -> String {
        let mut done = pc.gathering_complete_promise().await;
        pc.set_local_description(sdp).await.unwrap();
        let _ = done.recv().await;
        pc.local_description().await.unwrap().sdp
    }

    /// The real WebRTC stack on both ends, with links that die under a running session.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn session_survives_dying_links() {
        let (client, server) = (peer().await, peer().await);
        let negotiated = || Some(RTCDataChannelInit { negotiated: Some(0), ..Default::default() });
        let client_dc = client.create_data_channel("t", negotiated()).await.unwrap();
        let server_dc = server.create_data_channel("t", negotiated()).await.unwrap();
        let opened = Arc::new(tokio::sync::Notify::new());
        let notify = opened.clone();
        client_dc.on_open(Box::new(move || {
            notify.notify_one();
            Box::pin(async {})
        }));
        let echo = server_dc.clone();
        server_dc.on_message(Box::new(move |m| {
            let echo = echo.clone();
            Box::pin(async move {
                let _ = echo.send(&m.data).await;
            })
        }));
        let epoch = Instant::now();
        let last_echo = Arc::new(AtomicU64::new(0));
        let seen = last_echo.clone();
        client_dc.on_message(Box::new(move |_| {
            seen.store(epoch.elapsed().as_millis() as u64, Ordering::Relaxed);
            Box::pin(async {})
        }));

        let offer = gathered(&client, client.create_offer(None).await.unwrap()).await;
        assert!(!without_loopback(&offer).contains(" 127.0.0.1 "));
        server.set_remote_description(RTCSessionDescription::offer(without_loopback(&offer)).unwrap()).await.unwrap();
        let answer = gathered(&server, server.create_answer(None).await.unwrap()).await;
        let target: SocketAddr = paths_from(None, &answer)
            .into_iter()
            .find(|p| p.udp.ip().is_loopback())
            .map(|p| SocketAddr::V4(p.udp))
            .unwrap();
        let target = relay(target).await;

        let (a, cut_a) = faulty_link(target).await;
        let (b, cut_b) = faulty_link(target).await;
        cut_a.store(true, Ordering::Relaxed); // the preferred path is dead from the start
        let paths = vec![
            Path { id: "a".into(), udp: a, wss: Some(bridge(target).await) },
            Path { id: "b".into(), udp: b, wss: None },
        ];
        let events = Arc::new(Mutex::new(Vec::new()));
        let sink = events.clone();
        let mux = PathMux::start(paths, &offer, &answer, move |e| sink.lock().unwrap().push(e)).unwrap();
        client.set_remote_description(RTCSessionDescription::answer(mux.answer.clone()).unwrap()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(5), opened.notified()).await.expect("connects although one path is dead");

        let sender = client_dc.clone();
        tokio::spawn(async move {
            while sender.send_text("ping").await.is_ok() {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        });
        let silent_for = |ms: u64| {
            let last_echo = last_echo.clone();
            async move {
                tokio::time::sleep(Duration::from_millis(ms)).await;
                epoch.elapsed().as_millis() as u64 - last_echo.load(Ordering::Relaxed)
            }
        };
        assert!(silent_for(1500).await < 500, "echo flows before anything breaks");
        cut_b.store(true, Ordering::Relaxed); // both UDP paths are gone now: port 443 has to carry it
        assert!(silent_for(3000).await < 500, "session goes on after its path died: {:?}", events.lock().unwrap());
        let last = events.lock().unwrap().iter().rev().find_map(|e| match e {
            PathEvent::Path { id, .. } => Some(id.clone()),
            _ => None,
        });
        assert_eq!(last.as_deref(), Some("a-443"));
        drop(mux);
        let _ = client.close().await;
        let _ = server.close().await;
    }
}
