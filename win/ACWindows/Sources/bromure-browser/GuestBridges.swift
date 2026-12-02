import ACWindows
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Glibc

/// A host port the guest dials (`<run>/v.sock_P`) speaking newline-delimited
/// JSON, any number of clients at once, each answered on its own connection
/// (macOS's bridges, over VZVirtioSocketListener).
final class JSONLinePort: @unchecked Sendable {
    typealias Reply = @Sendable ([String: Any]) -> Void
    private let port: Int
    private let name: String
    private let log: (String) -> Void
    private let onMessage: ([String: Any], @escaping Reply) -> Void
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var clients: Set<Int32> = []
    /// The longest message a client may send (a trace event can carry a body).
    private let maxMessage: Int

    init(port: Int, name: String, maxMessage: Int = 256 << 10, log: @escaping (String) -> Void,
         onMessage: @escaping ([String: Any], @escaping Reply) -> Void) {
        self.maxMessage = maxMessage
        self.port = port
        self.name = name
        self.log = log
        self.onMessage = onMessage
    }

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_\(port)")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                lock.withLock { _ = clients.insert(c) }
                let r = Thread { [self] in
                    serve(c)
                    lock.withLock { _ = clients.remove(c) }
                    Glibc.close(c)
                }
                r.name = name + "-client"
                r.start()
            }
        }
        t.name = name
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { for c in clients { Glibc.shutdown(c, Int32(SHUT_RDWR)) } }
    }

    private func serve(_ fd: Int32) {
        let wlock = NSLock()
        let reply: Reply = { obj in
            guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
            data.append(10)
            wlock.withLock {
                data.withUnsafeBytes { p in
                    var off = 0
                    while off < p.count {
                        let n = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                        if n <= 0 { return }
                        off += n
                    }
                }
            }
        }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Glibc.read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > maxMessage { log("\(name): an oversized message; disconnecting"); return }
            while let nl = buf.firstIndex(of: 10) {
                let line = buf[buf.startIndex..<nl]
                buf = Data(buf[(nl + 1)...])
                if let msg = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { onMessage(msg, reply) }
            }
        }
    }
}

/// macOS's LinkSenderBridge (port 5300): the guest's "open in another
/// profile" (the link-sender extension's context menu).
enum LinkSender {
    static func port(log: @escaping (String) -> Void, open: @escaping (String) -> Void) -> JSONLinePort {
        JSONLinePort(port: 5300, name: "link-sender", log: log) { msg, reply in
            guard msg["type"] as? String == "open_in_profile", let s = msg["url"] as? String,
                  let u = URL(string: s), u.scheme == "http" || u.scheme == "https" else { return }
            reply(["type": "open_in_profile_ack", "url": s])
            log("link sender: open \(s) in another profile")
            open(s)
        }
    }
}

/// macOS's PhishingAnalysisBridge (port 5950): the phishing-guard
/// extension's requests, relayed to the analysis server (bromure.io's).
enum PhishingAnalysis {
    static var server: URL {
        ProcessInfo.processInfo.environment["BROMURE_PHISHING_SERVER"].flatMap(URL.init(string:))
            ?? URL(string: "https://bromure.io/api")!
    }

    static func port(log: @escaping (String) -> Void) -> JSONLinePort {
        JSONLinePort(port: 5950, name: "phishing", log: log) { msg, reply in
            guard let type = msg["type"] as? String, let id = msg["requestId"] as? String else { return }
            switch type {
            case "register":
                post("v1/register", body: [:], token: nil, timeout: 10) { status, result in
                    guard status == 200, let result else {
                        reply(["type": "registerResult", "requestId": id, "error": status == nil ? "network_error" : "server_error"])
                        return
                    }
                    var r: [String: Any] = ["type": "registerResult", "requestId": id]
                    r["challenge"] = result["challenge"]
                    r["challengeId"] = result["challengeId"]
                    r["difficulty"] = result["difficulty"]
                    reply(r)
                }
            case "registerSolve":
                let body: [String: Any] = ["challengeId": msg["challengeId"] as? String ?? "", "nonce": msg["nonce"] ?? ""]
                post("v1/register/solve", body: body, token: nil, timeout: 10) { status, result in
                    if status == 200, let token = result?["token"] as? String {
                        reply(["type": "registerResult", "requestId": id, "token": token])
                    } else {
                        reply(["type": "registerResult", "requestId": id,
                               "error": status == nil ? "network_error" : (result?["error"] as? String ?? "solve_failed")])
                    }
                }
            case "analyze":
                guard let payload = msg["payload"] as? [String: Any] else {
                    reply(["type": "analysisResult", "requestId": id, "error": "missing_payload"])
                    return
                }
                log("phishing: analyzing \(payload["domain"] as? String ?? "?")")
                post("v1/analyze", body: payload, token: msg["token"] as? String, timeout: 15) { status, result in
                    let r = result ?? [:]
                    switch status {
                    case 200?:
                        guard let verdict = r["verdict"] as? String else {
                            reply(["type": "analysisResult", "requestId": id, "error": "invalid_server_response"]); return
                        }
                        reply(["type": "analysisResult", "requestId": id, "verdict": verdict,
                               "confidence": r["confidence"] as? Double ?? 0, "reason": r["reason"] as? String ?? ""])
                    case 429?:
                        reply(["type": "analysisResult", "requestId": id, "error": "token_limit",
                               "reason": r["reason"] as? String ?? "Daily limit reached."])
                    case 401?:
                        reply(["type": "analysisResult", "requestId": id, "error": "invalid_token"])
                    case 503?:
                        reply(["type": "analysisResult", "requestId": id, "error": "degraded",
                               "reason": r["reason"] as? String ?? "Service in degraded mode."])
                    case nil:
                        reply(["type": "analysisResult", "requestId": id, "error": "network_error"])
                    case let s?:
                        reply(["type": "analysisResult", "requestId": id, "error": "server_error_\(s)"])
                    }
                }
            default:
                reply(["type": "analysisResult", "requestId": id, "error": "unknown_type"])
            }
        }
    }

    private static func post(_ path: String, body: [String: Any], token: String?, timeout: TimeInterval,
                             done: @escaping @Sendable (Int?, [String: Any]?) -> Void) {
        var req = URLRequest(url: server.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = timeout
        req.httpBody = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        URLSession.shared.dataTask(with: req) { data, response, _ in
            guard let http = response as? HTTPURLResponse else { done(nil, nil); return }
            done(http.statusCode, data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        }.resume()
    }
}
