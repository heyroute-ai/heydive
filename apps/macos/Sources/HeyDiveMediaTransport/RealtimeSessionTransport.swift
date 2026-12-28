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
                let jpg = self.capturer.currentFrameJPEG()
                if jpg.isEmpty {
                    let hdr = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
                } else {
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpg.count)\r\nX-Frame-Width: \(self.capturer.captureWidth)\r\nX-Frame-Height: \(self.capturer.captureHeight)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                    var resp = Data(hdr.utf8)
                    resp.append(jpg)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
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

    public func connect(baseUrl: String, fallbackUrls: [String] = [], apiKey: String, enableMic: Bool, muted: Bool, effort: String = "low", width: Int, height: Int, mode: String = "screen") {
        let cfg: [String: Any] = [
            "baseUrl": baseUrl,
            "fallbackUrls": fallbackUrls,
            "apiKey": apiKey,
            "enableMic": enableMic,
            "muted": muted,
            "effort": effort,
            "width": width,
            "height": height,
            "mode": mode
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let jsonStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveConnect(\(jsonStr))", completionHandler: nil)
        }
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
    <script>
    const MAX_DC_BYTES = 64 * 1024;
    const MAX_USER_TEXT_BYTES = 8 * 1024;
    const textEncoder = (typeof TextEncoder !== "undefined") ? new TextEncoder() : null;
    let pc = null, dc = null, canvasStream = null, micStream = null, startTime = 0, hbTimer = null, pumpTimer = null;
    let activeSessionId = "", activeBaseUrl = "", lastTotalBilledSec = 0, micMuted = false, pumpBusy = false;
    let connectSeq = 0, hbFailCount = 0;
    const seen = new Set();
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
        const r = await fetch("/frame.jpg?t=" + Date.now(), { cache: "no-store" });
        if (r.status === 200) {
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

    async function waitIce(peer, ms = 2500) {
      if (peer.iceGatheringState === "complete") return;
      await new Promise(res => {
        const t = setTimeout(res, ms);
        peer.addEventListener("icegatheringstatechange", () => {
          if (peer.iceGatheringState === "complete") { clearTimeout(t); res(); }
        });
      });
    }

    let activeSessionMode = { value: "screen" };
    let voiceWs = null, voiceAudioCtx = null, voiceProcNode = null, voiceSourceNode = null, voiceNextPlayTime = 0;
    const voiceActiveSources = new Set();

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

    function playPCM16Base64(b64) {
      if (!b64 || !voiceAudioCtx) return;
      const bin = atob(b64);
      const len = Math.floor(bin.length / 2);
      if (len <= 0) return;
      const out = new Float32Array(len);
      for (let i = 0; i < len; i++) {
        let v = (bin.charCodeAt(i * 2 + 1) << 8) | bin.charCodeAt(i * 2);
        if (v >= 0x8000) v -= 0x10000;
        out[i] = v / 32768;
      }
      const buf = voiceAudioCtx.createBuffer(1, len, 24000);
      buf.getChannelData(0).set(out);
      const src = voiceAudioCtx.createBufferSource();
      src.buffer = buf;
      src.connect(voiceAudioCtx.destination);
      const startAt = Math.max(voiceAudioCtx.currentTime + 0.02, voiceNextPlayTime);
      src.start(startAt);
      voiceNextPlayTime = startAt + buf.duration;
      voiceActiveSources.add(src);
      src.onended = () => voiceActiveSources.delete(src);
    }

    function clearVoicePlayback() {
      voiceActiveSources.forEach(src => { try { src.stop(); } catch {} });
      voiceActiveSources.clear();
      voiceNextPlayTime = voiceAudioCtx ? voiceAudioCtx.currentTime : 0;
    }

    function cleanupVoiceMode() {
      clearVoicePlayback();
      if (voiceProcNode) { try { voiceProcNode.disconnect(); } catch {} voiceProcNode.onaudioprocess = null; voiceProcNode = null; }
      if (voiceSourceNode) { try { voiceSourceNode.disconnect(); } catch {} voiceSourceNode = null; }
      if (voiceWs) { try { voiceWs.close(); } catch {} voiceWs = null; }
      if (voiceAudioCtx) { try { voiceAudioCtx.close(); } catch {} voiceAudioCtx = null; }
    }

    function toWsBase(ep) {
      return String(ep || "").replace(/\\/+$/, "").replace(/^https:\\/\\//i, "wss://").replace(/^http:\\/\\//i, "ws://");
    }

    async function connectVoiceMode(cfg, mySeq) {
      activeSessionMode.value = "voice";
      micMuted = !!cfg.muted;
      const sigOrder = [];
      for (const ep of [cfg.baseUrl, ...(cfg.fallbackUrls || [])]) {
        const clean = String(ep || "").replace(/\\/+$/, "");
        if (clean && !sigOrder.includes(clean)) sigOrder.push(clean);
      }
      let openedWs = null, chosenBase = "", lastErr = "所有语音线路均不可达";
      const subprotocols = ["realtime", "openai-insecure-api-key." + cfg.apiKey, "openai-beta.realtime-v1"];
      for (const cand of sigOrder) {
        if (isStale(mySeq)) return;
        try {
          const wsUrl = toWsBase(cand) + "/v1/realtime?model=gpt-realtime";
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
      voiceAudioCtx = new AudioCtx({ sampleRate: 24000 });
      if (voiceAudioCtx.state === "suspended") { try { await voiceAudioCtx.resume(); } catch {} }
      if (cfg.enableMic && navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
        try {
          micStream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
          micStream.getAudioTracks().forEach(t => { t.enabled = !micMuted; });
          voiceSourceNode = voiceAudioCtx.createMediaStreamSource(micStream);
          voiceProcNode = voiceAudioCtx.createScriptProcessor(2048, 1, 1);
          voiceProcNode.onaudioprocess = ev => {
            if (!voiceWs || voiceWs.readyState !== WebSocket.OPEN || micMuted) return;
            const raw = ev.inputBuffer.getChannelData(0);
            const ratio = voiceAudioCtx.sampleRate / 24000;
            const out = ratio === 1 ? raw : (() => {
              const n = Math.max(1, Math.floor(raw.length / ratio));
              const dst = new Float32Array(n);
              for (let i = 0; i < n; i++) dst[i] = raw[Math.min(raw.length - 1, Math.floor(i * ratio))];
              return dst;
            })();
            voiceWs.send(JSON.stringify({ type: "input_audio_buffer.append", audio: float32ToPCM16Base64(out) }));
          };
          voiceSourceNode.connect(voiceProcNode);
          voiceProcNode.connect(voiceAudioCtx.destination);
          post("mic_status", { available: true, reason: "ok" });
        } catch {
          post("mic_status", { available: false, reason: "denied" });
        }
      }

      openedWs.onmessage = ev => {
        if (isStale(mySeq)) return;
        let msg = null;
        try { msg = JSON.parse(ev.data); } catch { return; }
        if (!msg || !msg.type) return;
        if (msg.type === "session.created") {
          activeSessionId = (msg.session && msg.session.id) || "";
          post("session_meta", { sessionId: activeSessionId, heartbeatSec: 10, initialBilledSec: 10 });
          post("dc_open");
          post("ready");
        } else if (msg.type === "response.audio.delta" || msg.type === "response.output_audio.delta") {
          playPCM16Base64(msg.delta || msg.audio);
        } else if (msg.type === "input_audio_buffer.speech_started") {
          clearVoicePlayback();
        } else if (msg.type === "error") {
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
        session: { input_audio_format: "pcm16", output_audio_format: "pcm16" }
      }));
    }

    window.heydiveDisconnect = async function(baseUrl, apiKey, skipHangup = false) {
      connectSeq++;
      if (pumpTimer) { clearInterval(pumpTimer); pumpTimer = null; }
      if (hbTimer) { clearInterval(hbTimer); hbTimer = null; }
      hbFailCount = 0;
      const wasVoice = activeSessionMode.value === "voice";
      cleanupVoiceMode();
      const sid = activeSessionId;
      const hangupBase = (activeBaseUrl || baseUrl || "").replace(/\\/+$/, "");
      let finalTotal = lastTotalBilledSec;
      activeSessionId = "";
      activeBaseUrl = "";
      lastTotalBilledSec = 0;
      activeSessionMode.value = "screen";
      const oldPc = pc, oldDc = dc, oldCanvas = canvasStream, oldMic = micStream;
      pc = dc = canvasStream = micStream = null;
      seen.clear();
      cleanupLocalMedia(oldPc, oldDc, oldCanvas, oldMic);
      if (!wasVoice && sid && hangupBase && !skipHangup) {
        const settled = await hangupSession(hangupBase, sid, apiKey);
        if (typeof settled === "number") finalTotal = settled;
      }
      post("disconnected", { sessionId: sid, totalBilledSec: finalTotal });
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
    };

    window.heydiveConnect = async function(cfg) {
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
        canvas.width = cfg.width || 1440;
        canvas.height = cfg.height || 900;
        ctx2d.fillStyle = "#111";
        ctx2d.fillRect(0, 0, canvas.width, canvas.height);
        await pumpFrameOnce();
        if (await abortIfStale()) return;

        pumpTimer = setInterval(pumpFrameOnce, 85);
        if (!canvas.captureStream) throw new Error("WebRTC media capture unavailable");
        localCanvasStream = canvas.captureStream(12);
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
        post("status", { text: "探活线路…" });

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
          post("status", { text: "准备音频…" });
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
            document.getElementById("a").srcObject = e.streams[0] || new MediaStream([e.track]);
          }
        };
        localPc.oniceconnectionstatechange = () => {
          if (isStale(mySeq)) return;
          post("ice", { state: localPc.iceConnectionState });
        };

        if (localMicStream && localMicStream.getAudioTracks().length) {
          localMicStream.getAudioTracks().forEach(t => localPc.addTrack(t, localMicStream));
        } else {
          localPc.addTransceiver("audio", { direction: "recvonly" });
        }
        localCanvasStream.getVideoTracks().forEach(t => localPc.addTrack(t, localCanvasStream));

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
        post("status", { text: "握手中…" });
        await waitIce(localPc, 2500);
        if (await abortIfStale()) return;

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
              headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
              body: bodyStr
            }, 12000);
            if (r.status === 404) {
              r = await fetchWithTimeout(cand + "/v1/realtime/sd", {
                method: "POST",
                headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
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
