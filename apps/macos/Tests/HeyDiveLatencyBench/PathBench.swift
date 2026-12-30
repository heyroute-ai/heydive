import AppKit
import Foundation
import HeyDiveMediaTransport
import Network
import WebKit

/// Sits in front of the peer as one network path that can be cut and healed.
private final class FaultyLink {
    private let lock = NSLock()
    private var cut: Bool
    let port: UInt16

    init(target: sockaddr_in, cut: Bool) {
        self.cut = cut
        let front = Self.socket(), back = Self.socket()
        port = Self.port(front)
        var client = sockaddr_in()
        let clientLock = NSLock()
        Thread.detachNewThread { [weak self] in
            while let (data, from) = Self.read(front) {
                clientLock.withLock { client = from }
                if self?.isCut != false { continue }
                Self.write(back, data, target)
            }
        }
        Thread.detachNewThread { [weak self] in
            while let (data, _) = Self.read(back) {
                if self?.isCut != false { continue }
                Self.write(front, data, clientLock.withLock { client })
            }
        }
    }

    var isCut: Bool {
        get { lock.withLock { cut } }
        set { lock.withLock { cut = newValue } }
    }

    static func socket() -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4)
        var a = address("127.0.0.1", 0)
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        return fd
    }

    static func address(_ ip: String, _ port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = 16
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        inet_pton(AF_INET, ip, &a.sin_addr)
        return a
    }

    static func port(_ fd: Int32) -> UInt16 {
        var a = sockaddr_in(), n = socklen_t(16)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &n) } }
        return UInt16(bigEndian: a.sin_port)
    }

    static func read(_ fd: Int32) -> (Data, sockaddr_in)? {
        var buf = [UInt8](repeating: 0, count: 4096), from = sockaddr_in(), n = socklen_t(16)
        while true {
            let got = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, 4096, 0, $0, &n) } }
            if got > 0 { return (Data(buf[0..<got]), from) }
            if errno != ECONNREFUSED && errno != EINTR { return nil }
        }
    }

    static func write(_ fd: Int32, _ data: Data, _ to: sockaddr_in) {
        var to = to
        _ = data.withUnsafeBytes { b in
            withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, b.count, 0, $0, 16) } }
        }
    }
}

/// What all paths lead to: one flow to the peer. Check answers go back to whoever asked, media goes
/// to whoever sent media last.
private func startRelay(target: sockaddr_in) -> sockaddr_in {
    let front = FaultyLink.socket(), back = FaultyLink.socket()
    let lock = NSLock()
    var askers: [Data: sockaddr_in] = [:], media: sockaddr_in?
    func transaction(_ d: Data) -> Data? { d.count >= 20 && d[0] & 0xC0 == 0 ? Data(d[8..<20]) : nil }
    Thread.detachNewThread {
        while let (data, from) = FaultyLink.read(front) {
            lock.withLock {
                if let tx = transaction(data) { askers[tx] = from; media = media ?? from } else { media = from }
            }
            FaultyLink.write(back, data, target)
        }
    }
    Thread.detachNewThread {
        while let (data, _) = FaultyLink.read(back) {
            if let to = lock.withLock({ transaction(data).flatMap { askers[$0] } ?? media }) { FaultyLink.write(front, data, to) }
        }
    }
    return FaultyLink.address("127.0.0.1", FaultyLink.port(front))
}

/// Port 443 stand-in: one datagram per WebSocket message.
private final class FakeBridge {
    private var listener: NWListener!
    private let queue = DispatchQueue(label: "bench.bridge")
    private var open: [NWConnection] = []
    private let target: sockaddr_in
    private(set) var accepted = 0
    private var cut = false

    init(target: sockaddr_in) { self.target = target }

    func start(_ ready: @escaping (UInt16) -> Void) {
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try! NWListener(using: params, on: .any)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st, let p = self?.listener.port?.rawValue { ready(p) }
        }
        listener.newConnectionHandler = { [weak self] c in
            guard let self = self, !self.cut else { c.cancel(); return }
            self.accepted += 1
            self.open.append(c)
            c.start(queue: self.queue)
            let fd = FaultyLink.socket()
            let meta = NWConnection.ContentContext(identifier: "d", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
            Thread.detachNewThread {
                while let (data, _) = FaultyLink.read(fd) {
                    c.send(content: data, contentContext: meta, isComplete: true, completion: .idempotent)
                }
            }
            self.pump(c, fd)
        }
        listener.start(queue: queue)
    }

