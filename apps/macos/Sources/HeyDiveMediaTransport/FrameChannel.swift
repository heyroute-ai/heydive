import Foundation
import Network

/// One captured desktop frame, already packed as tightly laid out NV12 behind a small header so the
/// media engine can hand it to WebRTC without any image codec in between.
struct PackedFrame {
    /// Header layout (little endian): u32 width, u32 height, f64 capture time (Unix ms), u32 seq, u32 reserved.
    static let headerBytes = 24

    let seq: UInt32
    let bytes: Data
}

/// Pushes captured frames to the media engine page over a loopback WebSocket.
///
/// Flow control is a single credit: the page asks for the next frame once it has painted the last
/// one, and only the newest frame is ever kept. A slow page therefore skips frames instead of
/// lagging behind. A WebSocket is not covered by the same-origin policy, so the page has to present
/// a per-launch token (injected natively, never served over HTTP) before it is sent any pixels.
final class FrameChannel {
    let token = UUID().uuidString + UUID().uuidString
    private let queue = DispatchQueue(label: "ai.heyroute.heydive.frames", qos: .userInteractive)
    private var listener: NWListener?
    private var client: NWConnection?
    private var hasCredit = false
    private var latest: PackedFrame?
    private var sentSeq: UInt32 = 0

    func start(onReady: @escaping (UInt16) -> Void) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        guard let nw = try? NWListener(using: params, on: .any) else { return }
        nw.stateUpdateHandler = { [weak nw] state in
            if case .ready = state, let port = nw?.port?.rawValue {
                DispatchQueue.main.async { onReady(port) }
            }
        }
        nw.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        nw.start(queue: queue)
        listener = nw
    }

    /// Replaces the pending frame; it is sent as soon as the page has room for it.
    func publish(_ frame: PackedFrame) {
        queue.async {
            self.latest = frame
            self.sendIfPossible()
        }
    }

    /// Forgets the last frame so a later session never starts from an old screen.
    func reset() {
        queue.async { self.latest = nil }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self, error == nil, let data = data, data == Data(self.token.utf8) else {
                conn.cancel()
                return
            }
            self.client?.cancel()
            self.client = conn
            self.sentSeq = 0
            self.hasCredit = true
            self.sendIfPossible()
            self.awaitCredit(conn)
        }
    }

    private func awaitCredit(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self = self, self.client === conn else { return }
            guard error == nil, data != nil else {
                self.client = nil
                conn.cancel()
                return
            }
            self.hasCredit = true
            self.sendIfPossible()
            self.awaitCredit(conn)
        }
    }

    private func sendIfPossible() {
        guard hasCredit, let conn = client, let frame = latest, frame.seq != sentSeq else { return }
        hasCredit = false
        sentSeq = frame.seq
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        conn.send(
            content: frame.bytes,
            contentContext: NWConnection.ContentContext(identifier: "frame", metadata: [meta]),
            isComplete: true,
            completion: .contentProcessed { _ in }
        )
    }
}
