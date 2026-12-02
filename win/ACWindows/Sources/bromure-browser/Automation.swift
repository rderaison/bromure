import ACWindows
import Foundation
import Glibc

/// The guest's CDP connections (macOS: CDPBridge): the image's cdp-agent.py
/// keeps a pool of connections open to host port 5200; each one, once
/// written to, is bridged to Chromium's DevTools (127.0.0.1:9222 in the VM).
final class CDPPool: @unchecked Sendable {
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var idle: [Int32] = []

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_5200")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                lock.withLock { idle.append(c) }
            }
        }
        t.name = "cdp-pool"
        t.start()
    }

    /// A connection, waiting up to `timeout` seconds for the agent to make one.
    func take(timeout: Double = 10) -> Int32? {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if let fd = lock.withLock({ idle.isEmpty ? nil : idle.removeFirst() }) { return fd }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < end
        return nil
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { for c in idle { Glibc.close(c) }; idle = [] }
    }
}

/// macOS's AutomationServer for Windows (Bromure's automation API): an HTTP
/// server on 127.0.0.1 (port 9222) with a JSON API and a reverse proxy to
/// each session's Chromium DevTools, for Puppeteer, Playwright or Claude
/// Code. Only profiles that Allow Automation are listed or opened.
///   GET /health, GET /profiles, GET /sessions, POST /sessions
///   {"profile": name | "profileId": id, "url": ...}, GET|DELETE /sessions/:id,
///   GET /sessions/:id/trace, and /cdp/:id/... (DevTools, WebSocket included).
final class AutomationServer: @unchecked Sendable {
    struct Session { var id: String; var profileName: String; var profileID: String; var cdp: CDPPool?; var trace: SessionRecording? }

    let port: UInt16
    private var fd: Int32 = -1
    var log: (String) -> Void = { _ in }
    var sessions: () -> [Session] = { [] }
    var profiles: () -> [BrowserProfile] = { [] }
    var create: (BrowserProfile, String?) async -> Session? = { _, _ in nil }
    var destroy: (String) async -> Bool = { _ in false }

    init(port: UInt16 = 9222) { self.port = port }