    private func pump(_ c: NWConnection, _ fd: Int32) {
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self = self, error == nil else { return }
            if let data = data, !data.isEmpty { FaultyLink.write(fd, data, self.target) }
            self.pump(c, fd)
        }
    }

    func setCut(_ value: Bool) {
        queue.async {
            self.cut = value
            if value { self.open.forEach { $0.cancel() }; self.open = [] }
        }
    }
}

/// Cuts the paths of a running session one after the other and measures how long the screen and the
/// commands stop. With `BENCH_RELAY=http://...` the paths run through a real relay, which is asked
/// for them with `POST {"answer": sdp}` and replies with `{"media_paths": [...]}`.
final class PathBench: NSObject, NSApplicationDelegate, WKScriptMessageHandler {
    private let capturer = NativeScreenCapturer()
    private let gateway = FakeGateway()
    private let screen = SyntheticScreen()
    private var bridge: RealtimeWebRTCBridge!
    private var upstream: WKWebView!
    private var window: NSWindow!
    private var links: [FaultyLink] = []
    private var bridge443: FakeBridge?
    private var paths: [String] = []
    private var frames: [Double] = [], commands: [Double] = []
    private var nextId = 1, readyCount = 0, connectAt = 0.0, resumedAt: Double?, firstFrameCut = true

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
            // The peer must not learn our addresses, or it would reach us directly, around the paths.
            let offer = offer.components(separatedBy: "\r\n").filter { !$0.hasPrefix("a=candidate:") }.joined(separator: "\r\n")
            DispatchQueue.main.async {
                self?.upstream.callAsyncJavaScript("return await window.benchAnswer(offer)", arguments: ["offer": offer], in: nil, in: .page) { r in
                    guard let self = self, case let .success(v) = r, let sdp = v as? String else { fail("upstream answer failed: \(r)") }
                    self.buildPaths(sdp) { reply(sdp, $0) }
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 1 / 15, repeats: true) { [weak self] _ in self?.push() }
        gateway.start { [weak self] port in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self?.connectAt = nowMs()
                self?.bridge.connect(baseUrl: "http://127.0.0.1:\(port)", apiKey: "bench", enableMic: false, muted: true, width: frameWidth, height: frameHeight)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 55) { fail("the scenario did not finish; paths=\(self.paths)") }
    }

    private func push() {
        capturer.ingest(screen.render(id: nextId))
        nextId = nextId % 60000 + 1
    }

