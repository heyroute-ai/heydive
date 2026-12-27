import Foundation
import Network
import WebKit

public enum RealtimeTransportEvent {
    case status(String)
    case iceStateChanged(String)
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

    public func connect(baseUrl: String, fallbackUrls: [String] = [], apiKey: String, enableMic: Bool, muted: Bool, effort: String = "low", width: Int, height: Int) {
        let cfg: [String: Any] = [
            "baseUrl": baseUrl,
            "fallbackUrls": fallbackUrls,
            "apiKey": apiKey,
            "enableMic": enableMic,
            "muted": muted,
            "effort": effort,
            "width": width,
            "height": height
        ]
        if let data = try? JSONSerialization.data(withJSONObject: cfg),
           let jsonStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveConnect(\(jsonStr))", completionHandler: nil)
        }
    }

    public func setMicMuted(_ muted: Bool) {
        webView.evaluateJavaScript("window.heydiveSetMicMuted(\(muted ? "true" : "false"))", completionHandler: nil)
    }

    public func disconnect(baseUrl: String, apiKey: String) {
        if let data = try? JSONSerialization.data(withJSONObject: [baseUrl, apiKey]),
           let arrStr = String(data: data, encoding: .utf8) {
            webView.evaluateJavaScript("window.heydiveDisconnect((\(arrStr))[0], (\(arrStr))[1])", completionHandler: nil)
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
    let pc = null, dc = null, canvasStream = null, micStream = null, startTime = 0, hbTimer = null, pumpTimer = null;
    let activeSessionId = "", activeBaseUrl = "", lastTotalBilledSec = 0, micMuted = false, pumpBusy = false;
    const seen = new Set();
    const canvas = document.getElementById("c");
    const ctx2d = canvas.getContext("2d");
    ctx2d.fillStyle = "#111";
    ctx2d.fillRect(0, 0, canvas.width, canvas.height);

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

    window.heydiveDisconnect = async function(baseUrl, apiKey) {
      if (pumpTimer) { clearInterval(pumpTimer); pumpTimer = null; }
      if (hbTimer) { clearInterval(hbTimer); hbTimer = null; }
      const sid = activeSessionId;
      const hangupBase = (activeBaseUrl || baseUrl || "").replace(/\\/+$/, "");
      let finalTotal = lastTotalBilledSec;
      activeSessionId = "";
      activeBaseUrl = "";
      lastTotalBilledSec = 0;
      try { dc && dc.close(); } catch {}
      try { pc && pc.close(); } catch {}
      if (canvasStream) canvasStream.getTracks().forEach(t => t.stop());
      if (micStream) micStream.getTracks().forEach(t => t.stop());
      pc = dc = canvasStream = micStream = null;
      seen.clear();
      if (sid && hangupBase) {
        try {
          const r = await fetch(hangupBase + "/v1/skydive/sessions/" + sid + "/hangup", {
            method: "POST",
            headers: { "Content-Type": "application/json", "Authorization": "Bearer " + apiKey },
            body: "{}"
          });
          if (r.ok) {
            const j = await r.json();
            if (j && typeof j.total_billed_seconds === "number") finalTotal = j.total_billed_seconds;
          }
        } catch {}
      }
      post("disconnected", { sessionId: sid, totalBilledSec: finalTotal });
    };

    window.heydiveSendText = function(text) {
      if (!dc || dc.readyState !== "open") return;
      dc.send(JSON.stringify({
        event_id: evtId(),
        type: "input.text.append",
        text,
        source: "typed",
        submission_id: safeUUID()
      }));
    };

    window.heydiveAck = function(results, heldModifiers) {
      if (!dc || dc.readyState !== "open") return;
      dc.send(JSON.stringify({
        event_id: evtId(),
        type: "computer.command.results",
        results,
        held_modifiers: heldModifiers || []
      }));
    };

    window.heydiveConnect = async function(cfg) {
      try {
        micMuted = !!cfg.muted;
        canvas.width = cfg.width || 1440;
        canvas.height = cfg.height || 900;
        ctx2d.fillStyle = "#111";
        ctx2d.fillRect(0, 0, canvas.width, canvas.height);
        await pumpFrameOnce();
        pumpTimer = setInterval(pumpFrameOnce, 85);
        if (!canvas.captureStream) throw new Error("WebRTC media capture unavailable");
        canvasStream = canvas.captureStream(12);

        const candidates = Array.from(new Set(
          [cfg.baseUrl].concat(Array.isArray(cfg.fallbackUrls) ? cfg.fallbackUrls : [])
            .filter(Boolean)
            .map(u => String(u).replace(/\\/+$/, ""))
        ));
        let base = candidates[0] || "";
        let iceServers = [];
        for (const cand of candidates) {
          try {
            const ctrl = new AbortController();
            const timer = setTimeout(() => ctrl.abort(), 3500);
            const iceResp = await fetch(cand + "/v1/skydive/ice-servers", {
              headers: { "Authorization": "Bearer " + cfg.apiKey },
              signal: ctrl.signal
            });
            clearTimeout(timer);
            if (iceResp.ok || iceResp.status === 401 || iceResp.status === 403 || iceResp.status === 404) {
              base = cand;
              if (iceResp.ok) {
                const iceJson = await iceResp.json();
                if (Array.isArray(iceJson.ice_servers)) iceServers = iceJson.ice_servers;
              }
              break;
            }
          } catch {}
        }
        activeBaseUrl = base;

        if (cfg.enableMic && navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
          post("status", { text: "准备音频…" });
          try {
            micStream = await Promise.race([
              navigator.mediaDevices.getUserMedia({ audio: true }),
              new Promise((_, rej) => setTimeout(() => rej(new Error("mic_timeout")), 2500))
            ]);
            if (micStream) {
              micStream.getAudioTracks().forEach(t => { t.enabled = !micMuted; });
            }
          } catch {}
        }

        pc = new RTCPeerConnection({ iceServers });
        pc.ontrack = (e) => {
          if (e.track.kind === "audio") {
            document.getElementById("a").srcObject = e.streams[0] || new MediaStream([e.track]);
          }
        };
        pc.oniceconnectionstatechange = () => {
          post("ice", { state: pc.iceConnectionState });
        };

        if (micStream) micStream.getAudioTracks().forEach(t => pc.addTrack(t, micStream));
        else pc.addTransceiver("audio", { direction: "recvonly" });
        canvasStream.getVideoTracks().forEach(t => pc.addTrack(t, canvasStream));

        dc = pc.createDataChannel("oai-events", { negotiated: true, id: 0, ordered: true });
        dc.onopen = () => { startTime = performance.now(); post("dc_open"); };
        dc.onmessage = (e) => {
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
            post("error", { message: (ev.error && ev.error.message) || ev.message || JSON.stringify(ev) });
          }
        };

        const offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        post("status", { text: "握手中…" });
        await waitIce(pc, 2500);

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
          transport: { type: "webrtc", dcid: 0, sdp: pc.localDescription.sdp }
        });

        let resp = await fetch(base + "/v1/skydive/sessions", {
          method: "POST",
          headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
          body: bodyStr
        });
        if (resp.status === 404) {
          resp = await fetch(base + "/v1/realtime/sd", {
            method: "POST",
            headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
            body: bodyStr
          });
        }
        const txt = await resp.text();
        if (!resp.ok) throw new Error("HTTP " + resp.status + ": " + txt.slice(0, 200));
        const data = JSON.parse(txt);
        const ans = data && data.transport && data.transport.sdp;
        if (!ans) throw new Error("Missing transport.sdp");
        await pc.setRemoteDescription({ type: "answer", sdp: ans });

        activeSessionId = (data.heyroute && data.heyroute.session_id) || resp.headers.get("x-heyroute-skydive-session-id") || "";
        const hbSec = (data.heyroute && data.heyroute.heartbeat_interval_sec)
          || parseInt(resp.headers.get("x-heyroute-skydive-heartbeat-sec") || "10", 10)
          || 10;
        const initBilledSec = (data.heyroute && data.heyroute.initial_billed_sec) || hbSec;
        lastTotalBilledSec = initBilledSec;
        post("session_meta", { sessionId: activeSessionId, heartbeatSec: hbSec, initialBilledSec: initBilledSec });

        if (activeSessionId) {
          hbTimer = setInterval(async () => {
            try {
              const r = await fetch(base + "/v1/skydive/sessions/" + activeSessionId + "/heartbeat", {
                method: "POST",
                headers: { "Content-Type": "application/json", "Authorization": "Bearer " + cfg.apiKey },
                body: "{}"
              });
              if (r.ok) {
                const j = await r.json();
                const total = (j && j.total_billed_seconds) || lastTotalBilledSec;
                const observedDelta = (j && j.billed_delta_seconds) || Math.max(0, total - lastTotalBilledSec);
                lastTotalBilledSec = total;
                post("heartbeat", { sessionId: activeSessionId, deltaSec: observedDelta, totalBilledSec: total, statusCode: r.status });
              } else {
                post("heartbeat", { sessionId: activeSessionId, deltaSec: 0, totalBilledSec: lastTotalBilledSec, statusCode: r.status });
              }
              if (r.status === 402 || r.status === 403) {
                post("error", { message: "余额不足，会话已结束" });
                window.heydiveDisconnect(base, cfg.apiKey);
              }
            } catch {}
          }, hbSec * 1000 + 250);
        }
      } catch (e) {
        post("error", { message: e.message || String(e) });
        window.heydiveDisconnect("", "");
      }
    };
    </script>
    </body></html>
    """
}
