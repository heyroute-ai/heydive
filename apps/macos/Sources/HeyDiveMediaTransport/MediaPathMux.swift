import CryptoKit
import Foundation

/// Carries one WebRTC connection over several network paths at once. WebRTC sees a single peer on the
/// loopback interface; this class checks every path to the relay (UDP to each entry, plus port 443
/// for networks that drop UDP), sends the media over the best one, and moves it to another within
/// about a second when that one goes quiet. The call itself does not notice.
///
/// WebRTC cannot do this alone: once it has picked a path it stops testing the others.
final class MediaPathMux {
    struct Path {
        let id: String
        let udp: String
        let wss: String?

        init(id: String, udp: String, wss: String? = nil) {
            self.id = id
            self.udp = udp
            self.wss = wss
        }

        init?(_ json: [String: Any]) {
            guard let id = json["id"] as? String, let udp = json["udp"] as? String else { return nil }
            self.init(id: id, udp: udp, wss: json["wss"] as? String)
        }
    }

    struct Credentials {
        let serverUfrag: String
        let clientUfrag: String
        let serverPwd: String
    }

    enum Event {
        case path(id: String, reason: String, rttMs: Double)
        case lost
        case recovered
    }

    private enum Carrier {
        case udp(Endpoint)
        case webSocket(WebSocketLink)
    }

    private static let maxHeld = 8
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.paths", qos: .userInteractive)
    private let credentials: Credentials
    private let onEvent: (Event) -> Void
    private var carriers: [Carrier] = []
    private var selector: PathSelector
    private var inner: Int32 = -1       // loopback side, towards WebRTC
    private var outer: Int32 = -1       // network side, shared by all UDP paths
    private var sources: [DispatchSourceProtocol] = []
    private var stopped = false
    // WebRTC checks from several local addresses at once, so answers go back to whoever asked.
    private var askers: [Data: Endpoint] = [:]
    private var askerOrder: [Data] = []
    private var peers: [Endpoint] = []
    private var mediaPeer: Endpoint?
    private var held: [Data] = []
    private var lastMedia: Data?
    private var buffer = [UInt8](repeating: 0, count: 65535)

    init?(paths: [Path], credentials: Credentials, onEvent: @escaping (Event) -> Void) {
        self.credentials = credentials
        self.onEvent = onEvent
        var links: [(id: String, isFallback: Bool, isOpen: Bool)] = []
        for path in paths {
            guard let address = Endpoint(path.udp) else { continue }
            links.append((path.id, false, true))
            carriers.append(.udp(address))
        }
        for path in paths {
            guard let raw = path.wss, let url = URL(string: raw), ["wss", "ws"].contains(url.scheme) else { continue }
            links.append((path.id + "-443", true, false))
            carriers.append(.webSocket(WebSocketLink(url: url, queue: queue)))
        }
        selector = PathSelector(links: links, now: Self.nowMs())
        guard !links.isEmpty else { return nil }
    }

    /// Returns the loopback port WebRTC should use as its only remote candidate.
    func start() -> UInt16? {
        inner = Self.bindUDP(INADDR_LOOPBACK)
        outer = Self.bindUDP(INADDR_ANY)
        guard inner >= 0, outer >= 0, let port = Self.localPort(inner) else {
            stop()
            return nil
        }
        listen(inner) { [weak self] data, from in self?.fromWebRTC(data, from) }
        listen(outer) { [weak self] data, from in
            guard let self = self else { return }
            let link = self.carriers.firstIndex { if case .udp(from) = $0 { return true } else { return false } }
            if let link = link { self.fromNetwork(data, link: link) }
        }
        for (i, carrier) in carriers.enumerated() {
            guard case let .webSocket(link) = carrier else { continue }
            link.onOpen = { [weak self] open in
                guard let self = self, !self.stopped else { return }
                self.selector.setOpen(i, open)
                if open { self.tick() }
            }
            link.onMessage = { [weak self] in self?.fromNetwork($0, link: i) }
            queue.async { link.connect() }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        sources.append(timer)
        return port
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            sources.forEach { $0.cancel() }     // each read source closes its own descriptor
            sources = []
            for case let .webSocket(link) in carriers { link.close() }
        }
    }

    // MARK: - Packets

    private func fromWebRTC(_ data: Data, _ from: Endpoint) {
        if STUN.isMessage(data) {
            if !peers.contains(from), peers.count < 16 { peers.append(from) }
            if let tx = STUN.transactionId(data), askers.updateValue(from, forKey: tx) == nil {
                askerOrder.append(tx)
                if askerOrder.count > 64 { askers[askerOrder.removeFirst()] = nil }
            }
        } else {
            mediaPeer = from
            lastMedia = data
        }
        if let current = selector.current {
            send(data, link: current)
            return
        }
        // No path is known to work yet: try all of them, and repeat on whichever answers first,
        // because WebRTC only asks a few times.
        held.append(data)
        if held.count > Self.maxHeld { held.removeFirst() }
        for i in carriers.indices { send(data, link: i) }
    }

