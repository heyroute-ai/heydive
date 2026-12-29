import AppKit
import Foundation
import HeyDiveMediaTransport
import Network
import WebKit

/// Speech and caption bench: the production engine page plays synthetic speech from a fake voice
/// gateway that sends 20 ms frames in real time and stalls now and then, the way TCP does.
///
/// Every "word" is a 100 ms tone followed by 200 ms of silence, with its caption sent right before
/// it. The tone's loudness encodes the word number, so a tap on the real audio graph tells which
/// word became audible when, and which ones never did. Nothing reaches the speakers.
final class VoiceBench: NSObject, NSApplicationDelegate {
    private let wordCount = 80
    private let framesPerWord = 15
    /// Word index -> how long the connection freezes 200 ms into that word (inside its silence).
    private let stalls: [Int: Double] = [12: 300, 24: 700, 36: 500, 48: 1000, 60: 300, 70: 700]

    private var bridge: RealtimeWebRTCBridge!
    private var window: NSWindow!
    private var listener: NWListener!
    private var client: NWConnection?
    private let queue = DispatchQueue(label: "bench.voice", qos: .userInteractive)
    private var captionAt: [Int: Double] = [:]
    private var interruptedAt = 0.0
    private var captionsClearedAt: Double?
    private var started = false

    func applicationDidFinishLaunching(_ note: Notification) {
        window = NSWindow(contentRect: NSRect(x: 8, y: 8, width: 40, height: 40), styleMask: .borderless, backing: .buffered, defer: false)
        window.alphaValue = 0.02
        window.ignoresMouseEvents = true
        window.level = .floating
        bridge = RealtimeWebRTCBridge(capturer: NativeScreenCapturer())
        bridge.onEvent = { [weak self] in self?.handle($0) }
        window.contentView!.addSubview(bridge.webView)
        window.orderFrontRegardless()

        let ws = NWProtocolWebSocket.Options()
        ws.setClientRequestHandler(queue) { _, _ in .init(status: .accept, subprotocol: "realtime") }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try! NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [weak self] conn in
            guard let self = self else { return }
            conn.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                self.client = conn
                self.drain(conn)
                let delay = ProcessInfo.processInfo.environment["BENCH_LATE_HELLO"] == nil ? 0.0 : 1.0
                self.queue.asyncAfter(deadline: .now() + delay) {
                    self.send(["type": "session.created", "session": ["id": "bench"]])
                }
            }
            conn.start(queue: self.queue)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state, let port = self?.listener.port?.rawValue else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self?.bridge.webView.evaluateJavaScript("playEarcon = () => {}; tryConnectVoiceWebRTC = async () => false; 0") { _, _ in
                    self?.bridge.connect(baseUrl: "http://127.0.0.1:\(port)", apiKey: "bench", enableMic: false, muted: true, width: 0, height: 0, mode: "voice")
                }
            }
        }
        listener.start(queue: queue)
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
            if self?.started != true { fail("voice session never became ready") }
        }
    }

    private func drain(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] _, _, _, error in
            if error == nil { self?.drain(conn) }
        }
    }

    private func send(_ json: [String: Any]) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        client?.send(
            content: try! JSONSerialization.data(withJSONObject: json),
            contentContext: .init(identifier: "m", metadata: [meta]),
            completion: .contentProcessed { _ in }
        )
    }

    private func handle(_ ev: RealtimeTransportEvent) {
        switch ev {
        case .ready:
            guard !started else { return }
            started = true
            // Tap the audio graph and keep it away from the speakers.
            bridge.webView.evaluateJavaScript(#"""
            window.benchOnsets = []; window.benchQuietAt = 0;
            (() => {
              const node = voiceWorkletNode || voiceProcNode;
              const tap = voiceAudioCtx.createAnalyser(), mute = voiceAudioCtx.createGain();
              tap.fftSize = 256; mute.gain.value = 0;
              node.disconnect(); node.connect(tap); tap.connect(mute); mute.connect(voiceAudioCtx.destination);
              const d = new Float32Array(256);
              let word = null, quiet = 0;
              setInterval(() => {
                tap.getFloatTimeDomainData(d);
                let peak = 0;
                for (const v of d) peak = Math.max(peak, Math.abs(v));
                const now = Date.now();
                if (peak < 0.02) { if (word) { benchOnsets.push(word); word = null; benchQuietAt = now; } }
                else if (!word) word = { t: now, peak };
                else word.peak = Math.max(word.peak, peak);
              }, 4);
              return voiceWorkletNode ? "worklet" : "fallback";
            })()
            """#) { result, error in
                guard let kind = result as? String else { fail("audio tap failed: \(String(describing: error))") }
                print("voice.engine \(kind)")
                self.queue.asyncAfter(deadline: .now() + 0.3) { self.speak() }
            }
        case let .transcript(role, text, _):
            if role == "assistant", let word = Int(text.split(separator: " ").last ?? "") , captionAt[word] == nil {
                captionAt[word] = nowMs()
            }
        case let .error(m):
            fail("engine error: \(m)")
        default:
            if String(describing: ev) == "transcriptCleared", interruptedAt > 0, captionsClearedAt == nil { captionsClearedAt = nowMs() }
        }
    }

    private func frame(word: Int, index: Int, tone: Bool) -> [String: Any] {
        let gain = 0.1 + 0.08 * Double(word % 8)
        var pcm = Data(capacity: 960)
        for i in 0..<480 {
            let t = Double(index * 480 + i) / 24000
            var s = Int16(tone ? gain * sin(2 * .pi * 500 * t) * 32767 : 0).littleEndian
            withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
        }
        return ["type": "response.output_audio.delta", "response_id": "r1", "delta": pcm.base64EncodedString()]
    }

    /// Runs on `queue`. Frames keep their real-time schedule; during a stall they pile up and then
    /// arrive all at once.
    private func speak() {
        let start = nowMs() + 20
        var blockedUntil = 0.0
        var step = 0
        func next() {
            let word = step / framesPerWord, index = step % framesPerWord
            guard word < wordCount else { interrupt(); return }
            if index == 0 {
                send(["type": "response.output_audio_transcript.delta", "response_id": "r1", "delta": " \(word)"])
            }
            send(frame(word: word, index: index, tone: index < 5))
            if index == 10, let ms = stalls[word] { blockedUntil = nowMs() + ms }
            step += 1
            let due = max(start + Double(step) * 20, blockedUntil)
            queue.asyncAfter(deadline: .now() + max(0, due - nowMs()) / 1000, execute: next)
        }
        next()
    }

    /// A long tone with a caption, cut off by the user after 600 ms of a 2 s backlog.
    private func interrupt() {
        queue.asyncAfter(deadline: .now() + 2.5) { [self] in
            for i in 0..<100 { send(frame(word: 900, index: i, tone: true)) }
            queue.asyncAfter(deadline: .now() + 0.6) { [self] in
                interruptedAt = nowMs()
                send(["type": "input_audio_buffer.speech_started"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { self.report() }
            }
        }
    }

    private func report() {
        bridge.webView.evaluateJavaScript("({ onsets: benchOnsets, quiet: benchQuietAt })") { [self] result, _ in
            guard let r = result as? [String: Any], let onsets = r["onsets"] as? [[String: Double]],
                  let quietAt = (r["quiet"] as? NSNumber)?.doubleValue else { fail("no audio measured") }
            var heard: [Int: Double] = [:]
            var expected = 0
            for onset in onsets where onset["t"]! < interruptedAt - 1000 {
                let code = Int(((onset["peak"]! - 0.1) / 0.08).rounded())
                guard let word = (expected..<min(wordCount, expected + 8)).first(where: { $0 % 8 == code }) else { continue }
                heard[word] = onset["t"]!
                expected = word + 1
            }
            let offsets = heard.compactMap { word, at in captionAt[word].map { abs($0 - at) } }
            print(String(
                format: "voice.caption_offset n=%d p50=%.0fms p95=%.0fms max=%.0fms",
                offsets.count, percentile(offsets, 0.5), percentile(offsets, 0.95), offsets.max() ?? .nan
            ))
            print("voice.words_never_heard \(wordCount - heard.count)/\(wordCount) (stalls: \(stalls.count))")
            let cleared = captionsClearedAt.map { String(format: "%.0fms", $0 - interruptedAt) } ?? "never"
            print(String(format: "voice.interrupt speech_silent_after=%.0fms captions_cleared_after=%@", quietAt - interruptedAt, cleared))
            exit(0)
        }
    }
}
