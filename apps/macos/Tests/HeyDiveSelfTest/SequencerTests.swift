import Foundation
import HeyDiveCore

/// Thread-safe record of what the sequencer actually ran.
private final class Journal {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

private func cmd(_ id: String, _ type: String = "computer.move") -> CommandSequencer.Command {
    .init(id: id, type: type, payload: [:])
}

func runSequencerTests(_ expect: (Bool, String) -> Void) {
    // Batches run in arrival order even when an early one is slow.
    do {
        let seq = CommandSequencer(), log = Journal(), done = DispatchSemaphore(value: 0)
        for b in 0..<20 {
            seq.submit([cmd("\(b).0"), cmd("\(b).1")]) { c in
                if b % 5 == 0 { c.token.sleep(0.01) }
                log.add(c.id)
                return true
            } completion: { _ in done.signal() }
        }
        for _ in 0..<20 { _ = done.wait(timeout: .now() + 3) }
        expect(log.all == (0..<20).flatMap { ["\($0).0", "\($0).1"] }, "batches must run strictly in arrival order")
    }

    // Emergency stop interrupts a running wait, drops the rest, never acks, and releases keys last.
    do {
        let seq = CommandSequencer(), log = Journal()
        let running = DispatchSemaphore(value: 0), cleaned = DispatchSemaphore(value: 0)
        seq.submit([cmd("sleep"), cmd("click")]) { c in
            log.add(c.id)
            running.signal()
            c.token.sleep(3)
            return true
        } completion: { _ in log.add("ack") }
        seq.submit([cmd("later")]) { c in log.add(c.id); return true } completion: { _ in log.add("ack") }
        _ = running.wait(timeout: .now() + 1)
        let t0 = Date()
        seq.cancelAll { log.add("released"); cleaned.signal() }
        let finished = cleaned.wait(timeout: .now() + 1) == .success
        expect(finished && Date().timeIntervalSince(t0) < 0.1, "emergency stop must take effect within 100 ms")
        expect(log.all == ["sleep", "released"], "nothing may run or be acknowledged after an emergency stop, got \(log.all)")

        let again = DispatchSemaphore(value: 0)
        seq.submit([cmd("next")]) { _ in true } completion: { r in
            if r.first?.outcome == .succeeded { again.signal() }
        }
        expect(again.wait(timeout: .now() + 1) == .success, "the sequencer must keep working for the next session")
    }

    // Selective cancel: only waiting annotations go, everything else still runs and is reported.
    do {
        let seq = CommandSequencer(), log = Journal()
        let running = DispatchSemaphore(value: 0), hold = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        var outcomes: [CommandSequencer.Outcome] = []
        seq.submit([cmd("a", "computer.box"), cmd("b", "computer.box"), cmd("c", "computer.click")]) { c in
            log.add(c.id)
            if c.id == "a" { running.signal(); hold.wait() }
            return c.id != "c"
        } completion: { r in outcomes = r.map(\.outcome); done.signal() }
        _ = running.wait(timeout: .now() + 1)
        seq.cancel { _, type, started in !started && type == "computer.box" }
        hold.signal()
        _ = done.wait(timeout: .now() + 1)
        expect(log.all == ["a", "c"], "only the waiting annotation may be dropped, got \(log.all)")
        expect(outcomes == [.succeeded, .cancelled, .failed], "each command must report its own outcome")
    }
}