    private func fromNetwork(_ data: Data, link: Int) {
        guard !stopped else { return }
        let now = Self.nowMs()
        let hadPath = selector.current != nil
        let event = selector.inbound(link, now: now)
        if !hadPath, selector.current != nil {
            // The first answer shows this path works. What WebRTC asked before may have been lost.
            held.forEach { send($0, link: link) }
            held = []
        }
        let tx = STUN.isResponse(data) ? STUN.transactionId(data) : nil
        let isOurs = tx.map { selector.probeAnswered($0, now: now) } == true
        report(event)
        if isOurs { return }
        if let tx = tx, let asker = askers[tx] {
            Self.send(inner, data, to: asker)
        } else if let peer = mediaPeer {
            Self.send(inner, data, to: peer)
        } else {
            peers.forEach { Self.send(inner, data, to: $0) }
        }
    }

    private func send(_ data: Data, link: Int) {
        switch carriers[link] {
        case let .udp(address): Self.send(outer, data, to: address)
        case let .webSocket(ws): ws.send(data)
        }
    }

    private func tick() {
        guard !stopped else { return }
        let now = Self.nowMs()
        for link in selector.dueProbes(now: now) {
            let (tx, packet) = STUN.check(username: "\(credentials.serverUfrag):\(credentials.clientUfrag)", password: credentials.serverPwd)
            selector.probeSent(tx, link: link, now: now)
            send(packet, link: link)
        }
        report(selector.tick(now: now))
    }

    private func report(_ event: PathSelector.Event?) {
        switch event {
        case nil: break
        case .lost: onEvent(.lost)
        case .recovered: onEvent(.recovered)
        case let .selected(link, reason):
            // The relay sends the peer's media to whoever sent media last. Repeating one packet moves
            // the return direction at once even while we are silent; the peer discards the duplicate.
            if let media = lastMedia { send(media, link: link) }
            onEvent(.path(id: selector.links[link].id, reason: reason, rttMs: selector.links[link].rtt ?? 0))
        }
    }

    // MARK: - Sockets

    static func nowMs() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    private func listen(_ fd: Int32, _ handle: @escaping (Data, Endpoint) -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self = self, !self.stopped else { return }
            while true {
                var from = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &self.buffer, self.buffer.count, 0, $0, &length) }
                }
                guard n > 0 else { return }
                handle(Data(self.buffer[0..<n]), Endpoint(from))
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        sources.append(source)
    }

    private static func bindUDP(_ address: UInt32) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }
        // A full-screen keyframe is a burst of over a hundred packets.
        var size: Int32 = 2 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var local = Endpoint(ip: address, port: 0).raw
        let ok = withUnsafePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if ok != 0 { close(fd); return -1 }
        return fd
    }

    private static func localPort(_ fd: Int32) -> UInt16? {
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return ok == 0 ? Endpoint(local).port : nil
    }

    private static func send(_ fd: Int32, _ data: Data, to address: Endpoint) {
        var to = address.raw
        data.withUnsafeBytes { bytes in
            _ = withUnsafePointer(to: &to) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// One datagram per binary message over port 443. Reconnects by itself while the call lasts.
private final class WebSocketLink: NSObject, URLSessionWebSocketDelegate {
    private static let maxQueued = 64 * 1024
    private let url: URL
    private let queue: DispatchQueue
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var queued = 0
    private var closed = false
    var onOpen: ((Bool) -> Void)?
    var onMessage: ((Data) -> Void)?

    init(url: URL, queue: DispatchQueue) {
        self.url = url
        self.queue = queue
        super.init()
        let operations = OperationQueue()
        operations.underlyingQueue = queue
        operations.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: operations)
    }

    func connect() {
        guard !closed else { return }
        let task = session.webSocketTask(with: url)
        self.task = task
        queued = 0
        task.resume()
        receive(task)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        if task === webSocketTask { onOpen?(true) }
    }

    /// Behaves like a full UDP queue: what does not fit is dropped instead of delaying everything after it.
    func send(_ data: Data) {
        guard let task = task, queued < Self.maxQueued else { return }
        queued += data.count
        task.send(.data(data)) { [weak self] error in
            self?.queue.async {
                guard let self = self, self.task === task else { return }
                self.queued -= data.count
                if error != nil { self.dropped(task) }
            }
        }
    }

    func close() {
        closed = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session.invalidateAndCancel()
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            self?.queue.async {
                guard let self = self, self.task === task else { return }
                switch result {
                case let .success(message):
                    if case let .data(data) = message { self.onMessage?(data) }
                    self.receive(task)
                case .failure: self.dropped(task)
                }
            }
        }
    }

    private func dropped(_ task: URLSessionWebSocketTask) {
        guard self.task === task, !closed else { return }
        self.task = nil
        task.cancel()
        onOpen?(false)
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connect() }
    }
}

