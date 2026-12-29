import Foundation

/// Lets a running desktop command be stopped from another thread, including while it waits.
public final class CancelToken {
    private let condition = NSCondition()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    public func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    /// Waits up to `seconds`. Returns `false` as soon as the token is cancelled.
    @discardableResult
    public func sleep(_ seconds: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        condition.lock()
        defer { condition.unlock() }
        while !cancelled {
            if !condition.wait(until: deadline) { return !cancelled }
        }
        return false
    }
}

/// Runs command batches strictly one after another, in arrival order, on one background queue.
/// Anything queued or running can be cancelled at once from any thread.
public final class CommandSequencer {
    public struct Command {
        public let id: String
        public let type: String
        public let payload: [String: Any]
        public let token = CancelToken()

        public init(id: String, type: String, payload: [String: Any]) {
            self.id = id
            self.type = type
            self.payload = payload
        }
    }

    public enum Outcome: Equatable {
        case succeeded, failed, cancelled
    }

    public struct Result {
        public let id: String
        public let type: String
        public let outcome: Outcome
        /// Time from arrival to the start of execution.
        public let queuedMs: Double
    }

    private struct Entry {
        let command: Command
        var started = false
    }

    private let queue = DispatchQueue(label: "ai.heyroute.heydive.commands", qos: .userInteractive)
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var generation = 0

    public init() {}

    /// Queues one batch. `completion` runs on the command queue, and never after `cancelAll`: the
    /// session those results belong to is gone by then.
    public func submit(
        _ batch: [Command],
        execute: @escaping (Command) -> Bool,
        completion: @escaping ([Result]) -> Void
    ) {
        let arrivedAt = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let batchGeneration = generation
        for command in batch { entries[command.id] = Entry(command: command) }
        lock.unlock()

        queue.async {
            var results: [Result] = []
            for command in batch {
                let queuedMs = (ProcessInfo.processInfo.systemUptime - arrivedAt) * 1000
                var outcome = Outcome.cancelled
                if self.begin(command) {
                    let ok = execute(command)
                    outcome = command.token.isCancelled ? .cancelled : (ok ? .succeeded : .failed)
                }
                self.lock.lock()
                self.entries[command.id] = nil
                self.lock.unlock()
                results.append(Result(id: command.id, type: command.type, outcome: outcome, queuedMs: queuedMs))
            }
            self.lock.lock()
            let current = batchGeneration == self.generation
            self.lock.unlock()
            if current { completion(results) }
        }
    }

    private func begin(_ command: Command) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !command.token.isCancelled else { return false }
        entries[command.id]?.started = true
        return true
    }

    /// Cancels the commands `matching` selects; `started` tells whether one is already running.
    public func cancel(where matching: (_ id: String, _ type: String, _ started: Bool) -> Bool) {
        lock.lock()
        let hits = entries.values.filter { matching($0.command.id, $0.command.type, $0.started) }
        lock.unlock()
        hits.forEach { $0.command.token.cancel() }
    }

    /// Emergency stop: interrupts the running command, drops everything queued, then runs `cleanup`
    /// (releasing held keys and buttons) once nothing can press them again.
    public func cancelAll(cleanup: @escaping () -> Void = {}) {
        lock.lock()
        generation += 1
        let all = Array(entries.values)
        lock.unlock()
        all.forEach { $0.command.token.cancel() }
        queue.async(execute: cleanup)
    }
}
