import CryptoKit
import Darwin
import Foundation
import Security

/// Signs in through the user's browser (RFC 8252: loopback redirect with PKCE).
///
/// The site sends a one-time code to a port on this computer. Only the holder of `verifier`, which
/// never leaves this process until the exchange, can turn that code into an API key.
public final class BrowserLogin {
    public enum Outcome: Equatable {
        case success(apiKey: String)
        case cancelled
        /// Text for the user.
        case failed(String)
    }

    public static let page = "/console/connect/heydive"
    private static let timeout: TimeInterval = 600

    private let site: String
    private let device: String
    private let state = BrowserLogin.randomValue()
    private let verifier = BrowserLogin.randomValue()
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var answered = false
    private var completion: ((Outcome) -> Void)?

    /// The page to open. Set once `start` has returned true.
    public private(set) var url: URL?

    public init(site: String, device: String) {
        self.site = site
        self.device = device
    }

    /// Listens on 127.0.0.1 and calls `completion` once, on the main queue. Returns false if no port is free.
    public func start(completion: @escaping (Outcome) -> Void) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, size) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else {
            Darwin.close(fd)
            return false
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var parts = URLComponents()
        parts.queryItems = [
            URLQueryItem(name: "port", value: String(UInt16(bigEndian: addr.sin_port))),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "device", value: String(device.prefix(40)))
        ]
        // After the "#", so none of it reaches server logs. "+" would be read back as a space.
        let fragment = (parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        url = URL(string: "\(site)\(Self.page)#\(fragment)")
        lock.withLock {
            self.listener = fd
            self.completion = completion
        }
        Thread.detachNewThread { [self] in acceptLoop(fd) }
        return true
    }

    public func cancel() { finish(.cancelled) }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func randomValue() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        return base64URL(Data(bytes))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func finish(_ outcome: Outcome) {
        let done: ((Outcome) -> Void)? = lock.withLock {
            listener = -1
            defer { completion = nil }
            return completion
        }
        if let done { DispatchQueue.main.async { done(outcome) } }
    }

    private var isListening: Bool { lock.withLock { listener >= 0 } }

    private func acceptLoop(_ fd: Int32) {
        defer { Darwin.close(fd) }
        let deadline = Date().addingTimeInterval(Self.timeout)
        while isListening {
            if Date() >= deadline {
                finish(.failed("登录等待超时，请重新点击登录。"))
                return
            }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 250) > 0 else { continue }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { continue }
            // Browsers open spare connections that stay silent, so one must not hold up the next.
            Thread.detachNewThread { [self] in
                serve(client)
                Darwin.close(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var request = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = recv(client, &chunk, chunk.count, 0)
            guard n > 0, request.count < 16384 else { return }
            request.append(contentsOf: chunk[0..<n])
        }
        let line = String(decoding: request, as: UTF8.self).prefix { $0 != "\r\n" && $0 != "\r" && $0 != "\n" }.split(separator: " ")
        guard line.count >= 2, line[0] == "GET",
              let target = URLComponents(string: String(line[1])), target.path == "/callback" else {
            reply(client, "404 Not Found")
            return
        }
        func value(_ name: String) -> String? { target.queryItems?.first { $0.name == name }?.value }
        guard value("state") == state else {
            reply(client, "400 Bad Request")
            return
        }
        let first: Bool = lock.withLock {
            defer { answered = true }
            return !answered && listener >= 0
        }
        guard first else {
            reply(client, "409 Conflict")
            return
        }
        guard let code = value("code"), !code.isEmpty else {
            redirect(client, to: "cancelled")
            finish(.cancelled)
            return
        }
        let outcome = exchange(code)
        if case .success = outcome { redirect(client, to: "done") } else { redirect(client, to: "failed") }
        finish(outcome)
    }

    private func reply(_ client: Int32, _ status: String, _ header: String = "") {
        let text = "HTTP/1.1 \(status)\r\n\(header)Content-Length: 0\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        _ = Array(text.utf8).withUnsafeBytes { send(client, $0.baseAddress, $0.count, 0) }
    }

    /// Back to the site, which also takes the code out of the address bar.
    private func redirect(_ client: Int32, to result: String) {
        reply(client, "302 Found", "Location: \(site)\(Self.page)#\(result)\r\n")
    }

    private func exchange(_ code: String) -> Outcome {
        guard let url = URL(string: "\(site)/api/heydive/connect/exchange"),
              let body = try? JSONSerialization.data(withJSONObject: ["code": code, "verifier": verifier]) else {
            return .failed("登录没有完成，请重试。")
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("HeyDive/\(HeyDiveConfigStore.version)", forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        request.httpBody = body
        // The code works once, so a second try only helps when the first never got through.
        for _ in 0..<2 {
            let answered = DispatchSemaphore(value: 0)
            var data: Data?
            URLSession.shared.dataTask(with: request) { body, _, _ in
                data = body
                answered.signal()
            }.resume()
            answered.wait()
            guard let data else { continue }
            let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if answer?["success"] as? Bool == true,
               let key = (answer?["data"] as? [String: Any])?["key"] as? String, key.hasPrefix("sk-") {
                return .success(apiKey: key)
            }
            let message = answer?["message"] as? String ?? ""
            return .failed(message.isEmpty ? "登录没有完成，请重试。" : message)
        }
        return .failed("网络连接失败，请检查网络后重试。")
    }
}
