import Foundation
import Network
import WebKit

public enum RealtimeTransportEvent {
    case status(String)
    case iceStateChanged(String)
    /// The engine gave up on a path before the session was ready and is reconnecting on its own.
    case transportRetry(attempt: Int, reason: String)
    /// A session that was running lost every path. The engine is starting a new one that continues it.
    case sessionResuming(attempt: Int, reason: String)
    /// The media moved to another network path; the session goes on.
    case pathChanged(id: String, reason: String, rttMs: Double)
    case dataChannelOpen
    case micStatus(available: Bool, reason: String)
    case notice(String)
    case dcSendError(op: String, message: String)
    case sessionCreated(sessionId: String, heartbeatSec: Int, initialBilledSec: Int)
    case heartbeat(sessionId: String, deltaSec: Int, totalBilledSec: Int, statusCode: Int)
    case ready
    case audioLevel(Float)
    case transcript(role: String, text: String, isFinal: Bool)
    /// Assistant captions on screen are void: the user interrupted, or the session ended.
    case transcriptCleared
    /// The provider dropped its queued speech because the user started talking (screen mode).
    case bargeIn
    /// Numeric latency counters for the last interval. Never contains screen, transcript or key data.
    case metrics([String: Double])
    case voicePreviewState(voice: String, playing: Bool)
    case disconnected(sessionId: String, totalBilledSec: Int)
    case error(String)
    case commands(updates: [[String: Any]], cancelledIds: [String], videoWidth: CGFloat, videoHeight: CGFloat, elapsedUs: Int64)
}

/// Serves the media engine page from a loopback origin, which WebKit treats as a secure context.
final class EnginePageServer {
    private var listener: NWListener?
    private let response: Data
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.loopback", qos: .userInitiated)

    init(html: String) {
        let body = Data(html.utf8)
        response = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8) + body
    }

    func start(onReady: @escaping (UInt16) -> Void) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let nw = try? NWListener(using: params, on: .any) else { return }
        nw.stateUpdateHandler = { [weak nw] state in
            if case .ready = state, let port = nw?.port?.rawValue {
                DispatchQueue.main.async { onReady(port) }
            }
        }
        nw.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            conn.start(queue: self.queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
                guard let self = self, data != nil else {
                    conn.cancel()
                    return
                }
                conn.send(content: self.response, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        nw.start(queue: queue)
        listener = nw
    }
}

public final class RealtimeWebRTCBridge: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKUIDelegate {
    public private(set) var webView: WKWebView!
    public private(set) var isEngineReady = false
    public var onEvent: ((RealtimeTransportEvent) -> Void)?
    private var pageServer: EnginePageServer!
    private var paths: (id: Int, mux: MediaPathMux)?
    private var pathsSeq = 0

