import AppKit
import CoreVideo
import Foundation
import HeyDiveMediaTransport
import Network
import WebKit

// End-to-end loopback latency bench. It drives the *production* media engine page against a fake
// upstream on this Mac (local signaling + a second WebRTC peer), so no account, network, screen
// recording permission or microphone is needed. Every frame carries its id as a barcode, and the
// receiving peer reports when that id is actually visible.
//
//   swift run -c release HeyDiveLatencyBench          # screen frames and commands (~45 s)
//   swift run -c release HeyDiveLatencyBench multipath  # the first run again, through the path layer
//   swift run -c release HeyDiveLatencyBench voice    # speech and captions (~35 s, silent)
//   swift run -c release HeyDiveLatencyBench paths      # links die one by one, then all (~35 s)
//   swift run -c release HeyDiveLatencyBench reconnect  # the first two paths are dead (~10 s)
//
// Timings use the wall clock of one machine (1 ms resolution) and include local H.264
// encode/decode plus up to one display refresh on the receiving side.

let frameWidth = 1280
let frameHeight = 800
private let barcodeBits = 16
private let barcodeCell = 40

func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let s = values.sorted()
    return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
}

/// Desktop-like synthetic screen: a page of text-sized marks, a barcode row, and a small area that
/// changes with every id.
final class SyntheticScreen {
    private var luma: [UInt8]
    private let useBGRA = ProcessInfo.processInfo.environment["BENCH_PIXEL_FORMAT"] == "bgra"

    init() {
        luma = [UInt8](repeating: 236, count: frameWidth * frameHeight)
        var rng = SystemRandomNumberGenerator()
        for line in 0..<40 {
            let top = 100 + line * 17
            guard top + 9 < frameHeight else { break }
            var x = 40
            while x < frameWidth - 60 {
                let w = Int.random(in: 2...6, using: &rng)
                if Int.random(in: 0..<10, using: &rng) < 6 {
                    for y in top..<(top + Int.random(in: 5...9, using: &rng)) {
                        for px in x..<(x + w) { luma[y * frameWidth + px] = 40 }
                    }
                }
                x += w + 2
            }
        }
    }

    func render(id: Int) -> CVPixelBuffer {
        for bit in 0..<barcodeBits {
            fill(x: bit * barcodeCell, y: 0, w: barcodeCell, h: barcodeCell, v: (id >> bit) & 1 == 1 ? 235 : 16)
        }
        fill(x: 700, y: 50, w: 400, h: 40, v: 236)
        fill(x: 700 + (id * 37) % 360, y: 50, w: 40, h: 40, v: 90)
        var out: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let format = useBGRA ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        CVPixelBufferCreate(nil, frameWidth, frameHeight, format, attrs, &out)
        let buffer = out!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        luma.withUnsafeBufferPointer { src in
            if useBGRA {
                let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
                let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
                for y in 0..<frameHeight {
                    for x in 0..<frameWidth {
                        base[y * stride + x] = 0xFF00_0000 | UInt32(src[y * frameWidth + x]) &* 0x0001_0101
                    }
                }
            } else {
                let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
                for y in 0..<frameHeight {
                    memcpy(yBase + y * yStride, src.baseAddress! + y * frameWidth, frameWidth)
                }
                memset(
                    CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128,
                    CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * frameHeight / 2
                )
            }
        }
        return buffer
    }

    private func fill(x: Int, y: Int, w: Int, h: Int, v: UInt8) {
        for row in y..<(y + h) {
            for col in x..<(x + w) { luma[row * frameWidth + col] = v }
        }
    }
}

/// Local signaling endpoint: hands the client's offer to the fake upstream peer.
final class FakeGateway {
    private var listener: NWListener!
    private let queue = DispatchQueue(label: "bench.gateway")
    var onOffer: ((String, @escaping (String, [[String: String]]) -> Void) -> Void)?
    private(set) var contexts: [String] = []
    var isCut = false

