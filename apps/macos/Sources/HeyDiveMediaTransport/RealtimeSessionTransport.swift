import Foundation
import Network
import WebKit

public enum RealtimeTransportEvent {
    case status(String)
    case iceStateChanged(String)
    case dataChannelOpen
    case micStatus(available: Bool, reason: String)
    case notice(String)
    case dcSendError(op: String, message: String)
    case sessionCreated(sessionId: String, heartbeatSec: Int, initialBilledSec: Int)
    case heartbeat(sessionId: String, deltaSec: Int, totalBilledSec: Int, statusCode: Int)
    case ready
    case audioLevel(Float)
    case transcript(role: String, text: String, isFinal: Bool)
    case voicePreviewState(voice: String, playing: Bool)
    case disconnected(sessionId: String, totalBilledSec: Int)
    case error(String)
    case commands(updates: [[String: Any]], videoWidth: CGFloat, videoHeight: CGFloat, elapsedUs: Int64)
}

public final class LoopbackFrameServer {
    private var listener: NWListener?
    private let capturer: NativeScreenCapturer
    private let htmlData: Data
    public private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.loopback", qos: .userInteractive)

    public init(capturer: NativeScreenCapturer, html: String = RealtimeWebRTCBridge.engineHTML) {
        self.capturer = capturer
        self.htmlData = Data(html.utf8)
    }

    public func start(onReady: @escaping (UInt16) -> Void) {
        guard let nw = try? NWListener(using: .tcp, on: .any) else { return }
        nw.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let p = nw.port?.rawValue, let self = self, self.port == 0 {
                self.port = p
                DispatchQueue.main.async { onReady(p) }
            }
        }
        nw.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        nw.start(queue: queue)
        self.listener = nw
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self = self, let data = data,
                  let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = req.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let path = firstLine.split(separator: " ").dropFirst().first ?? "/"

            if path.hasPrefix("/frame") {
                var sinceSeq: UInt64 = 0
                if let qRange = path.range(of: "since=") {
                    let tail = path[qRange.upperBound...]
                    let numStr = tail.prefix(while: { $0.isNumber })
                    sinceSeq = UInt64(numStr) ?? 0
                }
                let (maybeJpg, seq) = self.capturer.latestFrameIfNewer(than: sinceSeq)
                if seq == 0 {
                    let hdr = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
                } else if let jpg = maybeJpg {
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpg.count)\r\nX-Frame-Width: \(self.capturer.captureWidth)\r\nX-Frame-Height: \(self.capturer.captureHeight)\r\nX-Frame-Seq: \(seq)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    var resp = Data(hdr.utf8)
                    resp.append(jpg)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                } else {
                    let hdr = "HTTP/1.1 304 Not Modified\r\nContent-Length: 0\r\nX-Frame-Seq: \(seq)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            } else {
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(self.htmlData.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                var resp = Data(hdr.utf8)
                resp.append(self.htmlData)
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }
}

public final class RealtimeWebRTCBridge: NSObject, WKScriptMessageHandler, WKUIDelegate {
    public private(set) var webView: WKWebView!
    public private(set) var isEngineReady = false
    public var onEvent: ((RealtimeTransportEvent) -> Void)?
    private var loopback: LoopbackFrameServer!