    public init(capturer: NativeScreenCapturer) {
        super.init()
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "heydive")
        cfg.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "heydivePaths")
        cfg.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 2, height: 2), configuration: cfg)
        webView.uiDelegate = self
        webView.alphaValue = 0.01

        capturer.frames.start { [weak self] framePort in
            guard let self = self else { return }
            // Injected natively: the token must not be readable from the loopback page server.
            self.webView.configuration.userContentController.addUserScript(WKUserScript(
                source: "window.heydiveFrames = { port: \(framePort), token: '\(capturer.frames.token)' };",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
            self.pageServer = EnginePageServer(html: Self.engineHTML)
            self.pageServer.start { [weak self] port in
                self?.webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
                self?.isEngineReady = true
            }
        }
    }

    public func prewarm(baseUrl: String, fallbackUrls: [String] = [], apiKey: String) {
        let cfg: [String: Any] = [
            "baseUrl": baseUrl,
            "fallbackUrls": fallbackUrls,
            "apiKey": apiKey
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let jsonStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydivePrewarm && window.heydivePrewarm(\(jsonStr))", completionHandler: nil)
        }
    }

    public func connect(baseUrl: String, fallbackUrls: [String] = [], apiKey: String, enableMic: Bool, muted: Bool, effort: String = "low", width: Int, height: Int, mode: String = "screen", voice: String = "marin") {
        let cfg: [String: Any] = [
            "baseUrl": baseUrl,
            "fallbackUrls": fallbackUrls,
            "apiKey": apiKey,
            "enableMic": enableMic,
            "muted": muted,
            "effort": effort,
            "width": width,
            "height": height,
            "mode": mode,
            "voice": voice
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let jsonStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveConnect(\(jsonStr))", completionHandler: nil)
        }
    }

    public func previewVoice(baseUrl: String, fallbackUrls: [String] = [], apiKey: String, voice: String) {
        let cfg: [String: Any] = [
            "baseUrl": baseUrl,
            "fallbackUrls": fallbackUrls,
            "apiKey": apiKey,
            "voice": voice
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let jsonStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydivePreviewVoice && window.heydivePreviewVoice(\(jsonStr))", completionHandler: nil)
        }
    }

    public func stopVoicePreview() {
        webView.evaluateJavaScript("window.heydiveStopVoicePreview && window.heydiveStopVoicePreview()", completionHandler: nil)
    }

    public func setMicMuted(_ muted: Bool) {
        webView.evaluateJavaScript("window.heydiveSetMicMuted(\(muted ? "true" : "false"))", completionHandler: nil)
    }

    public func disconnect(baseUrl: String, apiKey: String, skipHangup: Bool = false) {
        if let data = try? JSONSerialization.data(withJSONObject: [baseUrl, apiKey]),
           let arrStr = String(data: data, encoding: .utf8) {
            let skipStr = skipHangup ? "true" : "false"
            webView.evaluateJavaScript("window.heydiveDisconnect((\(arrStr))[0], (\(arrStr))[1], \(skipStr))", completionHandler: nil)
        }
    }

    public func sendText(_ text: String) {
        if let data = try? JSONSerialization.data(withJSONObject: [text]),
           let arrStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveSendText((\(arrStr))[0])", completionHandler: nil)
        }
    }

    public func acknowledgeCommands(results: [[String: Any]], heldModifiers: [String]) {
        if let rData = try? JSONSerialization.data(withJSONObject: [results, heldModifiers]),
           let rStr = String(data: rData, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveAck((\(rStr))[0], (\(rStr))[1])", completionHandler: nil)
        }
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.grant)
    }

    /// The page asks for its answer to be carried over several paths. The reply is the answer to give
    /// WebRTC, or null when there is only one path and nothing to choose from.
    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        let body = message.body as? [String: Any]
        guard let answer = body?["answer"] as? String, let offer = body?["offer"] as? String,
              let serverUfrag = PathSDP.attribute("ice-ufrag", in: answer),
              let serverPwd = PathSDP.attribute("ice-pwd", in: answer),
              let clientUfrag = PathSDP.attribute("ice-ufrag", in: offer) else {
            replyHandler(nil, nil)
            return
        }
        var list = ((body?["paths"] as? [[String: Any]]) ?? []).compactMap(MediaPathMux.Path.init)
        if list.isEmpty {
            list = PathSDP.hosts(in: answer).enumerated().map { MediaPathMux.Path(id: "udp\($0.offset + 1)", udp: $0.element) }
        }
        pathsSeq += 1
        let id = pathsSeq
        guard list.count > 1 || list.first?.wss != nil,
              let mux = MediaPathMux(paths: list, credentials: .init(serverUfrag: serverUfrag, clientUfrag: clientUfrag, serverPwd: serverPwd), onEvent: { [weak self] event in
                  DispatchQueue.main.async { self?.handlePath(event, id: id) }
              }),
              let port = mux.start() else {
            replyHandler(nil, nil)
            return
        }
        paths?.mux.stop()
        paths = (id, mux)
        replyHandler(["id": id, "sdp": PathSDP.pointing(answer, to: port)] as [String: Any], nil)
    }

    private func handlePath(_ event: MediaPathMux.Event, id: Int) {
        guard paths?.id == id else { return }
        switch event {
        case let .path(path, reason, rttMs): onEvent?(.pathChanged(id: path, reason: reason, rttMs: rttMs))
        case .lost: webView.evaluateJavaScript("window.heydivePathsLost(\(id), true)", completionHandler: nil)
        case .recovered: webView.evaluateJavaScript("window.heydivePathsLost(\(id), false)", completionHandler: nil)
        }
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "status":
            onEvent?(.status((body["text"] as? String) ?? ""))
        case "ice":
            onEvent?(.iceStateChanged((body["state"] as? String) ?? ""))
        case "transport_retry":
            onEvent?(.transportRetry(attempt: (body["attempt"] as? Int) ?? 0, reason: (body["reason"] as? String) ?? ""))
        case "session_resuming":
            onEvent?(.sessionResuming(attempt: (body["attempt"] as? Int) ?? 0, reason: (body["reason"] as? String) ?? ""))
        case "paths_close":
            if let id = body["id"] as? Int, id == paths?.id {
                paths?.mux.stop()
                paths = nil
            }
        case "dc_open":
            onEvent?(.dataChannelOpen)
        case "mic_status":
            let avail = (body["available"] as? Bool) ?? true
            let reason = (body["reason"] as? String) ?? ""
            onEvent?(.micStatus(available: avail, reason: reason))
        case "notice":
            onEvent?(.notice((body["message"] as? String) ?? ""))
        case "dc_send_error":
            let op = (body["op"] as? String) ?? "unknown"
            let msg = (body["message"] as? String) ?? "send_failed"
            onEvent?(.dcSendError(op: op, message: msg))
        case "session_meta":
            let sid = (body["sessionId"] as? String) ?? ""
            let hb = (body["heartbeatSec"] as? NSNumber)?.intValue ?? 10
            let initSec = (body["initialBilledSec"] as? NSNumber)?.intValue ?? 10
            onEvent?(.sessionCreated(sessionId: sid, heartbeatSec: hb, initialBilledSec: initSec))
        case "heartbeat":
            let sid = (body["sessionId"] as? String) ?? ""
            let delta = (body["deltaSec"] as? NSNumber)?.intValue ?? 0
            let total = (body["totalBilledSec"] as? NSNumber)?.intValue ?? 0
            let code = (body["statusCode"] as? NSNumber)?.intValue ?? 200
            onEvent?(.heartbeat(sessionId: sid, deltaSec: delta, totalBilledSec: total, statusCode: code))
        case "ready":
            onEvent?(.ready)
        case "level":
            let val = (body["value"] as? NSNumber)?.floatValue ?? 0
            onEvent?(.audioLevel(val))
        case "transcript":
            let role = (body["role"] as? String) ?? "assistant"
            let text = (body["text"] as? String) ?? ""
            let isFinal = (body["isFinal"] as? Bool) ?? false
            onEvent?(.transcript(role: role, text: text, isFinal: isFinal))
        case "transcript_clear":
            onEvent?(.transcriptCleared)
        case "barge_in":
            onEvent?(.bargeIn)
        case "metrics":
            let raw = (body["fields"] as? [String: Any]) ?? [:]
            onEvent?(.metrics(raw.compactMapValues { ($0 as? NSNumber)?.doubleValue }))
        case "preview_state":
            let voice = (body["voice"] as? String) ?? ""
            let playing = (body["playing"] as? Bool) ?? false
            onEvent?(.voicePreviewState(voice: voice, playing: playing))
        case "disconnected":
            let sid = (body["sessionId"] as? String) ?? ""
            let total = (body["totalBilledSec"] as? NSNumber)?.intValue ?? 0
            onEvent?(.disconnected(sessionId: sid, totalBilledSec: total))
        case "error":
            onEvent?(.error((body["message"] as? String) ?? "Connection error"))
        case "commands":
            let vw = CGFloat((body["vw"] as? NSNumber)?.doubleValue ?? 1440)
            let vh = CGFloat((body["vh"] as? NSNumber)?.doubleValue ?? 900)
            let baseUs = (body["elapsedUs"] as? NSNumber)?.int64Value ?? 0
            let updates = (body["updates"] as? [[String: Any]]) ?? []
            let cancelled = (body["cancelled"] as? [String]) ?? []
            onEvent?(.commands(updates: updates, cancelledIds: cancelled, videoWidth: vw, videoHeight: vh, elapsedUs: baseUs))
        default:
            break
        }
    }

    public static let engineHTML = """
    <!doctype html><html><body>
    <canvas id="c" width="1440" height="900"></canvas>
    <audio id="a" autoplay></audio>
    <audio id="previewAudio"></audio>
    <script id="playoutCore">\(VoiceTimelineCore.playoutJS)</script>
    <script>\(VoiceTimelineCore.captionJS)</script>
    <script>
    const MAX_DC_BYTES = 64 * 1024;
    const MAX_USER_TEXT_BYTES = 8 * 1024;
    const textEncoder = (typeof TextEncoder !== "undefined") ? new TextEncoder() : null;
    let pc = null, dc = null, canvasStream = null, micStream = null, startTime = 0, hbTimer = null;
    let activeSessionId = "", activeBaseUrl = "", lastTotalBilledSec = 0, micMuted = false;
    let connectSeq = 0, hbFailCount = 0;
    let meterTimer = null, meterCtx = null, meterMicAnalyser = null, meterRemoteAnalyser = null, meterMicSrc = null, meterRemoteSrc = null;
    let meterFallbackPeak = 0, transcriptUserBuf = "";
    const previewBlobCache = new Map();
    let activePreviewVoice = "", previewReqSeq = 0;
    const seen = new Set();

    function stopAudioMeter() {
      if (meterTimer) { clearInterval(meterTimer); meterTimer = null; }
      try { meterMicSrc && meterMicSrc.disconnect(); } catch {}
      try { meterRemoteSrc && meterRemoteSrc.disconnect(); } catch {}
      try { meterMicAnalyser && meterMicAnalyser.disconnect(); } catch {}
      try { meterRemoteAnalyser && meterRemoteAnalyser.disconnect(); } catch {}
      meterMicSrc = meterRemoteSrc = meterMicAnalyser = meterRemoteAnalyser = null;
      if (meterCtx) { try { meterCtx.close(); } catch {} meterCtx = null; }
      meterFallbackPeak = 0;
    }

    function ensureMeterCtx() {
      if (meterCtx) return meterCtx;
      const AC = window.AudioContext || window.webkitAudioContext;
      if (!AC) return null;
      try {
        meterCtx = new AC();
        if (meterCtx.state === "suspended") { meterCtx.resume().catch(() => {}); }
      } catch {
        meterCtx = null;
      }
      return meterCtx;
    }

    function attachMeterStream(stream, isRemote) {
      if (!stream || !stream.getAudioTracks || !stream.getAudioTracks().length) return;
      const ctx = ensureMeterCtx();
      if (!ctx) return;
      try {
        const analyser = ctx.createAnalyser();
        analyser.fftSize = 256;
        analyser.smoothingTimeConstant = 0.55;
        const src = ctx.createMediaStreamSource(stream);
        src.connect(analyser);
        if (isRemote) {
          try { meterRemoteSrc && meterRemoteSrc.disconnect(); } catch {}
          try { meterRemoteAnalyser && meterRemoteAnalyser.disconnect(); } catch {}
          meterRemoteSrc = src;
          meterRemoteAnalyser = analyser;
        } else {
          try { meterMicSrc && meterMicSrc.disconnect(); } catch {}
          try { meterMicAnalyser && meterMicAnalyser.disconnect(); } catch {}
          meterMicSrc = src;
          meterMicAnalyser = analyser;
        }
      } catch {}
    }

    function analyserLevel(analyser) {
      if (!analyser) return 0;
      const buf = new Uint8Array(analyser.fftSize);
      analyser.getByteTimeDomainData(buf);
      let sum = 0;
      for (let i = 0; i < buf.length; i++) {
        const v = (buf[i] - 128) / 128;
        sum += v * v;
      }
      return Math.min(1, Math.sqrt(sum / buf.length) * 4.2);
    }

    function startAudioMeter() {
      if (meterTimer) return;
      meterTimer = setInterval(() => {
        const micLvl = micMuted ? 0 : analyserLevel(meterMicAnalyser);
        const remLvl = analyserLevel(meterRemoteAnalyser);
        const fbLvl = meterFallbackPeak;
        meterFallbackPeak *= 0.72;
        const lvl = Math.max(micLvl, remLvl, fbLvl);
        post("level", { value: lvl });
      }, 60);
    }

    // --- Latency telemetry: numbers only, one summary every 10 s while a session is live.
    let metricSamples = {}, metricCounts = {}, metricTimer = null, jitterTimer = null, metricPrev = {}, remoteJitterMs = 0;
    function sampleMetric(name, value) {
      const list = metricSamples[name] || (metricSamples[name] = []);
      if (list.length < 600 && isFinite(value)) list.push(value);
    }
    function countMetric(name, n = 1) { metricCounts[name] = (metricCounts[name] || 0) + n; }
    function sinceLast(name, value) {
      const d = value - (metricPrev[name] || 0);
      metricPrev[name] = value;
      return d;
    }
    async function readPeerStats(peer, fields) {
      const report = await peer.getStats();
      report.forEach((s) => {
        if (s.type === "candidate-pair" && s.nominated && s.state === "succeeded") {
          if (s.currentRoundTripTime !== undefined) fields.rtt_ms = s.currentRoundTripTime * 1000;
          if (s.availableOutgoingBitrate) fields.uplink_kbps = s.availableOutgoingBitrate / 1000;
        } else if (s.type === "outbound-rtp" && s.kind === "video") {
          const enc = sinceLast("fe", s.framesEncoded || 0), pkts = sinceLast("ps", s.packetsSent || 0);
          fields.video_frames = enc;
          if (enc > 0) {
            fields.encode_ms = sinceLast("te", s.totalEncodeTime || 0) * 1000 / enc;
            if (s.qpSum !== undefined) fields.video_qp = sinceLast("qp", s.qpSum) / enc;
          }
          if (pkts > 0 && s.totalPacketSendDelay !== undefined) fields.send_queue_ms = sinceLast("sd", s.totalPacketSendDelay) * 1000 / pkts;
          fields.video_kbps = sinceLast("bs", s.bytesSent || 0) * 8 / 10000;
          fields.nack = sinceLast("nk", s.nackCount || 0);
          fields.pli = sinceLast("pl", s.pliCount || 0);
        } else if (s.type === "remote-inbound-rtp" && s.kind === "video") {
          fields.uplink_lost = sinceLast("ul", s.packetsLost || 0);
          if (s.jitter !== undefined) fields.uplink_jitter_ms = s.jitter * 1000;
        } else if (s.type === "inbound-rtp" && s.kind === "audio") {
          if (remoteJitterMs) fields.voice_buffer_ms = remoteJitterMs;
          if (s.jitter !== undefined) fields.voice_jitter_ms = s.jitter * 1000;
          fields.voice_lost = sinceLast("al", s.packetsLost || 0);
          fields.voice_concealed = sinceLast("cs", s.concealedSamples || 0);
        }
      });
    }
    // How long received speech currently waits before it is played.
    async function readRemoteJitter() {
      const receiver = pc && pc.getReceivers && pc.getReceivers().find(r => r.track && r.track.kind === "audio");
      if (!receiver) return;
      try {
        (await receiver.getStats()).forEach((s) => {
          if (s.type !== "inbound-rtp") return;
          const out = sinceLast("je", s.jitterBufferEmittedCount || 0), hold = sinceLast("jd", s.jitterBufferDelay || 0);
          if (out > 0) remoteJitterMs = hold * 1000 / out;
        });
      } catch {}
    }
    async function reportMetrics() {
      const fields = Object.assign({}, metricCounts), samples = metricSamples;
      metricSamples = {}; metricCounts = {};
      for (const name in samples) {
        const v = samples[name].sort((a, b) => a - b);
        fields[name + "_p50"] = v[Math.round((v.length - 1) * 0.5)];
        fields[name + "_p95"] = v[Math.round((v.length - 1) * 0.95)];
        fields[name + "_n"] = v.length;
      }
      if (voiceStats) for (const name in voiceStats) fields["voice_" + name] = sinceLast("v_" + name, voiceStats[name]);
      try { if (pc) await readPeerStats(pc, fields); } catch {}
      if (Object.keys(fields).length) post("metrics", { fields });
    }
    function startMetrics() {
      stopMetrics();
      metricSamples = {}; metricCounts = {}; metricPrev = {}; remoteJitterMs = 0;
      metricTimer = setInterval(reportMetrics, 10000);
      if (pc) jitterTimer = setInterval(readRemoteJitter, 1000);
    }
    function stopMetrics() {
      clearInterval(jitterTimer);
      if (!metricTimer) return;
      clearInterval(metricTimer);
      metricTimer = null;
      reportMetrics();
    }

    // --- Captions follow the speaker, see HeyDiveCaptionTimeline.
    let voicePushed = 0, voicePlayed = 0, voiceStats = null, captionTimer = null;
    const captions = new HeyDiveCaptionTimeline(
      (text, isFinal) => post("transcript", { role: "assistant", text, isFinal }),
      () => post("transcript_clear")
    );
    function speakerDelayMs() {
      if (!voiceAudioCtx) return 0;
      return Math.min(500, (voiceAudioCtx.outputLatency || voiceAudioCtx.baseLatency || 0) * 1000);
    }
    function captionClock() {
      if (activeVoiceTransport === "webrtc") {
        // Text and audio travel separately here; the jitter buffer is the part of the audio delay we can see.
        const wait = Math.min(500, remoteJitterMs);
        return { pushed: 0, played: Infinity, wait, delayMs: wait };
      }
      return { pushed: voicePushed, played: voicePlayed, delayMs: (voicePushed - voicePlayed) * 1000 / VOICE_RATE + speakerDelayMs() };
    }
    function pollCaptions() {
      captions.poll(activeVoiceTransport === "webrtc" ? Infinity : voicePlayed, performance.now());
      while (captions.holds.length) sampleMetric("caption_hold_ms", captions.holds.pop());
      if (captions.pending.length && !captionTimer) captionTimer = setInterval(pollCaptions, 20);
      else if (!captions.pending.length && captionTimer) { clearInterval(captionTimer); captionTimer = null; }
    }
    function onPlayoutPosition(m) {
      voiceStats = m.stats;
      if (!m.buffering) {
        meterFallbackPeak = Math.max(meterFallbackPeak, 0.52);
        sampleMetric("voice_buffer_ms", (m.pushed - m.played) * 1000 / VOICE_RATE);
      }
      // The device still has to play what the graph just produced (noticeable on Bluetooth).
      const apply = () => { voicePlayed = Math.max(voicePlayed, m.played); if (captions.pending.length) pollCaptions(); };
      const wait = speakerDelayMs();
      if (wait > 8) setTimeout(apply, wait); else apply();
    }
    function interruptAssistant() {
      if (activeVoiceTransport === "webrtc" || activeSessionMode.value === "screen") muteRemoteTail();
      else clearVoicePlayback();
      captions.interrupt();
      pollCaptions();
    }
    // The peer connection offers no way to flush its jitter buffer, so silence what is left in it.
    let remoteTailTimer = null;
    function muteRemoteTail() {
      const el = document.getElementById("a");
      if (!el) return;
      el.muted = true;
      clearTimeout(remoteTailTimer);
      remoteTailTimer = setTimeout(() => { el.muted = false; }, Math.max(80, Math.min(300, remoteJitterMs + 20)));
    }

    function handleTranscriptMessage(msg) {
      if (!msg || !msg.type) return;
      const t = msg.type;
      const id = msg.response_id || (msg.response && msg.response.id) || "";
      const role = String((msg.turn && msg.turn.role) || msg.role || "").toLowerCase();
      if (t === "turn.created") {
        if (role === "user") { transcriptUserBuf = ""; interruptAssistant(); }
        else if (role === "assistant") captions.turnStarted();
      } else if (t === "response.created") {
        captions.turnStarted();
      } else if (t === "input_audio_buffer.speech_started" || t === "output_audio.playback.clear" || t === "turn.interrupted") {
        interruptAssistant();
      } else if (t === "input_transcript.added" || t === "conversation.input_transcript.delta" || t === "conversation.item.input_audio_transcription.delta") {
        const delta = (msg.item && msg.item.text) || msg.delta || msg.text || "";
        if (delta) {
          transcriptUserBuf += delta;
          post("transcript", { role: "user", text: transcriptUserBuf, isFinal: false });
        }
      } else if (t === "conversation.item.input_audio_transcription.completed" || (t === "turn.done" && role === "user")) {
        const full = msg.transcript || (msg.turn && msg.turn.transcript) || transcriptUserBuf;
        if (full) post("transcript", { role: "user", text: full, isFinal: true });
        transcriptUserBuf = "";
      } else if (t === "output_transcript.added" || t === "response.audio_transcript.delta" || t === "response.output_audio_transcript.delta") {
        captions.delta((msg.item && msg.item.text) || msg.delta || msg.text || "", id, captionClock(), performance.now());
        pollCaptions();
      } else if (t === "response.audio_transcript.done" || t === "response.output_audio_transcript.done" || (t === "turn.done" && role === "assistant")) {
        captions.done(msg.transcript || (msg.turn && msg.turn.transcript) || "", id, captionClock(), performance.now());
        pollCaptions();
      }
    }

    window.heydiveStopVoicePreview = function() {
      previewReqSeq++;
      const el = document.getElementById("previewAudio");
      if (el) {
        try { el.pause(); el.currentTime = 0; el.src = ""; } catch {}
      }
      if (activePreviewVoice) {
        const oldVoice = activePreviewVoice;
        activePreviewVoice = "";
        post("preview_state", { voice: oldVoice, playing: false });
      }
    };

    window.heydivePreviewVoice = async function(cfg) {
      const voice = String((cfg && cfg.voice) || "").trim().toLowerCase();
      if (!voice) return;
      if (activePreviewVoice === voice) {
        window.heydiveStopVoicePreview();
        return;
      }
      window.heydiveStopVoicePreview();
      const myReq = ++previewReqSeq;
      activePreviewVoice = voice;
      post("preview_state", { voice, playing: true });

      const el = document.getElementById("previewAudio");
      const playUrl = (blobUrl) => {
        if (myReq !== previewReqSeq || !el) return;
        el.src = blobUrl;
        el.onended = () => {
          if (myReq !== previewReqSeq) return;
          activePreviewVoice = "";
          post("preview_state", { voice, playing: false });
        };
        el.onerror = () => {
          if (myReq !== previewReqSeq) return;
          activePreviewVoice = "";
          post("preview_state", { voice, playing: false });
        };
        const p = el.play();
        if (p && p.catch) {
          p.catch(() => {
            if (myReq !== previewReqSeq) return;
            activePreviewVoice = "";
            post("preview_state", { voice, playing: false });
          });
        }
      };

      if (previewBlobCache.has(voice)) {
        playUrl(previewBlobCache.get(voice));
        return;
      }
      const sigOrder = [];
      for (const ep of [cfg.baseUrl, ...(cfg.fallbackUrls || [])]) {
        const clean = String(ep || "").replace(/\\/+$/, "");
        if (clean && !sigOrder.includes(clean)) sigOrder.push(clean);
      }
      for (const cand of sigOrder) {
        if (myReq !== previewReqSeq) return;
        try {
          const resp = await fetchWithTimeout(cand + "/v1/realtime/voices?preview=" + encodeURIComponent(voice), {
            method: "GET",
            headers: { "Authorization": "Bearer " + (cfg.apiKey || "") }
          }, 8000);
          if (!resp.ok) continue;
          const blob = await resp.blob();
          if (myReq !== previewReqSeq) return;
          const url = URL.createObjectURL(blob);
          previewBlobCache.set(voice, url);
          playUrl(url);
          return;
        } catch {}
      }
      if (myReq === previewReqSeq) {
        activePreviewVoice = "";
        post("preview_state", { voice, playing: false });
      }
    };
    const canvas = document.getElementById("c");
    const ctx2d = canvas.getContext("2d");
    ctx2d.fillStyle = "#111";
    ctx2d.fillRect(0, 0, canvas.width, canvas.height);

    function utf8ByteLength(str) {
      if (textEncoder) return textEncoder.encode(str).length;
      return unescape(encodeURIComponent(str)).length;
    }

    function isStale(seq) { return seq !== connectSeq; }

    function isRetryableStatus(code) {
      return code === 502 || code === 503 || code === 504;
    }

    function isQuotaErrorText(raw) {
      const s = String(raw || "").toLowerCase();
      return s.includes("insufficient_user_quota") || s.includes("insufficient_quota") || s.includes("quota") || s.includes("余额");
    }

    function safeUUID() {
      if (typeof crypto !== "undefined" && crypto.randomUUID) return crypto.randomUUID();
      return "xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx".replace(/[xy]/g, c => {
        const r = (Math.random() * 16) | 0, v = c === "x" ? r : (r & 0x3) | 0x8;
        return v.toString(16);
      });
    }

    function post(kind, payload = {}) {
      try { window.webkit.messageHandlers.heydive.postMessage(Object.assign({ kind }, payload)); } catch {}
    }
    function evtId() { return "evt_" + safeUUID().replace(/-/g, ""); }

    if (navigator.mediaDevices && navigator.mediaDevices.addEventListener) {
      navigator.mediaDevices.addEventListener("devicechange", () => {
        if (!pc) return;
        const tracks = micStream ? micStream.getAudioTracks().filter(t => t.readyState === "live") : [];
        if (tracks.length === 0) {
          post("mic_status", { available: false, reason: "devicechange" });
        }
      });
    }

    async function fetchWithTimeout(url, opts, timeoutMs) {
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), timeoutMs);
      try {
        return await fetch(url, Object.assign({}, opts, { signal: ctrl.signal }));
      } finally {
        clearTimeout(timer);
      }
    }

    async function hangupSession(base, sid, apiKey) {
      const cleanBase = String(base || "").replace(/\\/+$/, "");
      if (!sid || !cleanBase) return null;
      try {
        const r = await fetchWithTimeout(cleanBase + "/v1/skydive/sessions/" + sid + "/hangup", {
          method: "POST",
          headers: { "Content-Type": "application/json", "Authorization": "Bearer " + apiKey },
          body: "{}",
          keepalive: true
        }, 2200);
        if (r.ok) {
          const j = await r.json();
          if (j && typeof j.total_billed_seconds === "number") return j.total_billed_seconds;
        }
      } catch {}
      return null;
    }

    function cleanupLocalMedia(localPc, localDc, localCanvasStream, localMicStream) {
      if (localPc && localPc.heydivePathsId) post("paths_close", { id: localPc.heydivePathsId });
      try { localDc && localDc.close(); } catch {}
      try { localPc && localPc.close(); } catch {}
      if (localCanvasStream) localCanvasStream.getTracks().forEach(t => t.stop());
      if (localMicStream) localMicStream.getTracks().forEach(t => t.stop());
    }

    window.heydiveSetMicMuted = function(muted) {
      micMuted = !!muted;
      if (micStream) {
        micStream.getAudioTracks().forEach(t => { t.enabled = !micMuted; });
      }
    };

    // --- Screen feed: raw NV12 frames pushed by the native side, newest only, one in flight.
    let frameSocket = null, frameRefreshTimers = [];
    function paintFrame(buf) {
      const h = new DataView(buf);
      const w = h.getUint32(0, true), ht = h.getUint32(4, true), capturedMs = h.getFloat64(8, true);
      if (canvas.width !== w || canvas.height !== ht) { canvas.width = w; canvas.height = ht; }
      const frame = new VideoFrame(new Uint8Array(buf, 24), {
        format: "NV12", codedWidth: w, codedHeight: ht, timestamp: Math.round(capturedMs * 1000),
        colorSpace: { matrix: "bt709", primaries: "bt709", transfer: "bt709", fullRange: false }
      });
      ctx2d.drawImage(frame, 0, 0);
      frame.close();
      sampleMetric("frame_to_encoder_ms", Date.now() - capturedMs);
      // Once the screen settles, repeat the picture so the encoder can sharpen text and answer
      // keyframe requests; it only acts when it is handed a frame.
      frameRefreshTimers.forEach(clearTimeout);
      frameRefreshTimers = [120, 360, 1000].map(ms => setTimeout(touchCanvas, ms));
    }
    function touchCanvas() { ctx2d.drawImage(canvas, 0, 0, 1, 1, 0, 0, 1, 1); }
    function startFrameFeed(mySeq) {
      stopFrameFeed();
      const cfg = window.heydiveFrames;
      const ws = new WebSocket("ws://127.0.0.1:" + cfg.port);
      ws.binaryType = "arraybuffer";
      frameSocket = ws;
      ws.onopen = () => ws.send(cfg.token);
      ws.onmessage = (ev) => {
        if (frameSocket !== ws) return;
        try { paintFrame(ev.data); countMetric("frames_painted"); } catch { countMetric("frames_failed"); }
        ws.send("next");
      };
      ws.onclose = () => {
        if (frameSocket === ws && !isStale(mySeq)) setTimeout(() => { if (frameSocket === ws) startFrameFeed(mySeq); }, 200);
      };
    }
    function stopFrameFeed() {
      frameRefreshTimers.forEach(clearTimeout);
      frameRefreshTimers = [];
      const ws = frameSocket;
      frameSocket = null;
      if (ws) { try { ws.close(); } catch {} }
    }

    // WebRTC starts at 300 kbps and probes upwards, which leaves the first full screen unreadable for
    // about a second. Start near the working rate; congestion control still lowers it when needed.
    function withStartBitrate(sdp) {
      return sdp.replace(/^(a=fmtp:\\d+ .*packetization-mode=1.*?)(\\r?)$/gm, "$1;x-google-start-bitrate=1200$2");
    }

    async function waitIce(peer, ms = 600) {
      if (peer.iceGatheringState === "complete") return;
      await new Promise(res => {
        let done = false, firstCandTimer = null;
        const finish = () => {
          if (done) return;
          done = true;
          clearTimeout(t);
          if (firstCandTimer) clearTimeout(firstCandTimer);
          res();
        };
        const t = setTimeout(finish, ms);
        peer.addEventListener("icecandidate", (ev) => {
          if (!ev.candidate) { finish(); return; }
          if (!firstCandTimer) firstCandTimer = setTimeout(finish, 80);
        });
        peer.addEventListener("icegatheringstatechange", () => {
          if (peer.iceGatheringState === "complete") finish();
        });
      });
    }

    let activeSessionMode = { value: "screen" };
    let activeVoiceTransport = "ws"; // "webrtc" | "ws"
    let voiceWs = null, voiceAudioCtx = null, voiceProcNode = null, voiceSourceNode = null;
    let voiceWorkletNode = null, voiceWorkletUrl = null, voiceSinkGain = null;
    let earconCtx = null;
    const VOICE_DEFAULT_INSTRUCTIONS = "You are a helpful, responsive real-time voice assistant. Reply directly, naturally, and concisely in the user's language (Chinese when spoken to in Chinese) without filler.";

    function ensureEarconCtx() {
      try {
        if (!earconCtx || earconCtx.state === "closed") {
          const AC = window.AudioContext || window.webkitAudioContext;
          if (!AC) return null;
          earconCtx = new AC();
        }
        if (earconCtx.state === "suspended") earconCtx.resume().catch(() => {});
        return earconCtx;
      } catch {
        return null;
      }
    }

    function playTone(ctx, startOffset, freqStart, freqEnd, durationSec, peakGain) {
      const t0 = ctx.currentTime + startOffset;
      const osc = ctx.createOscillator();
      const gain = ctx.createGain();
      osc.type = "sine";
      osc.frequency.setValueAtTime(freqStart, t0);
      if (freqEnd !== freqStart) {
        osc.frequency.exponentialRampToValueAtTime(freqEnd, t0 + durationSec);
      }
      gain.gain.setValueAtTime(0.0001, t0);
      gain.gain.linearRampToValueAtTime(peakGain, t0 + 0.01);
      gain.gain.exponentialRampToValueAtTime(0.0001, t0 + durationSec);
      osc.connect(gain);
      gain.connect(ctx.destination);
      osc.start(t0);
      osc.stop(t0 + durationSec + 0.02);
    }

    function playEarcon(kind) {
      const ctx = ensureEarconCtx();
      if (!ctx) return;
      try {
        if (kind === "start") {
          playTone(ctx, 0, 380, 460, 0.045, 0.06);
        } else if (kind === "ready") {
          // 官方风格温暖清脆双音上行提示（C5 -> G5）
          playTone(ctx, 0, 523.25, 523.25, 0.065, 0.10);
          playTone(ctx, 0.07, 783.99, 783.99, 0.11, 0.10);
        } else if (kind === "hangup") {
          playTone(ctx, 0, 523.25, 349.23, 0.085, 0.07);
        }
      } catch {}
    }

    window.heydivePrewarm = function(cfg) {
      ensureEarconCtx();
      const apiKey = (cfg && cfg.apiKey) || "";
      if (!apiKey) return;
      const order = [];
      for (const ep of [cfg.baseUrl, ...((cfg && cfg.fallbackUrls) || [])]) {
        const clean = String(ep || "").replace(/\\/+$/, "");
        if (clean && !order.includes(clean)) order.push(clean);
      }
      if (!order.length) return;
      fetchWithTimeout(order[0] + "/v1/skydive/ice-servers", {
        headers: { "Authorization": "Bearer " + apiKey }
      }, 3000).catch(() => {});
    };

    async function waitFirstCandidateOrTimeout(peer, ms = 30) {
      if (peer.iceGatheringState === "complete") return;
      const hasCand = (sdp) => typeof sdp === "string" && sdp.includes("\\na=candidate:");
      if (peer.localDescription && hasCand(peer.localDescription.sdp)) return;
      await new Promise((resolve) => {
        let done = false;
        const finish = () => {
          if (done) return;
          done = true;
          clearTimeout(t);
          resolve();
        };
        const t = setTimeout(finish, ms);
        peer.addEventListener("icecandidate", (ev) => {
          if (ev && (ev.candidate || ev.candidate === null)) finish();
        });
        peer.addEventListener("icegatheringstatechange", () => {
          if (peer.iceGatheringState === "complete") finish();
        });
      });
    }
    const VOICE_RATE = 24000;
    let fallbackPlayout = null; // used when the audio worklet is unavailable

    function float32ToPCM16Base64(float32) {
      const buf = new ArrayBuffer(float32.length * 2);
      const view = new DataView(buf);
      for (let i = 0; i < float32.length; i++) {
        const s = Math.max(-1, Math.min(1, float32[i]));
        view.setInt16(i * 2, s < 0 ? s * 0x8000 : s * 0x7fff, true);
      }
      const bytes = new Uint8Array(buf);
      let bin = "";
      for (let i = 0; i < bytes.length; i += 0x8000) {
        bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
      }
      return btoa(bin);
    }

    function decodePCM16Base64ToFloat32(b64) {
      if (!b64) return null;
      const bin = atob(b64);
      const len = Math.floor(bin.length / 2);
      if (len <= 0) return null;
      const out = new Float32Array(len);
      for (let i = 0; i < len; i++) {
        let v = (bin.charCodeAt(i * 2 + 1) << 8) | bin.charCodeAt(i * 2);
        if (v >= 0x8000) v -= 0x10000;
        out[i] = v / 32768;
      }
      return out;
    }

    function playPCM16Base64(b64) {
      const samples = decodePCM16Base64ToFloat32(b64);
      if (!samples || !voiceAudioCtx) return;
      voicePushed += samples.length;
      captions.noteAudio();
      if (voiceWorkletNode) voiceWorkletNode.port.postMessage({ kind: "push", samples }, [samples.buffer]);
      else if (fallbackPlayout) fallbackPlayout.push(samples);
    }

    function flushVoicePlayback() {
      if (voiceWorkletNode) voiceWorkletNode.port.postMessage({ kind: "flush" });
      else if (fallbackPlayout) fallbackPlayout.flush();
    }

    function clearVoicePlayback() {
      if (voiceWorkletNode) voiceWorkletNode.port.postMessage({ kind: "clear" });
      else if (fallbackPlayout) fallbackPlayout.clear();
      voicePlayed = voicePushed;
    }

    function isFatalVoiceErrorCode(code) {
      const c = String(code || "").toLowerCase();
      return c === "insufficient_quota"
        || c === "quota_exceeded"
        || c === "insufficient_user_quota"
        || c === "invalid_api_key"
        || c === "model_not_allowed"
        || c === "realtime_calls_disabled"
        || c === "upstream_connect_failed"
        || c === "upstream_transport";
    }

    function downsampleAverage24k(raw, inRate) {
      if (inRate === 24000) return raw;
      const ratio = inRate / 24000;
      const outLen = Math.max(1, Math.floor(raw.length / ratio));
      const dst = new Float32Array(outLen);
      for (let i = 0; i < outLen; i++) {
        const start = Math.floor(i * ratio);
        const end = Math.min(raw.length, Math.max(start + 1, Math.floor((i + 1) * ratio)));
        let sum = 0;
        for (let j = start; j < end; j++) sum += raw[j];
        dst[i] = sum / (end - start);
      }
      return dst;
    }

    function cleanupVoiceMode() {
      stopAudioMeter();
      transcriptUserBuf = "";
      try { clearVoicePlayback(); } catch {}
      if (captionTimer) { clearInterval(captionTimer); captionTimer = null; }
      captions.reset();
      fallbackPlayout = null;
      voicePushed = voicePlayed = 0;
      voiceStats = null;
      try {
        const audioEl = document.getElementById("a");
        if (audioEl) audioEl.srcObject = null;
      } catch {}
      if (voiceWorkletNode) {
        try { voiceWorkletNode.disconnect(); } catch {}
        try { voiceWorkletNode.port.onmessage = null; } catch {}
        voiceWorkletNode = null;
      }
      if (voiceProcNode) {
        try { voiceProcNode.disconnect(); } catch {}
        try { voiceProcNode.onaudioprocess = null; } catch {}
        voiceProcNode = null;
      }
      if (voiceSourceNode) {
        try { voiceSourceNode.disconnect(); } catch {}
        voiceSourceNode = null;
      }
      if (voiceSinkGain) {
        try { voiceSinkGain.disconnect(); } catch {}
        voiceSinkGain = null;
      }
      if (voiceWorkletUrl) {
        try { URL.revokeObjectURL(voiceWorkletUrl); } catch {}
        voiceWorkletUrl = null;
      }
      if (voiceWs) {
        try { voiceWs.onclose = null; } catch {}
        try { voiceWs.onmessage = null; } catch {}
        try { voiceWs.close(); } catch {}
        voiceWs = null;
      }
      if (voiceAudioCtx) {
        try { voiceAudioCtx.close(); } catch {}
        voiceAudioCtx = null;
      }
    }

    function toWsBase(ep) {
      return String(ep || "").replace(/\\/+$/, "").replace(/^https:\\/\\//i, "wss://").replace(/^http:\\/\\//i, "ws://");
    }

    async function hangupVoiceCall(base, callId, apiKey) {
      const cleanBase = String(base || "").replace(/\\/+$/, "");
      if (!callId || !cleanBase) return;
      try {
        await fetchWithTimeout(cleanBase + "/v1/realtime/calls/" + encodeURIComponent(callId) + "/hangup", {
          method: "POST",
          headers: { "Content-Type": "application/json", "Authorization": "Bearer " + apiKey },
          body: "{}",
          keepalive: true
        }, 2200);
      } catch {}
    }

    function extractCallIdFromHeadersAndBody(resp, parsedJson) {
      if (parsedJson && typeof parsedJson.call_id === "string" && parsedJson.call_id.trim()) {
        return parsedJson.call_id.trim();
      }
      const hdrCid = (resp && resp.headers && resp.headers.get("x-kin-realtime-call-id")) || "";
      if (hdrCid.trim()) return hdrCid.trim();
      const loc = (resp && resp.headers && resp.headers.get("location")) || "";
      if (loc.trim()) {
        const clean = loc.split("?")[0].replace(/\\/+$/, "");
        const parts = clean.split("/");
        if (parts.length && parts[parts.length - 1]) return parts[parts.length - 1].trim();
      }
      return "";
    }

    async function tryConnectVoiceWebRTC(cfg, mySeq, sigOrder, micPromise) {
      for (const cand of sigOrder) {
        if (isStale(mySeq)) return false;
        let localPc = null, sbWs = null, callId = "";
        try {
          // 第 0ms 立即建 RTCPeerConnection + sendrecv 音轨，与后台 getUserMedia 并行！
          localPc = new RTCPeerConnection({ iceServers: [] });
          localPc.ontrack = (e) => {
            if (isStale(mySeq)) return;
            if (e.track.kind === "audio") {
              const stream = e.streams[0] || new MediaStream([e.track]);
              const audioEl = document.getElementById("a");
              if (audioEl) {
                audioEl.srcObject = stream;
                try { audioEl.play && audioEl.play().catch(() => {}); } catch {}
              }
              attachMeterStream(stream, true);
              startAudioMeter();
            }
          };
          const audioTransceiver = localPc.addTransceiver("audio", { direction: "sendrecv" });
          micPromise.then((stream) => {
            if (isStale(mySeq) || !stream) return;
            attachMeterStream(stream, false);
            startAudioMeter();
            const track = stream.getAudioTracks && stream.getAudioTracks()[0];
            if (track) {
              track.enabled = !micMuted;
              audioTransceiver.sender.replaceTrack(track).catch(() => {});
            }
          }).catch(() => {});

          const offer = await localPc.createOffer();
          if (isStale(mySeq)) { try { localPc.close(); } catch {} return false; }
          await localPc.setLocalDescription(offer);
          await waitFirstCandidateOrTimeout(localPc, 30);
          if (isStale(mySeq)) { try { localPc.close(); } catch {} return false; }

          const voiceName = String(cfg.voice || "marin").trim().toLowerCase() || "marin";
          const resp = await fetchWithTimeout(cand + "/v1/realtime/calls?model=gpt-realtime", {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              "Authorization": "Bearer " + cfg.apiKey,
              "X-Heyroute-Media-Relay": "1",
              "X-Heyroute-Realtime-Voice": voiceName
            },
            body: JSON.stringify({
              sdp: localPc.localDescription.sdp,
              session: {
                instructions: VOICE_DEFAULT_INSTRUCTIONS,
                delegation: { type: "client" }
              }
            })
          }, 8000);
          if (resp.status === 401) { const e = new Error("API Key 无效 (401)"); e.fatal = true; throw e; }
          if (!resp.ok) {
            try { localPc.close(); } catch {}
            continue;
          }
          const rawTxt = await resp.text();
          let answerSdp = "", parsed = null;
          if (rawTxt.trim().startsWith("{")) {
            try { parsed = JSON.parse(rawTxt); } catch {}
            if (parsed) answerSdp = parsed.sdp || (parsed.transport && parsed.transport.sdp) || "";
          } else if (rawTxt.trim().startsWith("v=0")) {
            answerSdp = rawTxt;
          }
          callId = extractCallIdFromHeadersAndBody(resp, parsed);
          if (!answerSdp || !callId) {
            if (callId) hangupVoiceCall(cand, callId, cfg.apiKey);
            try { localPc.close(); } catch {}
            continue;
          }

          // 同一毫秒并行建 Sideband WS + setRemoteDescription（不等串行）
          const sbUrl = toWsBase(cand) + "/v1/realtime?intent=quicksilver&call_id=" + encodeURIComponent(callId);
          sbWs = new WebSocket(sbUrl, ["realtime", "openai-insecure-api-key." + cfg.apiKey]);
          const wsOpenPromise = new Promise((resolve, reject) => {
            const t = setTimeout(() => reject(new Error("sideband_timeout")), 4000);
            sbWs.onopen = () => { clearTimeout(t); resolve(); };
            sbWs.onerror = () => { clearTimeout(t); reject(new Error("sideband_error")); };
          });
          const sdpPromise = localPc.setRemoteDescription({ type: "answer", sdp: answerSdp });
          const dtlsReadyPromise = new Promise((resolve, reject) => {
            let settled = false, dtlsFallbackTimer = null;
            const finish = (err) => {
              if (settled) return;
              settled = true;
              clearTimeout(t);
              if (dtlsFallbackTimer) clearTimeout(dtlsFallbackTimer);
              err ? reject(err) : resolve();
            };
            const check = () => {
              const cs = localPc.connectionState;
              if (cs === "connected") { finish(null); return; }
              if (cs === "failed" || cs === "closed") { finish(new Error("pc_" + cs)); return; }
              const ice = localPc.iceConnectionState;
              if (ice === "failed" || ice === "closed") { finish(new Error("ice_" + ice)); return; }
              if ((ice === "connected" || ice === "completed") && typeof cs === "undefined" && !dtlsFallbackTimer) {
                dtlsFallbackTimer = setTimeout(() => finish(null), 220);
              }
            };
            const t = setTimeout(() => finish(new Error("dtls_timeout")), 4500);
            localPc.addEventListener("connectionstatechange", check);
            localPc.addEventListener("iceconnectionstatechange", check);
            check();
          });

          await Promise.all([wsOpenPromise, sdpPromise, dtlsReadyPromise, micPromise]);
          if (isStale(mySeq)) {
            try { sbWs.close(); } catch {}
            hangupVoiceCall(cand, callId, cfg.apiKey);
            try { localPc.close(); } catch {}
            return false;
          }

          pc = localPc;
          voiceWs = sbWs;
          activeSessionId = callId;
          activeBaseUrl = cand;
          activeVoiceTransport = "webrtc";
          localPc.oniceconnectionstatechange = () => {
            if (isStale(mySeq)) return;
            post("ice", { state: localPc.iceConnectionState });
            if (localPc.iceConnectionState === "failed") {
              post("error", { message: "语音媒体连接中断" });
              window.heydiveDisconnect(cand, cfg.apiKey, false);
            }
          };
          sbWs.onmessage = (ev) => {
            if (isStale(mySeq)) return;
            let msg = null;
            try { msg = JSON.parse(ev.data); } catch { return; }
            if (!msg || !msg.type) return;
            handleTranscriptMessage(msg);
            if (msg.type === "error") {
              const code = (msg.error && msg.error.code) || "";
              if (!isFatalVoiceErrorCode(code)) return;
              const em = (msg.error && (msg.error.message || msg.error.code)) || "语音会话异常";
              post("error", { message: em });
              window.heydiveDisconnect(cand, cfg.apiKey, false);
            }
          };
          sbWs.onclose = () => {
            if (isStale(mySeq)) return;
            window.heydiveDisconnect(cand, cfg.apiKey, false);
          };

          startMetrics();
          playEarcon("ready");
          post("session_meta", { sessionId: activeSessionId, heartbeatSec: 10, initialBilledSec: 10 });
          post("ice", { state: localPc.iceConnectionState });
          post("dc_open");
          post("ready");
          return true;
        } catch (err) {
          try { sbWs && sbWs.close(); } catch {}
          if (callId) hangupVoiceCall(cand, callId, cfg.apiKey);
          try { localPc && localPc.close(); } catch {}
          if (err && err.fatal) throw err;
        }
      }
      return false;
    }

    async function connectVoiceMode(cfg, mySeq) {
      activeSessionMode.value = "voice";
      activeVoiceTransport = "ws";
      micMuted = !!cfg.muted;
      playEarcon("start");
      const sigOrder = [];
      for (const ep of [cfg.baseUrl, ...(cfg.fallbackUrls || [])]) {
        const clean = String(ep || "").replace(/\\/+$/, "");
        if (clean && !sigOrder.includes(clean)) sigOrder.push(clean);
      }

      // 麦克风采集与信令握手并行启动，绝不串行阻塞
      const micPromise = (cfg.enableMic && navigator.mediaDevices && navigator.mediaDevices.getUserMedia)
        ? navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } })
            .then((stream) => {
              if (isStale(mySeq)) {
                stream.getTracks().forEach(t => t.stop());
                return null;
              }
              stream.getAudioTracks().forEach(t => { t.enabled = !micMuted; });
              micStream = stream;
              post("mic_status", { available: true, reason: "ok" });
              return stream;
            })
            .catch(() => {
              post("mic_status", { available: false, reason: "denied" });
              return null;
            })
        : Promise.resolve(null);

      post("status", { text: "连接中" });
      const webrtcOk = await tryConnectVoiceWebRTC(cfg, mySeq, sigOrder, micPromise);
      if (webrtcOk || isStale(mySeq)) return;

      const localMicStream = await micPromise;
      if (isStale(mySeq)) return;
      post("status", { text: "换线中" });
      await connectVoiceWSFallback(cfg, mySeq, sigOrder, localMicStream);
    }

    async function connectVoiceWSFallback(cfg, mySeq, sigOrder, existingMicStream) {
      activeVoiceTransport = "ws";
      let openedWs = null, earlyMessages = [], chosenBase = "", lastErr = "所有语音线路均不可达";
      const subprotocols = ["realtime", "openai-insecure-api-key." + cfg.apiKey, "openai-beta.realtime-v1"];
      const voiceName = String(cfg.voice || "marin").trim().toLowerCase() || "marin";
      for (const cand of sigOrder) {
        if (isStale(mySeq)) return;
        try {
          const wsUrl = toWsBase(cand) + "/v1/realtime?model=gpt-realtime&voice=" + encodeURIComponent(voiceName);
          const ws = new WebSocket(wsUrl, subprotocols);
          // The audio graph takes a moment to build; keep what the server says until then.
          earlyMessages = [];
          ws.onmessage = ev => earlyMessages.push(ev);
          await new Promise((resolve, reject) => {
            const timer = setTimeout(() => { try { ws.close(); } catch {} reject(new Error("connect_timeout")); }, 8000);
            ws.onopen = () => { clearTimeout(timer); resolve(); };
            ws.onerror = () => { clearTimeout(timer); reject(new Error("ws_error")); };
          });
          openedWs = ws;
          chosenBase = cand;
          break;
        } catch (err) {
          lastErr = (err && err.message) || String(err);
        }
      }
      if (!openedWs) throw new Error(lastErr);
      if (isStale(mySeq)) { try { openedWs.close(); } catch {} return; }
      voiceWs = openedWs;
      activeBaseUrl = chosenBase;

      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      voiceAudioCtx = new AudioCtx(); // 使用系统硬件原生采样率，避免 WebKit 跨采样率卡顿
      if (voiceAudioCtx.state === "suspended") { try { await voiceAudioCtx.resume(); } catch {} }
      voicePushed = voicePlayed = 0;
      let micReady = false;
      if (existingMicStream && existingMicStream.getAudioTracks().length) {
        voiceSourceNode = voiceAudioCtx.createMediaStreamSource(existingMicStream);
        attachMeterStream(existingMicStream, false);
        startAudioMeter();
        micReady = true;
      }

      let usedWorklet = false;
      if (voiceAudioCtx.audioWorklet && typeof AudioWorkletNode !== "undefined") {
        try {
          const workletCode = document.getElementById("playoutCore").textContent + `
            class HeyDiveVoiceDuplexProcessor extends AudioWorkletProcessor {
              constructor() {
                super();
                this.ratio = sampleRate / 24000;
                this.frac = 0;
                this.micAcc = [];
                this.playout = new HeyDivePlayout(24000);
                this.sinceReport = 0;
                this.wasSpeaking = false;
                this.port.onmessage = (ev) => {
                  const m = ev.data;
                  if (m.kind === "push") this.playout.push(m.samples);
                  else if (m.kind === "flush") this.playout.flush();
                  else if (m.kind === "clear") this.playout.clear();
                };
              }
              process(inputs, outputs) {
                const inCh = inputs[0] && inputs[0][0];
                if (inCh && inCh.length) {
                  while (this.frac < inCh.length) {
                    const s = Math.floor(this.frac);
                    const e = Math.min(inCh.length, Math.max(s + 1, Math.floor(this.frac + this.ratio)));
                    let sum = 0;
                    for (let j = s; j < e; j++) sum += inCh[j];
                    this.micAcc.push(sum / (e - s));
                    this.frac += this.ratio;
                  }
                  this.frac -= inCh.length;
                  while (this.micAcc.length >= 480) {
                    const frame = new Float32Array(this.micAcc.splice(0, 480));
                    this.port.postMessage({ kind: "mic", samples: frame }, [frame.buffer]);
                  }
                }
                const outCh = outputs[0] && outputs[0][0];
                if (outCh && outCh.length) {
                  const p = this.playout;
                  p.pull(outCh, sampleRate);
                  this.sinceReport += outCh.length;
                  if ((p.speaking && this.sinceReport >= sampleRate * 0.015) || p.speaking !== this.wasSpeaking) {
                    this.sinceReport = 0;
                    this.wasSpeaking = p.speaking;
                    this.port.postMessage({ kind: "pos", played: p.played, pushed: p.pushed, buffering: p.buffering, stats: p.stats });
                  }
                }
                return true;
              }
            }
            registerProcessor("heydive-voice-duplex", HeyDiveVoiceDuplexProcessor);
          `;
          const blob = new Blob([workletCode], { type: "application/javascript" });
          voiceWorkletUrl = URL.createObjectURL(blob);
          await voiceAudioCtx.audioWorklet.addModule(voiceWorkletUrl);
          voiceWorkletNode = new AudioWorkletNode(voiceAudioCtx, "heydive-voice-duplex", {
            numberOfInputs: 1,
            numberOfOutputs: 1,
            outputChannelCount: [1]
          });
          voiceWorkletNode.port.onmessage = ev => {
            const m = ev.data;
            if (!m) return;
            if (m.kind === "pos") {
              onPlayoutPosition(m);
            } else if (m.kind === "mic" && m.samples) {
              if (!voiceWs || voiceWs.readyState !== WebSocket.OPEN || micMuted) return;
              voiceWs.send(JSON.stringify({ type: "input_audio_buffer.append", audio: float32ToPCM16Base64(m.samples) }));
            }
          };
          if (micReady && voiceSourceNode) {
            voiceSourceNode.connect(voiceWorkletNode);
          }
          voiceWorkletNode.connect(voiceAudioCtx.destination);
          usedWorklet = true;
        } catch {}
      }
      if (!usedWorklet) {
        voiceProcNode = voiceAudioCtx.createScriptProcessor(1024, 1, 1);
        const playout = fallbackPlayout = new HeyDivePlayout(VOICE_RATE);
        let fallbackAcc = [];
        voiceProcNode.onaudioprocess = ev => {
          if (micReady && voiceWs && voiceWs.readyState === WebSocket.OPEN && !micMuted) {
            const down = downsampleAverage24k(ev.inputBuffer.getChannelData(0), voiceAudioCtx.sampleRate);
            for (let i = 0; i < down.length; i++) fallbackAcc.push(down[i]);
            while (fallbackAcc.length >= 480) {
              const frame = new Float32Array(fallbackAcc.splice(0, 480));
              voiceWs.send(JSON.stringify({ type: "input_audio_buffer.append", audio: float32ToPCM16Base64(frame) }));
            }
          }
          const out = ev.outputBuffer.getChannelData(0);
          playout.pull(out, voiceAudioCtx.sampleRate);
          onPlayoutPosition(playout);
        };
        if (micReady && voiceSourceNode) {
          voiceSourceNode.connect(voiceProcNode);
        }
        voiceProcNode.connect(voiceAudioCtx.destination);
      }

      openedWs.onmessage = ev => {
        if (isStale(mySeq)) return;
        let msg = null;
        try { msg = JSON.parse(ev.data); } catch { return; }
        if (!msg || !msg.type) return;
        handleTranscriptMessage(msg);
        if (msg.type === "session.created") {
          activeSessionId = (msg.session && msg.session.id) || "";
          startMetrics();
          playEarcon("ready");
          post("session_meta", { sessionId: activeSessionId, heartbeatSec: 10, initialBilledSec: 10 });
          post("dc_open");
          post("ready");
        } else if (msg.type === "response.audio.delta" || msg.type === "response.output_audio.delta") {
          startAudioMeter();
          // Frames of an interrupted reply can still be in flight.
          if (!msg.response_id || msg.response_id !== captions.deadId) playPCM16Base64(msg.delta || msg.audio);
        } else if (msg.type === "response.audio.done" || msg.type === "response.output_audio.done") {
          flushVoicePlayback();
        } else if (msg.type === "error") {
          const code = (msg.error && msg.error.code) || "";
          if (!isFatalVoiceErrorCode(code)) return;
          const em = (msg.error && (msg.error.message || msg.error.code)) || "语音会话异常";
          post("error", { message: em });
          window.heydiveDisconnect(chosenBase, cfg.apiKey, true);
        }
      };
      openedWs.onclose = () => {
        if (isStale(mySeq)) return;
        window.heydiveDisconnect(chosenBase, cfg.apiKey, true);
      };
      openedWs.send(JSON.stringify({
        type: "session.update",
        session: { voice: voiceName, input_audio_format: "pcm16", output_audio_format: "pcm16" }
      }));
      earlyMessages.forEach(ev => openedWs.onmessage(ev));
    }

    window.heydiveDisconnect = async function(baseUrl, apiKey, skipHangup = false) {
      const disconnectSeq = ++connectSeq;
      resumeSession = null;
      stopFrameFeed();
      stopMetrics();
      if (hbTimer) { clearInterval(hbTimer); hbTimer = null; }
      hbFailCount = 0;
      const wasVoice = activeSessionMode.value === "voice";
      const wasVoiceWebRTC = wasVoice && activeVoiceTransport === "webrtc";
      cleanupVoiceMode();
      const sid = activeSessionId;
      const hangupBase = (activeBaseUrl || baseUrl || "").replace(/\\/+$/, "");
      let finalTotal = lastTotalBilledSec;
      activeSessionId = "";
      activeBaseUrl = "";
      lastTotalBilledSec = 0;
      activeSessionMode.value = "screen";
      activeVoiceTransport = "ws";
      const oldPc = pc, oldDc = dc, oldCanvas = canvasStream, oldMic = micStream;
      pc = dc = canvasStream = micStream = null;
      seen.clear();
      cleanupLocalMedia(oldPc, oldDc, oldCanvas, oldMic);
      if (wasVoice && !skipHangup) {
        playEarcon("hangup");
      }
      if (wasVoiceWebRTC && sid && hangupBase && !skipHangup) {
        await hangupVoiceCall(hangupBase, sid, apiKey);
      } else if (!wasVoice && sid && hangupBase && !skipHangup) {
        const settled = await hangupSession(hangupBase, sid, apiKey);
        if (typeof settled === "number") finalTotal = settled;
      }
      if (connectSeq === disconnectSeq) {
        post("disconnected", { sessionId: sid, totalBilledSec: finalTotal });
      }
    };

    function safeDcSend(op, obj) {
      if (!dc || dc.readyState !== "open") return false;
      let raw = "";
      try {
        raw = JSON.stringify(obj);
      } catch (e) {
        post("dc_send_error", { op, message: "serialize_failed" });
        return false;
      }
      const bytes = utf8ByteLength(raw);
      if (bytes > MAX_DC_BYTES) {
        post("dc_send_error", { op, message: "payload_too_large:" + bytes });
        if (op === "text") post("notice", { message: "消息过长" });
        return false;
      }
      try {
        dc.send(raw);
        return true;
      } catch (e) {
        post("dc_send_error", { op, message: (e && e.message) || "send_failed" });
        return false;
      }
    }

    window.heydiveSendText = function(text) {
      const s = String(text || "");
      const bytes = utf8ByteLength(s);
      if (bytes > MAX_USER_TEXT_BYTES) {
        post("dc_send_error", { op: "text", message: "text_too_large:" + bytes });
        post("notice", { message: "文本超限" });
        return;
      }
      if (activeSessionMode.value === "voice" && voiceWs && voiceWs.readyState === WebSocket.OPEN) {
        if (activeVoiceTransport === "webrtc") {
          const chunk = s.slice(0, 480);
          voiceWs.send(JSON.stringify({
            type: "session.context.append",
            channel: "speakable",
            content: [{ type: "input_text", text: chunk }]
          }));
          return;
        }
        voiceWs.send(JSON.stringify({
          type: "conversation.item.create",
          item: { type: "message", role: "user", content: [{ type: "input_text", text: s }] }
        }));
        return;
      }
      remember("user", "typed " + JSON.stringify(s.slice(0, 300)));
      safeDcSend("text", {
        event_id: evtId(),
        type: "input.text.append",
        text: s,
        source: "typed",
        submission_id: safeUUID()
      });
    };

    window.heydiveAck = function(results, heldModifiers) {
      safeDcSend("ack", {
        event_id: evtId(),
        type: "computer.command.results",
        results,
        held_modifiers: heldModifiers || []
      });
    };

    // --- What happened so far, so that a session rebuilt after a network loss can carry on.
    let sessionLog = [];
    function remember(who, line) {
      sessionLog.push({ who, line });
      // Capped separately: a burst of drawing commands must not push out what the user asked for.
      const mine = sessionLog.filter(e => e.who === who);
      if (mine.length > (who === "user" ? 8 : 12)) sessionLog.splice(sessionLog.indexOf(mine[0]), 1);
    }
    function describeCommand(cmd) {
      const kind = String((cmd && cmd.type) || "").replace(/^computer\\./, "");
      if (kind === "text") return "typed " + String(cmd.text || "").length + " characters";
      const text = String((cmd && (cmd.text || cmd.keys)) || "").slice(0, 80);
      return text ? kind + " " + JSON.stringify(text) : kind;
    }
    function resumeContext() {
      if (!sessionLog.length) return " The connection dropped and this session continues the previous one. Look at the current screen before acting.";
      return " The connection dropped and this session continues the previous one. Most recent events, oldest first: "
        + sessionLog.map(e => e.who + " " + e.line).join("; ")
        + ". Look at the current screen before acting, do not repeat actions that already took effect, and carry on from there.";
    }

    const RESUME_WINDOW_MS = 30000;
    const RESUME_RETRY_MS = 1000;
    // How long a path may take to answer once the network is back.
    const RECOVERY_CHECK_MS = 700;
    // A live session that keeps losing its network this often within RESUME_MEMORY_MS will not stay up.
    const MAX_RESUMES = 5;
    const RESUME_MEMORY_MS = 600000;
    let resumeSession = null;
    window.heydivePathsLost = function(id, lost) {
      if (!pc || pc.heydivePathsId !== id) return;
      pc.heydivePathsLost = lost;
      if (lost && resumeSession) resumeSession("paths_lost");
    };

    // Some paths to the relay are dead for one particular pair of ports. A new attempt gets new
    // ports, and a session that never became ready is not billed, so reconnecting is free.
    const MAX_TRANSPORT_ATTEMPTS = 4;
    const ICE_CONNECT_TIMEOUT_MS = 3000;
    const READY_TIMEOUT_MS = 6000;
    const FINAL_READY_TIMEOUT_MS = 10000;
    // WebRTC itself reports "disconnected" about 5 s after the last answer.
    const ICE_LOST_MS = 2500;

    window.heydiveConnect = async function(cfg) {
      try { window.heydiveStopVoicePreview && window.heydiveStopVoicePreview(); } catch {}
      const mySeq = ++connectSeq;
      let localPc = null, localDc = null, localCanvasStream = null, localMicStream = null;
      let acquiredSid = "", chosenBase = "";
      let ready = false;
      const attempt = (cfg && cfg.attempt) || 1;
      const resume = (cfg && cfg.resume) || null;
      let iceLostTimer = null;
      resumeSession = null;
      hbFailCount = 0;
      if (attempt === 1 && !resume) sessionLog = [];

      const releaseAttempt = () => {
        ++connectSeq;
        clearTimeout(iceLostTimer);
        stopFrameFeed();
        stopMetrics();
        if (hbTimer) { clearInterval(hbTimer); hbTimer = null; }
        pc = dc = canvasStream = micStream = null;
        activeSessionId = "";
        activeBaseUrl = "";
        lastTotalBilledSec = 0;
        seen.clear();
        cleanupLocalMedia(localPc, localDc, localCanvasStream, localMicStream);
        hangupSession(chosenBase, acquiredSid, cfg.apiKey);
      };

      // The network under a running session is gone. If it comes back soon the session simply goes on.
      // If the gateway answers but the media does not, start another session that knows what
      // happened: the provider cannot move a session to a new connection.
      let recovering = false;
      const mediaIsBack = () => localPc.heydivePathsId
        ? localPc.heydivePathsLost === false
        : ["connected", "completed"].includes(localPc.iceConnectionState);
      const resumeLive = async (reason) => {
        if (!ready || recovering || isStale(mySeq)) return;
        recovering = true;
        const count = (resume && performance.now() - resume.until < RESUME_MEMORY_MS ? resume.count : 0) + 1;
        const until = performance.now() + RESUME_WINDOW_MS;
        post("session_resuming", { attempt: count, reason });
        while (performance.now() < until) {
          let reachable = true;
          try {
            await fetchWithTimeout(chosenBase + "/v1/skydive/ice-servers", { headers: { "Authorization": "Bearer " + cfg.apiKey } }, 2500);
          } catch { reachable = false; }
          await new Promise(r => setTimeout(r, RECOVERY_CHECK_MS));
          if (isStale(mySeq)) return;
          if (mediaIsBack()) {
            recovering = false;
            post("ready");
            return;
          }
          if (reachable) break;
        }
        if (count > MAX_RESUMES) {
          post("error", { message: "连接断开" });
          window.heydiveDisconnect(chosenBase, cfg.apiKey, false);
          return;
        }
        releaseAttempt();
        window.heydiveConnect(Object.assign({}, cfg, { attempt: 1, muted: micMuted, resume: { count, until: until + RESUME_WINDOW_MS } }));
      };
      const retryResume = () => {
        if (!resume || ready || performance.now() >= resume.until) return false;
        releaseAttempt();
        const seq = connectSeq;
        setTimeout(() => {
          if (!isStale(seq)) window.heydiveConnect(Object.assign({}, cfg, { attempt: 1, muted: micMuted }));
        }, RESUME_RETRY_MS);
        return true;
      };

      const giveUpOnTransport = (reason) => {
        if (ready || isStale(mySeq)) return;
        if (attempt >= MAX_TRANSPORT_ATTEMPTS) {
          if (retryResume()) return;
          post("error", { message: "连接超时" });
          window.heydiveDisconnect(chosenBase, cfg.apiKey, false);
          return;
        }
        post("transport_retry", { attempt: attempt + 1, reason });
        releaseAttempt();
        window.heydiveConnect(Object.assign({}, cfg, { attempt: attempt + 1, muted: micMuted }));
      };

      const abortIfStale = async () => {
        if (!isStale(mySeq)) return false;
        cleanupLocalMedia(localPc, localDc, localCanvasStream, localMicStream);
        if (acquiredSid && chosenBase) {
          await hangupSession(chosenBase, acquiredSid, cfg.apiKey);
        }
        return true;
      };

      try {
        if (cfg && cfg.mode === "voice") {
          await connectVoiceMode(cfg, mySeq);
          return;
        }
        activeSessionMode.value = "screen";
        micMuted = !!cfg.muted;
        canvas.width = cfg.width || 1280;
        canvas.height = cfg.height || 800;
        ctx2d.fillStyle = "#111";
        ctx2d.fillRect(0, 0, canvas.width, canvas.height);
        startFrameFeed(mySeq);
        if (!canvas.captureStream) throw new Error("WebRTC media capture unavailable");
        // No frame rate here: a fixed capture tick discards whatever changed just before the screen
        // went still, and the peer keeps looking at an outdated picture.
        localCanvasStream = canvas.captureStream();
        canvasStream = localCanvasStream;

        const candidates = Array.from(new Set(
          [cfg.baseUrl].concat(Array.isArray(cfg.fallbackUrls) ? cfg.fallbackUrls : [])
            .filter(Boolean)
            .map(u => String(u).replace(/\\/+$/, ""))
        ));
        if (!candidates.length) throw new Error("未配置信令线路");

        let base = candidates[0];
        let iceServers = [];
        let iceDiscovered = false;
        post("status", { text: "连接中" });

        for (const cand of candidates) {
          if (await abortIfStale()) return;
          try {
            const iceResp = await fetchWithTimeout(cand + "/v1/skydive/ice-servers", {
              headers: { "Authorization": "Bearer " + cfg.apiKey }
            }, 3500);
            if (await abortIfStale()) return;

            if (iceResp.status === 401) { const e = new Error("API Key 无效 (401)"); e.fatal = true; throw e; }
            if (iceResp.status === 402) { const e = new Error("账户余额不足 (402)"); e.fatal = true; throw e; }
            if (iceResp.status === 403) {
              const errTxt = await iceResp.text().catch(() => "");
              const e = new Error(isQuotaErrorText(errTxt) ? "账户余额不足 (403 insufficient_user_quota)" : "权限被拒 (403)");
              e.fatal = true;
              throw e;
            }
            if (isRetryableStatus(iceResp.status)) {
              continue;
            }
            if (iceResp.status === 404) {
              base = cand;
              iceDiscovered = true;
              break;
            }
            if (iceResp.ok) {
              const iceJson = await iceResp.json().catch(() => ({}));
              if (await abortIfStale()) return;
              if (iceJson && iceJson.skydive_available === false) {
                const e = new Error("当前 API Key 所在分组不支持 HeyDive 实时桌面");
                e.fatal = true;
                throw e;
              }
              if (iceJson && Array.isArray(iceJson.ice_servers)) {
                iceServers = iceJson.ice_servers;
              }
              base = cand;
              iceDiscovered = true;
              break;
            }
          } catch (err) {
            if (err && err.fatal) throw err;
            continue;
          }
        }
        if (await abortIfStale()) return;
        if (!iceDiscovered) {
          throw new Error("所有信令线路均不可达");
        }
        chosenBase = base;
        activeBaseUrl = base;

        if (cfg.enableMic && navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
          post("status", { text: "准备中" });
          try {
            localMicStream = await Promise.race([
              navigator.mediaDevices.getUserMedia({ audio: true }),
              new Promise((_, rej) => setTimeout(() => rej(new Error("mic_timeout")), 2500))
            ]);
            if (await abortIfStale()) return;
            if (localMicStream) {
              const tracks = localMicStream.getAudioTracks();
              if (!tracks.length) {
                post("mic_status", { available: false, reason: "no_audio_track" });
              } else {
                tracks.forEach(t => {
                  t.enabled = !micMuted;
                  t.addEventListener("ended", () => {
                    if (!isStale(mySeq)) post("mic_status", { available: false, reason: "device_ended" });
                  });
                });
              }
              micStream = localMicStream;
            }
          } catch (micErr) {
            if (await abortIfStale()) return;
            post("mic_status", { available: false, reason: (micErr && micErr.message) || "mic_unavailable" });
          }
        } else {
          post("mic_status", { available: false, reason: cfg.enableMic ? "media_devices_unavailable" : "mic_permission_denied" });
        }

        localPc = new RTCPeerConnection({ iceServers });
        pc = localPc;
        localPc.ontrack = (e) => {
          if (isStale(mySeq)) return;
          if (e.track.kind === "audio") {
            const stream = e.streams[0] || new MediaStream([e.track]);
            const audioEl = document.getElementById("a");
            if (audioEl) {
              audioEl.srcObject = stream;
              try { audioEl.play && audioEl.play().catch(() => {}); } catch {}
            }
            attachMeterStream(stream, true);
            startAudioMeter();
          }
        };
        localPc.oniceconnectionstatechange = () => {
          if (isStale(mySeq)) return;
          const state = localPc.iceConnectionState;
          if (!ready && (state === "failed" || state === "closed")) { giveUpOnTransport("ice_" + state); return; }
          // Before the session is ready the timers below decide; the UI must not end the call.
          if (!ready && state === "disconnected") return;
          clearTimeout(iceLostTimer);
          if (state === "failed" || state === "closed") { resumeLive("ice_" + state); return; }
          if (recovering && state === "disconnected") return;
          if (state === "disconnected") iceLostTimer = setTimeout(() => resumeLive("ice_disconnected"), ICE_LOST_MS);
          post("ice", { state });
        };

        if (localMicStream && localMicStream.getAudioTracks().length) {
          attachMeterStream(localMicStream, false);
          startAudioMeter();
          localMicStream.getAudioTracks().forEach(t => localPc.addTrack(t, localMicStream));
        } else {
          localPc.addTransceiver("audio", { direction: "recvonly" });
        }
        localCanvasStream.getVideoTracks().forEach(t => {
          try { t.contentHint = "detail"; } catch {}
          const sender = localPc.addTrack(t, localCanvasStream);
          try {
            const params = sender.getParameters ? sender.getParameters() : null;
            if (params) {
              params.degradationPreference = "maintain-resolution";
              if (!params.encodings || !params.encodings.length) params.encodings = [{}];
              params.encodings[0].maxBitrate = 1800000;
              // Capture already runs at 15 fps. An encoder cap at the same rate would randomly discard
              // a frame that arrives a little early, including the last one before the screen settles.
              params.encodings[0].maxFramerate = 30;
              sender.setParameters(params).catch(() => {});
            }
          } catch {}
        });

        localDc = localPc.createDataChannel("oai-events", { negotiated: true, id: 0, ordered: true });
        dc = localDc;
        localDc.onopen = () => {
          if (isStale(mySeq)) return;
          startTime = performance.now();
          startMetrics();
          post("dc_open");
        };
        localDc.onmessage = (e) => {
          if (isStale(mySeq)) return;
          let ev;
          try { ev = JSON.parse(e.data); } catch { return; }
          if (ev.type === "session.created") {
            ready = true;
            resumeSession = resumeLive;
            post("ready");
          } else if (ev.type === "computer.commands") {
            const all = (ev.updates || []).filter(u => u && u.command_id);
            all.forEach(u => countMetric("op_" + (["begin", "delta", "ready", "cancelled"].includes(u.op) ? u.op : "other")));
            const cancelled = all.filter(u => u.op === "cancelled").map(u => u.command_id);
            const updates = all.filter(u => u.op === "ready" && !seen.has(u.command_id));
            if (!updates.length && !cancelled.length) return;
            updates.forEach(u => { seen.add(u.command_id); remember("assistant", "did " + describeCommand(u.command)); });
            cancelled.forEach(id => seen.add(id));
            post("commands", {
              updates,
              cancelled,
              vw: canvas.width,
              vh: canvas.height,
              elapsedUs: Math.round((performance.now() - startTime) * 1000)
            });
          } else if (ev.type === "audio_clear") {
            muteRemoteTail();
            post("barge_in");
          } else if (ev.type === "error") {
            const msg = (ev.error && ev.error.message) || ev.message || "Realtime protocol error";
            post("error", { message: msg });
            window.heydiveDisconnect(chosenBase, cfg.apiKey, false);
          }
        };

        const offer = await localPc.createOffer();
        if (await abortIfStale()) return;
        await localPc.setLocalDescription(offer);
        if (await abortIfStale()) return;
        post("status", { text: "握手中" });
        await waitIce(localPc, 600);
        if (await abortIfStale()) return;

        const voiceName = String((cfg && cfg.voice) || "marin").trim().toLowerCase() || "marin";
        const bodyStr = JSON.stringify({
          session: {
            type: "skydive",
            computer: {
              platform: "macos",
              command_extensions: ["hangup"],
              drawing: { supported: ["ink", "box", "fill", "line", "arc", "polyline", "annotations.clear"] },
              reasoning_effort: cfg.effort || "low",
              timing: { sleep_mode: "relative", client_monotonic: true, client_action_freshness: true }
            },
            context: `You are HeyDive controlling a macOS desktop (${canvas.width}x${canvas.height}). Keep screen text1 callouts concise (short 1-line labels under 16 words) and clear or replace annotations between steps. Respond in Chinese when the user speaks or types Chinese.${resume ? resumeContext() : ""}`
          },
          transport: { type: "webrtc", dcid: 0, sdp: localPc.localDescription.sdp }
        });

        const sigOrder = [base].concat(candidates.filter(c => c !== base));
        let resp = null, txt = "", lastErr = "所有信令线路均不可达";
        for (const cand of sigOrder) {
          if (await abortIfStale()) return;
          try {
            let r = await fetchWithTimeout(cand + "/v1/skydive/sessions", {
              method: "POST",
              headers: {
                "X-Heyroute-Media-Paths": "1",
                "Content-Type": "application/json",
                "Authorization": "Bearer " + cfg.apiKey,
                "X-Heyroute-Realtime-Voice": voiceName
              },
              body: bodyStr
            }, 12000);
            if (r.status === 404) {
              r = await fetchWithTimeout(cand + "/v1/realtime/sd", {
                method: "POST",
                headers: {
                  "Content-Type": "application/json",
                  "Authorization": "Bearer " + cfg.apiKey,
                  "X-Heyroute-Realtime-Voice": voiceName
                },
                body: bodyStr
              }, 12000);
            }
            if (r.ok) {
              chosenBase = cand;
              const hdrSid = r.headers.get("x-heyroute-skydive-session-id") || "";
              if (hdrSid) acquiredSid = hdrSid;
            }
            if (await abortIfStale()) return;

            const bodyTxt = await r.text();
            if (r.ok) {
              try {
                const parsed = JSON.parse(bodyTxt);
                const parsedSid = (parsed && parsed.heyroute && parsed.heyroute.session_id) || "";
                if (parsedSid) acquiredSid = parsedSid;
              } catch {}
            }
            if (await abortIfStale()) return;

            if (r.status === 401) { const e = new Error("API Key 无效 (401)"); e.fatal = true; throw e; }
            if (r.status === 402) { const e = new Error("账户余额不足 (402)"); e.fatal = true; throw e; }
            if (r.status === 403) {
              const e = new Error(isQuotaErrorText(bodyTxt) ? "账户余额不足 (403 insufficient_user_quota)" : "权限被拒 (403)");
              e.fatal = true;
              throw e;
            }
            if (isRetryableStatus(r.status)) {
              lastErr = "网关错误 HTTP " + r.status;
              continue;
            }
            if (!r.ok) {
              const e = new Error("HTTP " + r.status + ": " + bodyTxt.slice(0, 200));
              e.fatal = true;
              throw e;
            }
            resp = r;
            txt = bodyTxt;
            chosenBase = cand;
            activeBaseUrl = cand;
            break;
          } catch (err) {
            if (err && err.fatal) throw err;
            lastErr = (err && err.message) || String(err);
            continue;
          }
        }
        if (!resp) throw new Error(lastErr);

        const data = JSON.parse(txt);
        const ans = data && data.transport && data.transport.sdp;
        if (!ans) throw new Error("Missing transport.sdp");

        acquiredSid = (data.heyroute && data.heyroute.session_id) || resp.headers.get("x-heyroute-skydive-session-id") || "";
        const hbSec = (data.heyroute && data.heyroute.heartbeat_interval_sec)
          || parseInt(resp.headers.get("x-heyroute-skydive-heartbeat-sec") || "10", 10)
          || 10;
        const initBilledSec = (data.heyroute && data.heyroute.initial_billed_sec) || hbSec;

        if (await abortIfStale()) return;
        let answerSdp = ans;
        // With TURN servers WebRTC must see the real addresses.
        if (!iceServers.length) {
          try {
            const local = await window.webkit.messageHandlers.heydivePaths.postMessage({
              answer: ans, offer: localPc.localDescription.sdp, paths: (data.heyroute && data.heyroute.media_paths) || []
            });
            if (local) { localPc.heydivePathsId = local.id; answerSdp = local.sdp; }
          } catch {}
          if (await abortIfStale()) return;
        }
        await localPc.setRemoteDescription({ type: "answer", sdp: withStartBitrate(answerSdp) });
        if (await abortIfStale()) return;
        setTimeout(() => {
          if (!["connected", "completed"].includes(localPc.iceConnectionState)) giveUpOnTransport("ice_timeout");
        }, ICE_CONNECT_TIMEOUT_MS);
        setTimeout(() => giveUpOnTransport("ready_timeout"),
          attempt < MAX_TRANSPORT_ATTEMPTS ? READY_TIMEOUT_MS : FINAL_READY_TIMEOUT_MS);

        activeSessionId = acquiredSid;
        lastTotalBilledSec = initBilledSec;
        post("session_meta", { sessionId: activeSessionId, heartbeatSec: hbSec, initialBilledSec: initBilledSec });

        if (activeSessionId) {
          const mySid = activeSessionId;
          const myBase = chosenBase;
          hbTimer = setInterval(async () => {
            if (isStale(mySeq)) return;
            try {
              const r = await fetchWithTimeout(myBase + "/v1/skydive/sessions/" + mySid + "/heartbeat", {
                method: "POST",
                headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
                body: "{}"
              }, 8000);
              if (isStale(mySeq)) return;
              if (r.ok) {
                hbFailCount = 0;
                const j = await r.json().catch(() => ({}));
                const total = (j && j.total_billed_seconds) || lastTotalBilledSec;
                const observedDelta = (j && j.billed_delta_seconds) || Math.max(0, total - lastTotalBilledSec);
                lastTotalBilledSec = total;
                post("heartbeat", { sessionId: mySid, deltaSec: observedDelta, totalBilledSec: total, statusCode: r.status });
                return;
              }
              post("heartbeat", { sessionId: mySid, deltaSec: 0, totalBilledSec: lastTotalBilledSec, statusCode: r.status });
              if (r.status === 401) {
                post("error", { message: "API Key 无效 (401)" });
                window.heydiveDisconnect(myBase, cfg.apiKey, true);
              } else if (r.status === 402) {
                post("error", { message: "余额不足，会话已结束 (402)" });
                window.heydiveDisconnect(myBase, cfg.apiKey, true);
              } else if (r.status === 403) {
                const bodyTxt = await r.text().catch(() => "");
                if (isStale(mySeq)) return;
                const msg = isQuotaErrorText(bodyTxt) ? "余额不足，会话已结束 (403)" : "权限受限，会话已结束 (403)";
                post("error", { message: msg });
                window.heydiveDisconnect(myBase, cfg.apiKey, true);
              } else if (r.status === 404) {
                post("error", { message: "会话已结束 (404)" });
                window.heydiveDisconnect(myBase, cfg.apiKey, true);
              } else if (r.status === 429 || r.status >= 500) {
                hbFailCount++;
                if (hbFailCount >= 3) {
                  post("error", { message: "心跳连续失败，会话已结束" });
                  window.heydiveDisconnect(myBase, cfg.apiKey, false);
                }
              }
            } catch {
              if (isStale(mySeq)) return;
              hbFailCount++;
              post("heartbeat", { sessionId: mySid, deltaSec: 0, totalBilledSec: lastTotalBilledSec, statusCode: 0 });
              if (hbFailCount >= 3) {
                post("error", { message: "心跳网络连续失败，会话已结束" });
                window.heydiveDisconnect(myBase, cfg.apiKey, false);
              }
            }
          }, hbSec * 1000 + 250);
        }
      } catch (e) {
        if (await abortIfStale()) return;
        if (!(e && e.fatal) && retryResume()) return;
        post("error", { message: (e && e.message) || String(e) });
        window.heydiveDisconnect(chosenBase, cfg.apiKey, false);
      }
    };
    </script>
    </body></html>
    """
}