    func start() -> Bool {
        let s = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard s >= 0 else { return false }
        var yes: Int32 = 1
        _ = Glibc.setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Glibc.listen(s, 32) == 0 else {
            log("automation: port \(port) is taken")
            Glibc.close(s)
            return false
        }
        fd = s
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(s, nil, nil)
                if c < 0 { return }
                let r = Thread { [self] in serve(c) }
                r.name = "automation-client"
                r.start()
            }
        }
        t.name = "automation"
        t.start()
        log("automation: listening on 127.0.0.1:\(port)")
        return true
    }

    func stop() { if fd >= 0 { Glibc.close(fd); fd = -1 } }

    // MARK: Requests

    private func serve(_ c: Int32) {
        var head = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = Glibc.read(c, &buf, buf.count)
            if n <= 0 || head.count > 1 << 20 { Glibc.close(c); return }
            head.append(contentsOf: buf[0..<n])
        }
        let text = String(decoding: head, as: UTF8.self)
        let headerEnd = text.range(of: "\r\n\r\n")!
        let lines = text[..<headerEnd.lowerBound].components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { reply(c, 400, ["error": "Bad request"]); return }
        let method = parts[0], path = parts[1]
        if path.hasPrefix("/cdp/") { proxy(c, path: path, request: head); return }
        // The body (Content-Length).
        var body = Data(head[head.index(head.startIndex, offsetBy: text.utf8.distance(from: text.startIndex, to: headerEnd.upperBound))...])
        let length = lines.compactMap { l -> Int? in
            l.lowercased().hasPrefix("content-length:") ? Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        while body.count < min(length, 1 << 20) {
            let n = Glibc.read(c, &buf, buf.count)
            if n <= 0 { break }
            body.append(contentsOf: buf[0..<n])
        }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        route(c, method, path, json)
    }

    private func route(_ c: Int32, _ method: String, _ path: String, _ json: [String: Any]) {
        let base = "ws://127.0.0.1:\(port)/cdp/"
        let pathOnly = String(path.split(separator: "?", maxSplits: 1).first ?? "")
        func info(_ s: Session) -> [String: Any] {
            ["id": s.id, "profileName": s.profileName, "profileId": s.profileID, "webSocketDebuggerUrl": endpoint(s, base: base)]
        }
        switch (method, pathOnly) {
        case ("GET", "/health"):
            reply(c, 200, ["status": "ok", "service": "bromure-automation"])
        case ("GET", "/profiles"):
            reply(c, 200, ["profiles": profiles().filter { $0.settings.allowAutomation }.map {
                ["id": $0.id.uuidString, "name": $0.name, "isPersistent": $0.isPersistent, "color": $0.color?.rawValue as Any]
            }])
        case ("GET", "/sessions"):
            reply(c, 200, ["sessions": sessions().map(info)])
        case ("POST", "/sessions"):
            let name = json["profile"] as? String, pid = json["profileId"] as? String
            guard name != nil || pid != nil else { reply(c, 400, ["error": "Missing 'profile' or 'profileId' field"]); return }
            guard let p = profiles().first(where: { $0.id.uuidString == pid || $0.name.lowercased() == name?.lowercased() }) else {
                reply(c, 404, ["error": "Profile not found"]); return
            }
            guard p.settings.allowAutomation else { reply(c, 403, ["error": "Profile '\(p.name)' does not allow automation"]); return }
            let url = json["url"] as? String
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var made: Session?
            Task { made = await create(p, url); done.signal() }
            done.wait()
            if let made { reply(c, 201, info(made)) } else { reply(c, 500, ["error": "Failed to create session"]) }
        case ("GET", _) where pathOnly.hasPrefix("/sessions/") && pathOnly.hasSuffix("/trace"):
            let id = String(pathOnly.dropFirst(10).dropLast(6))
            guard let s = sessions().first(where: { $0.id == id }) else { reply(c, 404, ["error": "Session not found"]); return }
            let events = Self.filter(s.trace?.all ?? [], query: path)
            reply(c, 200, ["events": events, "count": events.count])
        case ("GET", _) where pathOnly.hasPrefix("/sessions/"):
            let id = String(pathOnly.dropFirst(10))
            if let s = sessions().first(where: { $0.id == id }) { reply(c, 200, info(s)) } else { reply(c, 404, ["error": "Session not found"]) }
        case ("DELETE", _) where pathOnly.hasPrefix("/sessions/"):
            let id = String(pathOnly.dropFirst(10))
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var ok = false
            Task { ok = await destroy(id); done.signal() }
            done.wait()
            if ok { reply(c, 200, ["status": "closed"]) } else { reply(c, 404, ["error": "Session not found"]) }
        default:
            reply(c, 404, ["error": "Not found"])
        }
    }

    /// The trace's query filters (macOS's: hostname, method, status, url).
    static func filter(_ events: [[String: Any]], query: String) -> [[String: Any]] {
        guard let q = query.split(separator: "?", maxSplits: 1).dropFirst().first else { return events }
        var f: [String: String] = [:]
        for kv in q.split(separator: "&") {
            let p = kv.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if p.count == 2 { f[p[0]] = p[1] }
        }
        return events.filter { e in
            if let h = f["hostname"], (e["hostname"] as? String ?? URL(string: e["url"] as? String ?? "")?.host) != h { return false }
            if let m = f["method"], (e["method"] as? String)?.uppercased() != m.uppercased() { return false }
            if let st = f["status"], String(describing: e["statusCode"] ?? "") != st { return false }
            if let u = f["url"], !(e["url"] as? String ?? "").contains(u) { return false }
            return true
        }
    }

    /// The browser's own DevTools endpoint, through this proxy (macOS:
    /// resolveBrowserWSEndpoint): /json/version's webSocketDebuggerUrl path.
    private func endpoint(_ s: Session, base: String) -> String {
        let fallback = base + s.id
        guard let fd = s.cdp?.take(timeout: 5) else { return fallback }
        defer { Glibc.close(fd) }
        guard write(fd, Data("GET /json/version HTTP/1.1\r\nHost: 127.0.0.1:9222\r\nConnection: close\r\n\r\n".utf8)) else { return fallback }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while out.count < 1 << 20 {
            let n = Glibc.read(fd, &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
            if let t = String(data: out, encoding: .utf8), let r = t.range(of: "\r\n\r\n"), t[r.upperBound...].contains("}") { break }
        }
        let t = String(decoding: out, as: UTF8.self)
        guard let r = t.range(of: "\r\n\r\n"),
              let j = (try? JSONSerialization.jsonObject(with: Data(t[r.upperBound...].utf8))) as? [String: Any],
              let ws = j["webSocketDebuggerUrl"] as? String, let wsPath = URL(string: ws)?.path else { return fallback }
        return fallback + wsPath
    }

    /// /cdp/:id/... to the session's Chromium: the path and Host rewritten,
    /// Origin dropped (Chromium refuses a WebSocket upgrade from a
    /// non-local origin), then bytes both ways until either side closes.
    private func proxy(_ c: Int32, path: String, request: Data) {
        let rest = path.dropFirst(5)
        let id = String(rest.prefix { $0 != "/" })
        let inner = String(rest.dropFirst(id.count))
        guard let s = sessions().first(where: { $0.id == id }), let g = s.cdp?.take() else {
            reply(c, 502, ["error": "No CDP connection available for session \(id)"]); return
        }
        var text = String(decoding: request, as: UTF8.self)
        text = text.replacingOccurrences(of: " \(path) ", with: " \(inner.isEmpty ? "/" : inner) ")
        text = text.replacingOccurrences(of: "(?i)\r\nHost: [^\r\n]+", with: "\r\nHost: 127.0.0.1:9222", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)\r\nOrigin: [^\r\n]*", with: "", options: .regularExpression)
        // A plain request is this connection's only one (each is bridged to a
        // DevTools connection of its own): Chromium closes after answering,
        // so a keep-alive client (Node's fetch and WebSocket) opens a new one
        // for its next request instead of sending it down this bridge.
        if text.range(of: "(?i)\r\nupgrade: *websocket", options: .regularExpression) == nil {
            text = text.replacingOccurrences(of: "(?i)\r\nConnection: [^\r\n]*", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "\r\n\r\n", with: "\r\nConnection: close\r\n\r\n",
                                             range: text.range(of: "\r\n\r\n"))
        }
        guard write(g, Data(text.utf8)) else { Glibc.close(g); reply(c, 502, ["error": "Failed to send to CDP"]); return }
        if text.range(of: "(?i)\r\nupgrade: *websocket", options: .regularExpression) == nil {
            // A plain request: its answer (marked Connection: close, so a
            // keep-alive client doesn't reuse this socket), then both closed.
            var buf = [UInt8](repeating: 0, count: 65536)
            var head = Data(), headDone = false
            while true {
                let n = Glibc.read(g, &buf, buf.count)
                if n <= 0 { break }
                if headDone { if !write(c, Data(buf[0..<n])) { break }; continue }
                head.append(contentsOf: buf[0..<n])
                guard let end = head.range(of: Data("\r\n\r\n".utf8)) else { continue }
                headDone = true
                var h = String(decoding: head[head.startIndex..<end.lowerBound], as: UTF8.self)
                h = h.replacingOccurrences(of: "(?i)\r\nConnection: [^\r\n]*", with: "", options: .regularExpression)
                var out = Data((h + "\r\nConnection: close\r\n\r\n").utf8)
                out.append(head[end.upperBound...])
                if !write(c, out) { break }
            }
            if !headDone, !head.isEmpty { _ = write(c, head) }
            Glibc.close(g)
            Glibc.close(c)
            return
        }
        // A WebSocket: bytes both ways until either side closes.
        let back = Thread { [self] in pump(from: g, to: c) }
        back.start()
        pump(from: c, to: g)
    }

    private func pump(from a: Int32, to b: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Glibc.read(a, &buf, buf.count)
            if n <= 0 || !write(b, Data(buf[0..<n])) { break }
        }
        _ = Glibc.shutdown(b, Int32(SHUT_WR))
        _ = Glibc.shutdown(a, Int32(SHUT_RD))
        // The second side to finish closes both.
        lock.withLock {
            if finished.remove(a) != nil || finished.remove(b) != nil { Glibc.close(a); Glibc.close(b) } else { finished.insert(a); finished.insert(b) }
        }
    }
    private let lock = NSLock()
    private var finished: Set<Int32> = []

    private func write(_ fd: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    private func reply(_ c: Int32, _ status: Int, _ body: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
        let reason = [200: "OK", 201: "Created", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error", 502: "Bad Gateway"][status] ?? "OK"
        var out = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(data)
        _ = write(c, out)
        Glibc.close(c)
    }
}