    func start(_ ready: @escaping (UInt16) -> Void) {
        listener = try! NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st, let p = self?.listener.port?.rawValue { DispatchQueue.main.async { ready(p) } }
        }
        listener.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            if self.isCut { c.cancel(); return }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        listener.start(queue: queue)
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, _ in
            guard let self = self else { return }
            var buf = acc
            if let data = data { buf.append(data) }
            guard let split = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done { c.cancel() } else { self.read(c, buf) }
                return
            }
            let head = String(decoding: buf[..<split.lowerBound], as: UTF8.self)
            let length = head.lowercased().components(separatedBy: "content-length:").dropFirst().first
                .flatMap { Int($0.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = buf[split.upperBound...]
            if body.count < length { self.read(c, buf); return }
            self.route(c, head: head, body: Data(body))
        }
    }

    private func route(_ c: NWConnection, head: String, body: Data) {
        if head.hasPrefix("POST"), head.contains("/v1/skydive/sessions HTTP"),
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let offer = (obj["transport"] as? [String: Any])?["sdp"] as? String {
            contexts.append(((obj["session"] as? [String: Any])?["context"] as? String) ?? "")
            onOffer?(offer) { answer, paths in
                self.reply(c, ["transport": ["sdp": answer], "heyroute": ["session_id": "bench", "heartbeat_interval_sec": 10, "media_paths": paths]])
            }
            return
        }
        reply(c, head.contains("ice-servers") ? ["ice_servers": []] : [:])
    }

    private func reply(_ c: NWConnection, _ json: [String: Any]) {
        let body = try! JSONSerialization.data(withJSONObject: json)
        var out = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *, authorization\r\nAccess-Control-Allow-Methods: *\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}

let upstreamHTML = """
<!doctype html><html><body><video id="v" autoplay muted playsinline></video><script>
const post = (o) => window.webkit.messageHandlers.bench.postMessage(o);
let pc, dc, last = -1;
const probe = document.createElement("canvas"); probe.width = \(barcodeBits); probe.height = 1;
const g = probe.getContext("2d", { willReadFrequently: true });
function readId(v) {
  g.drawImage(v, 0, 0, v.videoWidth * \(barcodeBits * barcodeCell) / \(frameWidth), v.videoHeight * \(barcodeCell) / \(frameHeight), 0, 0, \(barcodeBits), 1);
  const d = g.getImageData(0, 0, \(barcodeBits), 1).data;
  let id = 0;
  for (let i = 0; i < \(barcodeBits); i++) if (d[i * 4] > 128) id |= 1 << i;
  return id;
}
window.benchAnswer = async (offer) => {
  if (pc) pc.close();
  pc = new RTCPeerConnection();
  dc = pc.createDataChannel("oai-events", { negotiated: true, id: 0, ordered: true });
  dc.onopen = () => dc.send(JSON.stringify({ type: "session.created" }));
  pc.ontrack = (e) => {
    if (e.track.kind !== "video") return;
    const v = document.getElementById("v");
    v.srcObject = new MediaStream([e.track]);
    v.play().catch(() => {});
    const tick = () => {
      const t = Date.now(), id = readId(v);
      if (id !== last) { last = id; post({ kind: "frame", id, t }); }
      v.requestVideoFrameCallback(tick);
    };
    v.requestVideoFrameCallback(tick);
  };
  await pc.setRemoteDescription({ type: "offer", sdp: offer });
  await pc.setLocalDescription(await pc.createAnswer());
  await new Promise((r) => { pc.addEventListener("icegatheringstatechange", () => pc.iceGatheringState === "complete" && r()); setTimeout(r, 800); });
  return pc.localDescription.sdp;
};
window.benchCommands = (n, everyMs) => {
  let i = 0;
  const h = setInterval(() => {
    if (i >= n) return clearInterval(h);
    dc.send(JSON.stringify({ type: "computer.commands", updates: [{ op: "ready", command_id: "c" + i++,
      command: { type: "computer.box", points: [[10, 10], [100, 100]], sent_ms: Date.now() } }] }));
  }, everyMs);
};
</script></body></html>
"""