    private func buildPaths(_ answer: String, _ done: @escaping ([[String: String]]) -> Void) {
        if let relay = ProcessInfo.processInfo.environment["BENCH_RELAY"], let url = URL(string: relay) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = try! JSONSerialization.data(withJSONObject: ["answer": answer])
            URLSession.shared.dataTask(with: req) { data, _, error in
                guard let data = data, let list = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["media_paths"] as? [[String: String]] else {
                    fail("relay did not return paths: \(String(describing: error))")
                }
                DispatchQueue.main.async {
                    self.links = list.map { path in
                        let hp = path["udp"]!.split(separator: ":")
                        return FaultyLink(target: FaultyLink.address(String(hp[0]), UInt16(hp[1])!), cut: false)
                    }
                    self.finish(wss: list[0]["wss"]!, done)
                }
            }.resume()
            return
        }
        let hosts = answer.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("a=candidate:") }.map { $0.split(separator: " ") }
        guard let c = hosts.first(where: { $0[2].lowercased() == "udp" }), let port = UInt16(c[5]) else { fail("no UDP candidate in the answer") }
        let ip = c[4].hasSuffix(".local") || c[4].contains(":") ? "127.0.0.1" : String(c[4])
        let target = startRelay(target: FaultyLink.address(ip, port))
        links = (0..<2).map { _ in FaultyLink(target: target, cut: false) }
        let ws = FakeBridge(target: target)
        bridge443 = ws
        ws.start { port in DispatchQueue.main.async { self.finish(wss: "ws://127.0.0.1:\(port)/", done) } }
    }

    private func finish(wss: String, _ done: ([[String: String]]) -> Void) {
        // The very first session starts with its preferred path already dead.
        links[0].isCut = firstFrameCut
        firstFrameCut = false
        done(links.enumerated().map { i, link in
            var path = ["id": "link\(i)", "udp": "127.0.0.1:\(link.port)"]
            if i == 0 { path["wss"] = wss }
            return path
        })
    }

    private func handle(_ ev: RealtimeTransportEvent) {
        switch ev {
        case .ready:
            readyCount += 1
            upstream.evaluateJavaScript("benchCommands(100000, 50)", completionHandler: nil)
            if readyCount == 1 {
                print(String(format: "connect.one_link_dead        ready in %.0f ms, using %@", nowMs() - connectAt, paths.last ?? "?"))
                bridge.sendText("请帮我打开设置")
                after(3.5) { self.links[0].isCut = false }
                after(5) { self.cut("udp_link_dies", settle: 4) { self.links[1].isCut = true } then: {
                    self.cut("all_udp_dies", settle: 4) { self.links[0].isCut = true } then: { self.networkOutage() }
                } }
            } else {
                resumedAt = nowMs()
            }
        case let .pathChanged(id, reason, rtt):
            paths.append(id)
            if ProcessInfo.processInfo.environment["BENCH_VERBOSE"] != nil { print(String(format: "  path -> %@ (%@, %.0f ms)", id, reason, rtt)) }
        case let .commands(updates, _, _, _, _): if !updates.isEmpty { commands.append(nowMs()) }
        case .transportRetry: if readyCount == 0 { fail("one dead link must not cost a reconnect") }
        case .disconnected: fail("the session ended")
        case let .error(m): fail("engine error: \(m)")
        default: break
        }
    }

    private func after(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }

    private func cut(_ name: String, settle: Double, _ action: @escaping () -> Void, then: @escaping () -> Void) {
        let at = nowMs()
        action()
        after(settle) {
            let gaps = (self.gap(self.frames, at), self.gap(self.commands, at))
            print(String(format: "%@ screen paused %.0f ms, commands paused %.0f ms, now on %@", name.padding(toLength: 28, withPad: " ", startingAt: 0), gaps.0, gaps.1, self.paths.last ?? "?"))
            guard self.readyCount == 1, gaps.0 < 2500, gaps.1 < 2500 else { fail("\(name): the session did not carry on by itself") }
            then()
        }
    }

    /// Longest silence that began around or after `since`, including one that is still going on.
    private func gap(_ times: [Double], _ since: Double) -> Double {
        let t = times.filter { $0 > since - 300 } + [nowMs()]
        return zip(t.dropFirst(), t).map { $0 - $1 }.max() ?? .infinity
    }

    /// The whole network is away for 7 s, gateway included: the same session must go on.
    private func networkOutage() {
        guard bridge443 != nil else { print("relay run finished"); exit(0) }
        gateway.isCut = true
        bridge443!.setCut(true)
        after(7) {
            let healed = nowMs()
            self.gateway.isCut = false
            self.bridge443!.setCut(false)
            self.links.forEach { $0.isCut = false }
            self.after(4) {
                guard self.gateway.contexts.count == 1, let resumed = self.resumedAt else { fail("a 7 s outage must not cost the session (sessions=\(self.gateway.contexts.count))") }
                guard let frame = self.frames.first(where: { $0 > healed }) else { fail("no media after the outage") }
                print(String(format: "network_away_7s            same session, screen back %.0f ms after the network, reported after %.0f ms", frame - healed, resumed - healed))
                self.loseEverything()
            }
        }
    }

    private func loseEverything() {
        let at = nowMs()
        bridge443!.setCut(true)
        links.forEach { $0.isCut = true }
        after(9) {
            guard self.gateway.contexts.count == 2, let resumed = self.resumedAt else { fail("the session was not rebuilt (ready=\(self.readyCount))") }
            guard let context = self.gateway.contexts.last, context.contains("请帮我打开设置"), context.contains("continues the previous one") else { fail("the new session does not know what happened") }
            guard self.frames.contains(where: { $0 > resumed }), self.commands.contains(where: { $0 > resumed }) else { fail("no media after the rebuild") }
            print(String(format: "everything_dies             new session with context after %.0f ms", resumed - at))
            exit(0)
        }
    }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        frames.append(nowMs())
    }
}
