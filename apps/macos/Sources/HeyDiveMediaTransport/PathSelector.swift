import Foundation

/// Decides which link carries the media. Pure state machine on a caller-supplied clock (ms), so the
/// timing rules can be tested without sockets. `path_mux.rs` on Windows implements the same rules.
///
/// Every link is checked end to end (through the relay to the provider), so "alive" means the call
/// really works over it, not merely that a server answered.
public struct PathSelector {
    public struct Link {
        public let id: String
        /// Port 443 over TCP: works almost everywhere but queues behind lost packets, so UDP wins when close.
        public let isFallback: Bool
        public var isOpen: Bool
        public fileprivate(set) var lastInbound: Double?
        public fileprivate(set) var rtt: Double?
        fileprivate var outcomes: [Bool] = []
        /// Grows each time the call had to flee this link, so it does not keep coming back to a flaky one.
        fileprivate var distrust = 0.0
        fileprivate var lastProbe = -Double.infinity

        fileprivate var score: Double? {
            guard isOpen, let rtt = rtt, outcomes.count >= 3 else { return nil }
            let lost = Double(outcomes.filter { !$0 }.count) / Double(outcomes.count)
            return rtt + 400 * lost + (isFallback ? 150 : 0) + distrust
        }

        fileprivate mutating func record(_ answered: Bool) {
            outcomes.append(answered)
            if outcomes.count > 10 { outcomes.removeFirst() }
        }
    }

    public enum Event: Equatable {
        case selected(link: Int, reason: String)
        /// Nothing answers on any link any more; only a new session can help.
        case lost
        /// Something answers again after `lost`.
        case recovered
    }

    static let warmup = 3000.0          // probe fast and settle on the best link early in the call
    static let fastProbe = 200.0
    static let slowProbe = 1000.0
    static let probeTimeout = 1500.0
    static let suspectAfter = 400.0
    static let stalledAfter = 900.0
    static let lostAfter = 4000.0
    static let betterBy = 40.0

    public private(set) var links: [Link]
    public private(set) var current: Int?
    public private(set) var switches = 0
    private let startedAt: Double
    private var inFlight: [Data: (link: Int, at: Double)] = [:]
    private var better: (link: Int, since: Double)?
    private var reportedLost = false

    public init(links: [(id: String, isFallback: Bool, isOpen: Bool)], now: Double) {
        self.links = links.map { Link(id: $0.id, isFallback: $0.isFallback, isOpen: $0.isOpen) }
        startedAt = now
    }

    public mutating func setOpen(_ link: Int, _ open: Bool) {
        links[link].isOpen = open
        if open { links[link].lastProbe = -.infinity }
    }

    /// Links that should send a check now. The caller reports each one with `probeSent`.
    public func dueProbes(now: Double) -> [Int] {
        let quiet = current.flatMap { links[$0].lastInbound }.map { now - $0 } ?? .infinity
        let interval = now - startedAt < Self.warmup || quiet >= Self.suspectAfter ? Self.fastProbe : Self.slowProbe
        return links.indices.filter { links[$0].isOpen && now - links[$0].lastProbe >= interval }
    }

    public mutating func probeSent(_ txId: Data, link: Int, now: Double) {
        inFlight[txId] = (link, now)
        links[link].lastProbe = now
    }

    /// Returns true when the response answers one of our own checks and must not reach WebRTC.
    public mutating func probeAnswered(_ txId: Data, now: Double) -> Bool {
        guard let probe = inFlight.removeValue(forKey: txId) else { return false }
        let sample = now - probe.at
        let previous = links[probe.link].rtt
        links[probe.link].rtt = previous.map { $0 * 0.75 + sample * 0.25 } ?? sample
        if !links[probe.link].outcomes.contains(true) {
            // This link just came up: what was lost before that says nothing about it.
            links[probe.link].outcomes = []
            inFlight = inFlight.filter { $0.value.link != probe.link || $0.value.at > probe.at }
        }
        links[probe.link].record(true)
        return true
    }

    public mutating func inbound(_ link: Int, now: Double) -> Event? {
        links[link].lastInbound = now
        if current == nil { return select(link, "first") }
        guard reportedLost else { return nil }
        reportedLost = false
        return .recovered
    }

    public mutating func tick(now: Double) -> Event? {
        for (txId, probe) in inFlight where now - probe.at >= Self.probeTimeout {
            inFlight[txId] = nil
            links[probe.link].record(false)
        }
        let newest = links.compactMap(\.lastInbound).max() ?? startedAt
        if now - newest >= Self.lostAfter {
            defer { reportedLost = true }
            return reportedLost ? nil : .lost
        }
        guard let cur = current else { return nil }

        let quiet = now - (links[cur].lastInbound ?? startedAt)
        if quiet >= Self.stalledAfter || !links[cur].isOpen {
            let alive = links.indices.filter { i in
                i != cur && links[i].isOpen && links[i].lastInbound.map { now - $0 < 500 } == true
            }
            if let next = alive.min(by: { (links[$0].score ?? 1e6) < (links[$1].score ?? 1e6) }) {
                links[cur].distrust += 100
                return select(next, "stalled")
            }
            return nil
        }

        let ranked = links.indices.compactMap { i in links[i].score.map { (i, $0) } }.min { $0.1 < $1.1 }
        guard let best = ranked, best.0 != cur, let mine = links[cur].score, best.1 + Self.betterBy < mine else {
            better = nil
            return nil
        }
        if better?.link != best.0 { better = (best.0, now) }
        let patience = now - startedAt < Self.warmup ? 400.0 : 5000.0
        return now - better!.since >= patience ? select(best.0, "faster") : nil
    }

    private mutating func select(_ link: Int, _ reason: String) -> Event {
        if current != nil { switches += 1 }
        current = link
        better = nil
        return .selected(link: link, reason: reason)
    }
}