private final class Bench: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    private let capturer = NativeScreenCapturer()
    private let gateway = FakeGateway()
    private let screen = SyntheticScreen()
    private var bridge: RealtimeWebRTCBridge!
    private var upstream: WKWebView!
    private var window: NSWindow!
    private var nextId = 1
    private var changedAt: [Int: Double] = [:]
    private var arrivals: [(id: Int, at: Double)] = []
    private var finals: Set<Int> = []
    private var motion: Set<Int> = []
    private var commandMs: [Double] = []
    private var started = false
    private let deadPaths = CommandLine.arguments.contains("reconnect") ? 2 : 0
    private var offers = 0
    private var retries = 0
    private var connectAt = 0.0

    func applicationDidFinishLaunching(_ note: Notification) {
        window = NSWindow(contentRect: NSRect(x: 8, y: 8, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0.02
        window.ignoresMouseEvents = true
        window.level = .floating
        capturer.configureSyntheticSource(width: frameWidth, height: frameHeight)
        bridge = RealtimeWebRTCBridge(capturer: capturer)
        bridge.onEvent = { [weak self] in self?.handle($0) }
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "bench")
        cfg.mediaTypesRequiringUserActionForPlayback = []
        upstream = WKWebView(frame: NSRect(x: 0, y: 0, width: 20, height: 20), configuration: cfg)
        upstream.loadHTMLString(upstreamHTML, baseURL: URL(string: "http://127.0.0.1/"))
        window.contentView!.addSubview(upstream)
        window.contentView!.addSubview(bridge.webView)
        window.orderFrontRegardless()
        gateway.onOffer = { [weak self] offer, reply in
            let offer = self?.multipath == true ? withoutCandidates(offer) : offer
            DispatchQueue.main.async {
                self?.upstream.callAsyncJavaScript("return await window.benchAnswer(offer)", arguments: ["offer": offer], in: nil, in: .page) { r in
                    guard let self = self, case let .success(v) = r, let sdp = v as? String else { fail("upstream answer failed: \(r)") }
                    self.offers += 1
                    // A peer that is gone answers nothing: the same as a relay path that drops every packet.
                    if self.offers <= self.deadPaths { self.upstream.evaluateJavaScript("pc.close()", completionHandler: nil) }
                    reply(sdp, self.multipath ? Self.twoPaths(sdp) : [])
                }
            }
        }
        push()
        gateway.start { [weak self] port in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self?.connectAt = nowMs()
                self?.bridge.connect(baseUrl: "http://127.0.0.1:\(port)", apiKey: "bench", enableMic: false, muted: true, width: frameWidth, height: frameHeight)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if self?.started != true { fail("session never became ready") }
        }
    }

    /// `multipath`: the same run through the path layer, to see what it costs.
    private let multipath = CommandLine.arguments.contains("multipath")
    private static func twoPaths(_ answer: String) -> [[String: String]] {
        guard let port = candidatePort(answer) else { fail("no UDP candidate in the answer") }
        return ["a", "b"].map { ["id": $0, "udp": "127.0.0.1:\(port)"] }
    }

    @discardableResult
    private func push() -> Int {
        let id = nextId
        nextId += 1
        let buffer = screen.render(id: id)
        changedAt[id] = nowMs()
        capturer.ingest(buffer)
        return id
    }

    private func handle(_ ev: RealtimeTransportEvent) {
        switch ev {
        case .ready:
            guard !started else { return }
            started = true
            if deadPaths > 0 {
                guard retries == deadPaths, offers == deadPaths + 1 else { fail("retries=\(retries) offers=\(offers)") }
                let id = push()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard self.arrivals.contains(where: { $0.id == id }) else { fail("screen does not reach the peer after reconnecting") }
                    print(String(format: "reconnect.ready dead_paths=%d total=%.0fms", self.deadPaths, self.changedAt[id]! - self.connectAt))
                    exit(0)
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.runSparse(remaining: 45) }
        case let .commands(updates, _, _, _, _):
            for u in updates {
                if let sent = ((u["command"] as? [String: Any])?["sent_ms"] as? NSNumber)?.doubleValue { commandMs.append(nowMs() - sent) }
            }
        case .transportRetry: retries += 1
        case let .iceStateChanged(state) where !started && ["failed", "closed", "disconnected"].contains(state):
            fail("a path that will be retried reported \(state) to the UI")
        case .disconnected: fail("disconnected before the bench finished")
        case let .error(m): fail("engine error: \(m)")
        default: break
        }
    }

    /// Three quick changes, then a static screen: what a click or a page load looks like.
    private func runSparse(remaining: Int) {
        guard remaining > 0 else { runMotion(remaining: 90); return }
        push()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.067) { self.push() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.134) { self.finals.insert(self.push()) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50 + Double.random(in: 0...0.07)) { self.runSparse(remaining: remaining - 1) }
    }

    private func runMotion(remaining: Int) {
        guard remaining > 0 else {
            upstream.evaluateJavaScript("benchCommands(120, 25)", completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) { self.report() }
            return
        }
        motion.insert(push())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.0667) { self.runMotion(remaining: remaining - 1) }
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let id = (m["id"] as? NSNumber)?.intValue,
              let t = (m["t"] as? NSNumber)?.doubleValue else { return }
        arrivals.append((id, t))
    }

    private func latencies(_ ids: Set<Int>) -> (ms: [Double], missing: Int) {
        var out: [Double] = [], missing = 0
        for id in ids {
            guard let t0 = changedAt[id], let hit = arrivals.first(where: { $0.id == id }) else { missing += 1; continue }
            out.append(hit.at - t0)
        }
        return (out, missing)
    }

    private func report() {
        func row(_ name: String, _ v: [Double], _ extra: String = "") {
            print(String(format: "%@ n=%d p50=%.0fms p95=%.0fms max=%.0fms %@", name.padding(toLength: 26, withPad: " ", startingAt: 0), v.count, percentile(v, 0.5), percentile(v, 0.95), v.max() ?? .nan, extra))
        }
        let settled = latencies(finals)
        row("screen.final_state", settled.ms, "never_shown=\(settled.missing)/\(finals.count)")
        if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil {
            for id in finals.sorted() where !arrivals.contains(where: { $0.id == id }) {
                let t0 = changedAt[id]!
                let near = arrivals.filter { $0.at > t0 - 200 && $0.at < t0 + 700 }.map { "\($0.id)@\(Int($0.at - t0))" }
                print("  missing \(id):", near.joined(separator: " "))
            }
        }
        let mv = latencies(motion)
        row("screen.motion", mv.ms, "skipped=\(mv.missing)/\(motion.count)")
        row("command.arrival", commandMs)
        exit(0)
    }
}

/// The peer must not learn our addresses, or it would reach us directly, around the paths.
func withoutCandidates(_ sdp: String) -> String {
    sdp.components(separatedBy: "\r\n").filter { !$0.hasPrefix("a=candidate:") }.joined(separator: "\r\n")
}

func candidatePort(_ sdp: String) -> UInt16? {
    sdp.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("a=candidate:") }.map { $0.split(separator: " ") }
        .first { $0[2].lowercased() == "udp" }.flatMap { UInt16($0[5]) }
}

func fail(_ msg: String) -> Never {
    fputs("HeyDiveLatencyBench FAILED: \(msg)\n", stderr)
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
private let bench: NSObject & NSApplicationDelegate =
    CommandLine.arguments.contains("voice") ? VoiceBench()
    : CommandLine.arguments.contains("paths") ? PathBench() : Bench()
app.delegate = bench
app.run()
