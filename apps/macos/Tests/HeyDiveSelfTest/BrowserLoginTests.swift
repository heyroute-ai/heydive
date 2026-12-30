import Darwin
import Foundation
import HeyDiveCore

/// Stands in for the site: answers the code exchange once per queued body.
private final class FakeSite {
    let base: String
    private(set) var bodies: [[String: Any]] = []
    private let fd: Int32
    private let answer: String

    init(answer: String) {
        self.answer = answer
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(fd, $0, size)
                _ = listen(fd, 4)
                _ = getsockname(fd, $0, &size)
            }
        }
        base = "http://127.0.0.1:\(UInt16(bigEndian: addr.sin_port))"
        Thread.detachNewThread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 8192)
                while true {
                    let n = recv(c, &buf, buf.count, 0)
                    guard n > 0 else { break }
                    data.append(contentsOf: buf[0..<n])
                    if let end = data.range(of: Data("\r\n\r\n".utf8)),
                       let body = try? JSONSerialization.jsonObject(with: data[end.upperBound...]) as? [String: Any] {
                        bodies.append(body)
                        break
                    }
                }
                let text = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n\(answer)"
                _ = Array(text.utf8).withUnsafeBytes { send(c, $0.baseAddress, $0.count, 0) }
                Darwin.close(c)
            }
        }
    }

    func stop() { Darwin.close(fd) }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private let browser = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

/// Runs the main loop until `done`, because results arrive on the main queue.
private func wait(_ seconds: TimeInterval = 5, until done: () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
}

private func visit(_ url: String) -> (status: Int, location: String) {
    var result: (Int, String)?
    browser.dataTask(with: URL(string: url)!) { _, response, _ in
        let http = response as? HTTPURLResponse
        result = (http?.statusCode ?? 0, http?.value(forHTTPHeaderField: "Location") ?? "")
    }.resume()
    wait { result != nil }
    return result ?? (0, "")
}

func runBrowserLoginTests(_ expect: @escaping (Bool, String) -> Void) {
    func begin(_ site: FakeSite) -> (BrowserLogin, [String: String], () -> BrowserLogin.Outcome?) {
        var outcome: BrowserLogin.Outcome?
        let login = BrowserLogin(site: site.base, device: "书房+ Mac&x=1")
        expect(login.start { outcome = $0 }, "login must find a free port")
        let page = login.url!.absoluteString
        expect(page.hasPrefix("\(site.base)/console/connect/heydive#"), "login page must be on the site: \(page)")
        var parts = URLComponents()
        parts.percentEncodedQuery = String(page.split(separator: "#", maxSplits: 1)[1])
        let items = Dictionary(uniqueKeysWithValues: (parts.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        return (login, items, { outcome })
    }

    // The whole trip: only the right state is accepted, the code is exchanged once with the verifier.
    let site = FakeSite(answer: #"{"success":true,"data":{"key":"sk-test"}}"#)
    let (login, items, outcome) = begin(site)
    let callback = "http://127.0.0.1:\(items["port"] ?? "")/callback"
    expect(items["device"] == "书房+ Mac&x=1", "device name must survive encoding: \(items)")
    expect(items["state"]?.count == 43 && items["challenge"]?.count == 43 && items.count == 4, "login link must carry state and challenge only")
    expect(visit("http://127.0.0.1:\(items["port"] ?? "")/favicon.ico").status == 404, "other paths are not served")
    expect(visit("\(callback)?code=evil&state=wrong").status == 400 && outcome() == nil, "a wrong state must be ignored")
    expect(site.bodies.isEmpty, "a wrong state must not reach the site")
    let good = visit("\(callback)?code=abc&state=\(items["state"]!)")
    expect(good.status == 302 && good.location == "\(site.base)/console/connect/heydive#done", "the browser must end on the site: \(good)")
    wait { outcome() != nil }
    expect(outcome() == .success(apiKey: "sk-test"), "login must return the key")
    expect(site.bodies.count == 1 && site.bodies[0]["code"] as? String == "abc", "the code must be exchanged once")
    expect((site.bodies.first?["verifier"] as? String)?.count == 43 && !login.url!.absoluteString.contains(site.bodies.first?["verifier"] as? String ?? "#"),
           "the verifier must stay out of the link")
    wait(1) { visit(callback).status == 0 }
    expect(visit(callback).status == 0, "the port must close afterwards")
    site.stop()

    // Refused in the browser.
    let quiet = FakeSite(answer: "{}")
    let (_, refused, refusal) = begin(quiet)
    let back = visit("http://127.0.0.1:\(refused["port"]!)/callback?error=cancelled&state=\(refused["state"]!)")
    wait { refusal() != nil }
    expect(back.location.hasSuffix("#cancelled") && refusal() == .cancelled && quiet.bodies.isEmpty, "refusing must cancel without an exchange")

    // Cancelled in the app.
    let (dropped, link, drop) = begin(quiet)
    dropped.cancel()
    wait { drop() != nil }
    expect(drop() == .cancelled, "cancel must report once")
    wait(1) { visit("http://127.0.0.1:\(link["port"]!)/callback").status == 0 }
    expect(visit("http://127.0.0.1:\(link["port"]!)/callback").status == 0, "cancel must close the port")
    quiet.stop()

    // The site's own words reach the user.
    let expired = FakeSite(answer: #"{"success":false,"message":"本次登录已过期"}"#)
    let (_, late, failure) = begin(expired)
    let end = visit("http://127.0.0.1:\(late["port"]!)/callback?code=abc&state=\(late["state"]!)")
    wait { failure() != nil }
    expect(end.location.hasSuffix("#failed") && failure() == .failed("本次登录已过期"), "the reason must be passed on")
    expired.stop()
}