    public init(capturer: NativeScreenCapturer) {
        super.init()
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "heydive")
        cfg.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 2, height: 2), configuration: cfg)
        webView.uiDelegate = self
        webView.alphaValue = 0.01

        loopback = LoopbackFrameServer(capturer: capturer)
        loopback.start { [weak self] port in
            self?.webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
            self?.isEngineReady = true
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

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let kind = body["kind"] as? String else { return }
        switch kind {
        case "status":
            onEvent?(.status((body["text"] as? String) ?? ""))
        case "ice":
            onEvent?(.iceStateChanged((body["state"] as? String) ?? ""))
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
            onEvent?(.commands(updates: updates, videoWidth: vw, videoHeight: vh, elapsedUs: baseUs))
        default:
            break
        }
    }

    public static let engineHTML = """
    <!doctype html><html><body>
    <canvas id="c" width="1440" height="900"></canvas>
    <audio id="a" autoplay></audio>
    <audio id="previewAudio"></audio>
    <script>
    const MAX_DC_BYTES = 64 * 1024;
    const MAX_USER_TEXT_BYTES = 8 * 1024;
    const textEncoder = (typeof TextEncoder !== "undefined") ? new TextEncoder() : null;
    let pc = null, dc = null, canvasStream = null, micStream = null, startTime = 0, hbTimer = null, pumpTimer = null;
    let activeSessionId = "", activeBaseUrl = "", lastTotalBilledSec = 0, micMuted = false, pumpBusy = false, lastFrameSeq = 0;
    let connectSeq = 0, hbFailCount = 0;
    let meterTimer = null, meterCtx = null, meterMicAnalyser = null, meterRemoteAnalyser = null, meterMicSrc = null, meterRemoteSrc = null;
    let meterFallbackPeak = 0, transcriptUserBuf = "", transcriptAsstBuf = "";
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

    function resetTranscriptBuffers() {
      transcriptUserBuf = "";
      transcriptAsstBuf = "";
    }

    function handleTranscriptMessage(msg) {
      if (!msg || !msg.type) return;
      const t = msg.type;
      if (t === "turn.created") {
        const role = String((msg.turn && msg.turn.role) || msg.role || "").toLowerCase();
        if (role === "user") transcriptUserBuf = "";
        else if (role === "assistant") transcriptAsstBuf = "";
      } else if (t === "input_transcript.added" || t === "conversation.input_transcript.delta" || t === "conversation.item.input_audio_transcription.delta") {
        const delta = (msg.item && msg.item.text) || msg.delta || msg.text || "";
        if (delta) {
          transcriptUserBuf += delta;
          post("transcript", { role: "user", text: transcriptUserBuf, isFinal: false });
        }
      } else if (t === "conversation.item.input_audio_transcription.completed") {
        const full = msg.transcript || transcriptUserBuf;
        if (full) post("transcript", { role: "user", text: full, isFinal: true });
        transcriptUserBuf = "";
      } else if (t === "output_transcript.added" || t === "response.audio_transcript.delta" || t === "response.output_audio_transcript.delta") {
        const delta = (msg.item && msg.item.text) || msg.delta || msg.text || "";
        if (delta) {
          transcriptAsstBuf += delta;
          post("transcript", { role: "assistant", text: transcriptAsstBuf, isFinal: false });
        }
      } else if (t === "response.audio_transcript.done" || t === "response.output_audio_transcript.done") {
        const full = msg.transcript || transcriptAsstBuf;
        if (full) post("transcript", { role: "assistant", text: full, isFinal: true });
        transcriptAsstBuf = "";
      } else if (t === "turn.done") {
        const role = String((msg.turn && msg.turn.role) || msg.role || "").toLowerCase();
        const full = (msg.turn && msg.turn.transcript) || msg.transcript || "";
        if (role === "user") {
          const text = full || transcriptUserBuf;
          if (text) post("transcript", { role: "user", text, isFinal: true });
          transcriptUserBuf = "";
        } else if (role === "assistant") {
          const text = full || transcriptAsstBuf;
          if (text) post("transcript", { role: "assistant", text, isFinal: true });
          transcriptAsstBuf = "";
        }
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

    async function pumpFrameOnce() {
      if (pumpBusy) return;
      pumpBusy = true;
      try {
        const r = await fetch("/frame.jpg?since=" + lastFrameSeq, { cache: "no-store" });
        if (r.status === 200) {
          const seq = parseInt(r.headers.get("x-frame-seq") || "0", 10);
          if (seq > 0) lastFrameSeq = seq;
          const w = parseInt(r.headers.get("x-frame-width") || "0", 10);
          const h = parseInt(r.headers.get("x-frame-height") || "0", 10);
          if (w > 0 && h > 0 && (canvas.width !== w || canvas.height !== h)) {
            canvas.width = w;
            canvas.height = h;
          }
          const bmp = await createImageBitmap(await r.blob());
          ctx2d.drawImage(bmp, 0, 0, canvas.width, canvas.height);
          bmp.close();
        }
      } catch {}
      pumpBusy = false;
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
    const VOICE_RING_CAP = VOICE_RATE * 10;
    const VOICE_PREBUF_SAMPLES = 2400; // 100ms 低延迟起播缓冲
    const VOICE_MAX_LATENCY_SAMPLES = 8640; // 360ms 最大水位追赶上限
    const VOICE_TRIM_TARGET_SAMPLES = 3600; // 裁剪回 150ms
    const VOICE_FADE_SAMPLES = 64;

    // 兜底 ScriptProcessor 使用的同构环形缓冲状态
    let fbRing = new Float32Array(VOICE_RING_CAP);
    let fbWrite = 0, fbRead = 0, fbCount = 0;
    let fbPrebuf = true, fbFlushed = false, fbReadFrac = 0;
    let fbFadeIn = 0, fbFadeOutLeft = 0, fbLastSample = 0;

    function resetFallbackRing() {
      fbWrite = 0;
      fbRead = 0;
      fbCount = 0;
      fbPrebuf = true;
      fbFlushed = false;
      fbReadFrac = 0;
      fbFadeIn = 0;
      fbFadeOutLeft = 0;
      fbLastSample = 0;
    }

    function fbPushSamples(samples) {
      for (let i = 0; i < samples.length; i++) {
        if (fbCount >= VOICE_RING_CAP) {
          fbRead = (fbRead + 1) % VOICE_RING_CAP;
          fbCount--;
        }
        fbRing[fbWrite] = samples[i];
        fbWrite = (fbWrite + 1) % VOICE_RING_CAP;
        fbCount++;
      }
      if (fbCount > VOICE_MAX_LATENCY_SAMPLES) {
        const drop = fbCount - VOICE_TRIM_TARGET_SAMPLES;
        fbRead = (fbRead + drop) % VOICE_RING_CAP;
        fbCount -= drop;
        fbFadeIn = 0;
      }
    }

    function fbPullOutput(out, outRate) {
      const step = VOICE_RATE / outRate;
      for (let i = 0; i < out.length; i++) {
        if (fbFadeOutLeft > 0) {
          const g = fbFadeOutLeft / VOICE_FADE_SAMPLES;
          out[i] = fbLastSample * g;
          fbFadeOutLeft--;
          continue;
        }
        if (fbPrebuf) {
          if (fbCount >= VOICE_PREBUF_SAMPLES || (fbFlushed && fbCount > 0)) {
            fbPrebuf = false;
            fbFadeIn = 0;
          } else {
            out[i] = 0;
            continue;
          }
        }
        if (fbCount <= 0) {
          if (!fbFlushed && Math.abs(fbLastSample) > 1e-5) {
            fbFadeOutLeft = VOICE_FADE_SAMPLES;
          }
          fbPrebuf = true;
          fbFlushed = false;
          fbReadFrac = 0;
          out[i] = 0;
          continue;
        }
        const s0 = fbRing[fbRead];
        const nextIdx = fbCount > 1 ? (fbRead + 1) % VOICE_RING_CAP : fbRead;
        const s1 = fbRing[nextIdx];
        let val = s0 + (s1 - s0) * fbReadFrac;
        if (fbFadeIn < VOICE_FADE_SAMPLES) {
          val *= fbFadeIn / VOICE_FADE_SAMPLES;
          fbFadeIn++;
        }
        fbLastSample = val;
        out[i] = val;
        fbReadFrac += step;
        const adv = Math.floor(fbReadFrac);
        if (adv > 0) {
          fbReadFrac -= adv;
          const actual = Math.min(adv, fbCount);
          fbRead = (fbRead + actual) % VOICE_RING_CAP;
          fbCount -= actual;
        }
      }
    }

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
      if (voiceWorkletNode) {
        voiceWorkletNode.port.postMessage({ kind: "push", samples }, [samples.buffer]);
      } else {
        fbPushSamples(samples);
      }
    }

    function flushVoicePlayback() {
      if (voiceWorkletNode) {
        try { voiceWorkletNode.port.postMessage({ kind: "flush" }); } catch {}
      } else {
        fbFlushed = true;
      }
    }

    function clearVoicePlayback() {
      if (voiceWorkletNode) {
        try { voiceWorkletNode.port.postMessage({ kind: "clear" }); } catch {}
      }
      if (fbCount > 0) {
        fbFadeOutLeft = VOICE_FADE_SAMPLES;
      }
      fbWrite = 0;
      fbRead = 0;
      fbCount = 0;
      fbPrebuf = true;
      fbFlushed = false;
      fbReadFrac = 0;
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
      resetTranscriptBuffers();
      try { clearVoicePlayback(); } catch {}
      try { resetFallbackRing(); } catch {}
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

          playEarcon("ready");
          post("session_meta", { sessionId: activeSessionId, heartbeatSec: 10, initialBilledSec: 10 });
          post("ice", { state: localPc.iceConnectionState });
          post("dc_open");
          post("ready");
          return true;
        } catch {
          try { sbWs && sbWs.close(); } catch {}
          if (callId) hangupVoiceCall(cand, callId, cfg.apiKey);
          try { localPc && localPc.close(); } catch {}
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
      let openedWs = null, chosenBase = "", lastErr = "所有语音线路均不可达";
      const subprotocols = ["realtime", "openai-insecure-api-key." + cfg.apiKey, "openai-beta.realtime-v1"];
      const voiceName = String(cfg.voice || "marin").trim().toLowerCase() || "marin";
      for (const cand of sigOrder) {
        if (isStale(mySeq)) return;
        try {
          const wsUrl = toWsBase(cand) + "/v1/realtime?model=gpt-realtime&voice=" + encodeURIComponent(voiceName);
          const ws = new WebSocket(wsUrl, subprotocols);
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
      resetFallbackRing();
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
          const workletCode = `
            class HeyDiveVoiceDuplexProcessor extends AudioWorkletProcessor {
              constructor() {
                super();
                this.inRate = sampleRate;
                this.ratio = this.inRate / 24000;
                this.step = 24000 / this.inRate;
                this.frac = 0;
                this.micAcc = [];
                this.cap = 24000 * 10;
                this.ring = new Float32Array(this.cap);
                this.wIdx = 0;
                this.rIdx = 0;
                this.count = 0;
                this.prebufSamples = 2400;
                this.maxLatency = 8640;
                this.trimTarget = 3600;
                this.fadeLen = 64;
                this.prebuf = true;
                this.flushed = false;
                this.rFrac = 0;
                this.fadeIn = 0;
                this.fadeOutLeft = 0;
                this.lastSample = 0;
                this.port.onmessage = (ev) => {
                  const m = ev.data;
                  if (!m) return;
                  if (m.kind === "push" && m.samples) {
                    const s = m.samples;
                    for (let i = 0; i < s.length; i++) {
                      if (this.count >= this.cap) {
                        this.rIdx = (this.rIdx + 1) % this.cap;
                        this.count--;
                      }
                      this.ring[this.wIdx] = s[i];
                      this.wIdx = (this.wIdx + 1) % this.cap;
                      this.count++;
                    }
                    if (this.count > this.maxLatency) {
                      const drop = this.count - this.trimTarget;
                      this.rIdx = (this.rIdx + drop) % this.cap;
                      this.count -= drop;
                      this.fadeIn = 0;
                    }
                  } else if (m.kind === "flush") {
                    this.flushed = true;
                  } else if (m.kind === "clear") {
                    if (this.count > 0) this.fadeOutLeft = this.fadeLen;
                    this.wIdx = 0;
                    this.rIdx = 0;
                    this.count = 0;
                    this.prebuf = true;
                    this.flushed = false;
                    this.rFrac = 0;
                  }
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
                  for (let i = 0; i < outCh.length; i++) {
                    if (this.fadeOutLeft > 0) {
                      outCh[i] = this.lastSample * (this.fadeOutLeft / this.fadeLen);
                      this.fadeOutLeft--;
                      continue;
                    }
                    if (this.prebuf) {
                      if (this.count >= this.prebufSamples || (this.flushed && this.count > 0)) {
                        this.prebuf = false;
                        this.fadeIn = 0;
                      } else {
                        outCh[i] = 0;
                        continue;
                      }
                    }
                    if (this.count <= 0) {
                      if (!this.flushed) {
                        if (Math.abs(this.lastSample) > 1e-5) this.fadeOutLeft = this.fadeLen;
                        this.port.postMessage({ kind: "underrun" });
                      }
                      this.prebuf = true;
                      this.flushed = false;
                      this.rFrac = 0;
                      outCh[i] = 0;
                      continue;
                    }
                    const s0 = this.ring[this.rIdx];
                    const nextIdx = this.count > 1 ? (this.rIdx + 1) % this.cap : this.rIdx;
                    const s1 = this.ring[nextIdx];
                    let val = s0 + (s1 - s0) * this.rFrac;
                    if (this.fadeIn < this.fadeLen) {
                      val *= this.fadeIn / this.fadeLen;
                      this.fadeIn++;
                    }
                    this.lastSample = val;
                    outCh[i] = val;
                    this.rFrac += this.step;
                    const adv = Math.floor(this.rFrac);
                    if (adv > 0) {
                      this.rFrac -= adv;
                      const actual = Math.min(adv, this.count);
                      this.rIdx = (this.rIdx + actual) % this.cap;
                      this.count -= actual;
                    }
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
            if (m.kind === "mic" && m.samples) {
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
          fbPullOutput(out, voiceAudioCtx.sampleRate);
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
          playEarcon("ready");
          post("session_meta", { sessionId: activeSessionId, heartbeatSec: 10, initialBilledSec: 10 });
          post("dc_open");
          post("ready");
        } else if (msg.type === "response.audio.delta" || msg.type === "response.output_audio.delta") {
          meterFallbackPeak = Math.max(meterFallbackPeak, 0.52);
          startAudioMeter();
          playPCM16Base64(msg.delta || msg.audio);
        } else if (msg.type === "response.audio.done" || msg.type === "response.output_audio.done") {
          flushVoicePlayback();
        } else if (msg.type === "input_audio_buffer.speech_started") {
          clearVoicePlayback();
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
    }

    window.heydiveDisconnect = async function(baseUrl, apiKey, skipHangup = false) {
      const disconnectSeq = ++connectSeq;
      if (pumpTimer) { clearInterval(pumpTimer); pumpTimer = null; }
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
      // Immediately push the freshest desktop frame after executing UI actions so AI stays aligned.
      pumpFrameOnce();
      setTimeout(pumpFrameOnce, 55);
    };

    window.heydiveConnect = async function(cfg) {
      try { window.heydiveStopVoicePreview && window.heydiveStopVoicePreview(); } catch {}
      const mySeq = ++connectSeq;
      let localPc = null, localDc = null, localCanvasStream = null, localMicStream = null;
      let acquiredSid = "", chosenBase = "";
      hbFailCount = 0;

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
        lastFrameSeq = 0;
        canvas.width = cfg.width || 1280;
        canvas.height = cfg.height || 800;
        ctx2d.fillStyle = "#111";
        ctx2d.fillRect(0, 0, canvas.width, canvas.height);
        await pumpFrameOnce();
        if (await abortIfStale()) return;

        pumpTimer = setInterval(pumpFrameOnce, 50);
        if (!canvas.captureStream) throw new Error("WebRTC media capture unavailable");
        localCanvasStream = canvas.captureStream(15);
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
          post("ice", { state: localPc.iceConnectionState });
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
              params.encodings[0].maxFramerate = 15;
              sender.setParameters(params).catch(() => {});
            }
          } catch {}
        });

        localDc = localPc.createDataChannel("oai-events", { negotiated: true, id: 0, ordered: true });
        dc = localDc;
        localDc.onopen = () => {
          if (isStale(mySeq)) return;
          startTime = performance.now();
          post("dc_open");
        };
        localDc.onmessage = (e) => {
          if (isStale(mySeq)) return;
          let ev;
          try { ev = JSON.parse(e.data); } catch { return; }
          if (ev.type === "session.created") {
            post("ready");
          } else if (ev.type === "computer.commands") {
            const updates = (ev.updates || []).filter(u => u && u.op === "ready" && u.command_id && !seen.has(u.command_id));
            if (!updates.length) return;
            updates.forEach(u => seen.add(u.command_id));
            post("commands", {
              updates,
              vw: canvas.width,
              vh: canvas.height,
              elapsedUs: Math.round((performance.now() - startTime) * 1000)
            });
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
            context: `You are HeyDive controlling a macOS desktop (${canvas.width}x${canvas.height}). Keep screen text1 callouts concise (short 1-line labels under 16 words) and clear or replace annotations between steps. Respond in Chinese when the user speaks or types Chinese.`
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
        await localPc.setRemoteDescription({ type: "answer", sdp: ans });
        if (await abortIfStale()) return;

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
        post("error", { message: (e && e.message) || String(e) });
        window.heydiveDisconnect(chosenBase, cfg.apiKey, false);
      }
    };
    </script>
    </body></html>
    """
}
