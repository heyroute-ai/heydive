import Foundation
import HeyDiveMediaTransport

/// One simulated link: answers checks after `rtt` ms unless it is cut.
private struct SimLink {
    var rtt: Double
    var fallback = false
    var cuts: [ClosedRange<Double>] = []
    /// Every n-th packet is lost.
    var loseEvery = 0
    func isCut(_ t: Double) -> Bool { cuts.contains { $0.contains(t) } }
}

private struct SimResult {
    var events: [(at: Double, event: PathSelector.Event)] = []
    var current: Int?
    var switches = 0
    var probes = 0
    func selections() -> [Int] { events.compactMap { if case let .selected(link, _) = $0.event { return link } else { return nil } } }
    func time(of link: Int, after t: Double = 0) -> Double? {
        events.first { if case .selected(link, _) = $0.event { return $0.at >= t } else { return false } }?.at
    }
    var lostAt: [Double] { events.filter { $0.event == .lost }.map(\.at) }
}

/// Runs the selector on a virtual clock, with peer media flowing over the selected link.
private func simulate(_ links: [SimLink], until end: Double) -> SimResult {
    var s = PathSelector(links: links.enumerated().map { ("l\($0.offset)", $0.element.fallback, true) }, now: 0)
    var pending: [(at: Double, link: Int, tx: Data?)] = [], out = SimResult(), sent = 0
    var t = 0.0
    while t <= end {
        for p in pending.filter({ $0.at <= t }) where !links[p.link].isCut(t) {
            if let e = s.inbound(p.link, now: t) { out.events.append((t, e)) }
            if let tx = p.tx { _ = s.probeAnswered(tx, now: t) }
        }
        pending.removeAll { $0.at <= t }
        for i in s.dueProbes(now: t) {
            sent += 1
            out.probes += 1
            let tx = Data("\(sent)".utf8)
            s.probeSent(tx, link: i, now: t)
            if links[i].isCut(t) || (links[i].loseEvery > 0 && sent % links[i].loseEvery == 0) { continue }
            pending.append((t + links[i].rtt, i, tx))
        }
        if let cur = s.current, Int(t) % 100 == 0, !links[cur].isCut(t) { pending.append((t + links[cur].rtt / 2, cur, nil)) }
        if let e = s.tick(now: t) { out.events.append((t, e)) }
        t += 50
    }
    out.current = s.current
    out.switches = s.switches
    return out
}

func runPathSelectorTests(_ expect: (Bool, String) -> Void) {
    let day = 60_000.0
    var r = simulate([SimLink(rtt: 200), SimLink(rtt: 300), SimLink(rtt: 220, fallback: true)], until: day)
    expect(r.current == 0 && r.switches == 0 && r.lostAt.isEmpty, "healthy links: the first and best one stays selected")
    expect(r.probes < 400, "checks stay cheap on an idle call (\(r.probes) in a minute)")

    r = simulate([SimLink(rtt: 300), SimLink(rtt: 150, cuts: [0...600])], until: day)
    expect(r.selections() == [0, 1] && (r.time(of: 1) ?? .infinity) < 3000, "a clearly better link that appears late is taken early in the call")

    r = simulate([SimLink(rtt: 200, cuts: [20_000...day]), SimLink(rtt: 260)], until: day)
    let moved = r.time(of: 1, after: 20_000) ?? .infinity
    expect(moved < 21_300 && r.lostAt.isEmpty, "a dying link is left within 1.3 s (\(moved - 20_000) ms)")

    r = simulate([SimLink(rtt: 200, cuts: [20_000...22_000]), SimLink(rtt: 210)], until: day)
    expect(r.switches == 1 && r.current == 1, "after a short outage the call does not bounce back to a link that is no better")

    let flaky = stride(from: 5_000.0, to: day, by: 10_000).map { $0...($0 + 3_000) }
    r = simulate([SimLink(rtt: 150, cuts: flaky), SimLink(rtt: 300)], until: day)
    expect(r.switches <= 5 && r.current == 1, "a fast link that keeps dying is given up (\(r.switches) switches)")

    r = simulate([SimLink(rtt: 200, cuts: [0...day]), SimLink(rtt: 200, cuts: [0...day]), SimLink(rtt: 250, fallback: true)], until: day)
    expect(r.selections() == [2], "with UDP blocked the call runs over port 443")

    r = simulate([SimLink(rtt: 260, cuts: [0...900]), SimLink(rtt: 200, fallback: true)], until: day)
    expect(r.current == 0, "UDP is preferred over port 443 when both work")

    r = simulate([SimLink(rtt: 200, loseEvery: 9), SimLink(rtt: 205, loseEvery: 7)], until: day)
    expect(r.switches <= 1, "similar lossy links do not make the call flap (\(r.switches))")

    r = simulate([SimLink(rtt: 200, cuts: [20_000...40_000]), SimLink(rtt: 260, cuts: [20_000...40_000])], until: day)
    expect(r.lostAt.count == 1 && (23_800...24_300).contains(r.lostAt.first ?? 0), "losing every link is reported once, after 4 s (\(r.lostAt))")
    expect(r.events.last.map { $0.event == .recovered || $0.at > 40_000 } == true, "links that come back are noticed")
}

func runStunTests(_ expect: (Bool, String) -> Void) {
    // RFC 5769 section 2.1 uses other attributes, so check the primitives the message is built from.
    expect(STUN.crc32(Data("123456789".utf8)) == 0xCBF4_3926, "CRC-32 check value")
    let (tx, packet) = STUN.check(username: "srv:cli", password: "pwd")
    expect(STUN.isMessage(packet) && !STUN.isResponse(packet) && STUN.transactionId(packet) == tx, "a check is a STUN request with its own id")
    expect(Int(packet[2]) << 8 | Int(packet[3]) == packet.count - 20 && packet.count % 4 == 0, "the length field covers all attributes")

    let answer = "v=0\r\na=ice-ufrag:u\r\na=ice-pwd:p\r\nm=audio 9 X\r\na=candidate:7 1 udp 1 45.62.125.152 20001 typ host ufrag u\r\na=candidate:71 1 udp 1 191.222.217.115 21001 typ host\r\na=end-of-candidates\r\nm=video 9 X\r\na=candidate:7 1 udp 1 45.62.125.152 20001 typ host\r\na=mid:1\r\n"
    expect(PathSDP.attribute("ice-pwd", in: answer) == "p", "reads the ICE password")
    expect(PathSDP.hosts(in: answer) == ["45.62.125.152:20001", "191.222.217.115:21001"], "reads each relay address once")
    let local = PathSDP.pointing(answer, to: 5000)
    expect(local.components(separatedBy: "127.0.0.1 5000 typ host").count == 3 && !local.contains("45.62"), "one loopback candidate per section")
    expect(local.contains("a=mid:1\r\n") && !local.contains("end-of-candidates"), "other lines are kept")
}