/// The few parts of STUN (RFC 8489) and ICE (RFC 8445) needed to check a path.
package enum STUN {
    private static let cookie: [UInt8] = [0x21, 0x12, 0xA4, 0x42]

    package static func isMessage(_ data: Data) -> Bool {
        data.count >= 20 && data[data.startIndex] & 0xC0 == 0 && data.dropFirst(4).prefix(4).elementsEqual(cookie)
    }

    package static func isResponse(_ data: Data) -> Bool {
        isMessage(data) && data[data.startIndex] == 0x01 && data[data.startIndex + 1] == 0x01
    }

    package static func transactionId(_ data: Data) -> Data? {
        isMessage(data) ? Data(data.dropFirst(8).prefix(12)) : nil
    }

    package static func check(username: String, password: String) -> (Data, Data) {
        let tx = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        var message = Data([0x00, 0x01, 0x00, 0x00]) + cookie + tx
        func append(_ type: UInt16, _ value: Data) {
            message.append(contentsOf: [UInt8(type >> 8), UInt8(type & 0xFF), UInt8(value.count >> 8), UInt8(value.count & 0xFF)])
            message.append(value)
            while message.count % 4 != 0 { message.append(0) }
        }
        func setLength(adding extra: Int) {
            let length = message.count - 20 + extra
            message[2] = UInt8(length >> 8)
            message[3] = UInt8(length & 0xFF)
        }
        append(0x0006, Data(username.utf8))
        append(0x0024, Data([0x6E, 0x00, 0x1E, 0xFF]))
        append(0x802A, tx.prefix(8))
        setLength(adding: 24)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: Data(password.utf8)))
        append(0x0008, Data(mac))
        setLength(adding: 8)
        let crc = crc32(message) ^ 0x5354_554E
        append(0x8028, Data([UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF)]))
        return (tx, message)
    }

    package static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { c, _ in c & 1 == 1 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
        }
    }
}

/// An IPv4 address and port, comparable and usable as a dictionary key.
struct Endpoint: Hashable {
    var ip: UInt32
    var port: UInt16

    init(ip: UInt32, port: UInt16) {
        self.ip = ip
        self.port = port
    }

    init(_ a: sockaddr_in) {
        self.init(ip: UInt32(bigEndian: a.sin_addr.s_addr), port: UInt16(bigEndian: a.sin_port))
    }

    init?(_ text: String) {
        let parts = text.split(separator: ":")
        var address = in_addr()
        guard parts.count == 2, let port = UInt16(parts[1]), port > 0, inet_pton(AF_INET, String(parts[0]), &address) == 1 else { return nil }
        self.init(ip: UInt32(bigEndian: address.s_addr), port: port)
    }

    var raw: sockaddr_in {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = ip.bigEndian
        a.sin_port = port.bigEndian
        return a
    }
}

/// The parts of an SDP offer/answer pair the path layer needs.
package enum PathSDP {
    package static func attribute(_ name: String, in sdp: String) -> String? {
        lines(sdp).first { $0.hasPrefix("a=\(name):") }.map { String($0.dropFirst(name.count + 3)) }
    }

    /// UDP host candidates of an answer. A gateway that does not list paths still names its relay here.
    package static func hosts(in answer: String) -> [String] {
        var seen: [String] = []
        for line in lines(answer) where line.hasPrefix("a=candidate:") {
            let f = line.split(separator: " ").map(String.init)
            guard f.count >= 8, f[2].lowercased() == "udp", f[7] == "host", Endpoint("\(f[4]):\(f[5])") != nil else { continue }
            if !seen.contains("\(f[4]):\(f[5])") { seen.append("\(f[4]):\(f[5])") }
        }
        return seen
    }

    /// The same answer with a loopback port as the only way to reach the peer.
    package static func pointing(_ answer: String, to port: UInt16) -> String {
        var out: [String] = [], placed = false
        for line in lines(answer) {
            if line.hasPrefix("m=") { placed = false }
            if line.hasPrefix("a=candidate:") {
                if !placed { out.append("a=candidate:1 1 udp 2130706431 127.0.0.1 \(port) typ host") }
                placed = true
            } else if !line.hasPrefix("a=end-of-candidates") {
                out.append(line)
            }
        }
        return out.joined(separator: "\r\n") + "\r\n"
    }

    private static func lines(_ sdp: String) -> [String] {
        sdp.split(whereSeparator: \.isNewline).map(String.init)
    }
}
