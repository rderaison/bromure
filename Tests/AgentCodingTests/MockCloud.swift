import CryptoKit
import Darwin
import Foundation

/// A cloud server in this process: its API, and WebSockets by hand, so that
/// a test sees and holds back each message.
final class MockCloud: @unchecked Sendable {
    struct Request { var method: String; var path: String; var headers: [String: String]; var body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] } }
    typealias Answer = (status: Int, json: [String: Any], headers: [String: String])

    let base: String
    private let lfd: Int32
    private let lock = NSLock()
    private var seen: [Request] = []
    /// The API. nil: 404.
    var api: @Sendable (Request) -> Answer? = { _ in nil }
    /// Whether a WebSocket is taken: nil, or the status refusing it.
    var refuse: @Sendable (Request) -> Answer? = { _ in nil }
    var stream: @Sendable (Socket) -> Void = { _ in }
    var proto: String? = "bromure.control.v1"

    var requests: [Request] { lock.withLock { seen } }

    init() {
        lfd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = lfd
        let port = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { s -> UInt16 in
                precondition(Darwin.bind(fd, s, len) == 0 && Darwin.listen(fd, 128) == 0)
                getsockname(fd, s, &len)
                return p.pointee.sin_port.bigEndian
            }
        }
        base = "http://127.0.0.1:\(port)"
        Thread.detachNewThread { [weak self] in
            while true {
                let c = Darwin.accept(fd, nil, nil)
                if c < 0 { return }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
                guard let self else { Darwin.close(c); return }
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }
    deinit { stop() }
    func stop() { Darwin.shutdown(lfd, SHUT_RDWR); Darwin.close(lfd) }

    private func serve(_ c: Int32) {
        var head = Data(), b: UInt8 = 0
        while head.suffix(4) != Data([13, 10, 13, 10]) { guard Darwin.read(c, &b, 1) == 1 else { Darwin.close(c); return }; head.append(b) }
        var lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        var h: [String: String] = [:]
        for l in lines { if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        let body = Socket.exactly(c, Int(h["content-length"] ?? "0") ?? 0) ?? Data()
        let r = Request(method: String(first[0]), path: String(first[1]), headers: h, body: body)
        lock.withLock { seen.append(r) }
        guard h["upgrade"]?.lowercased() == "websocket" else { reply(c, api(r) ?? (404, ["code": "not_found"], [:])); return }
        if let no = refuse(r) { reply(c, no); return }
        let accept = Data(Insecure.SHA1.hash(data: Data((h["sec-websocket-key"]! + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        Socket.all(c, Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n"
            + (proto.map { "Sec-WebSocket-Protocol: \($0)\r\n" } ?? "") + "\r\n").utf8))
        let s = Socket(fd: c)
        stream(s)
        s.close()
    }

    private func reply(_ c: Int32, _ a: Answer) {
        let b = try! JSONSerialization.data(withJSONObject: a.json)
        let more = a.headers.map { "\($0): \($1)\r\n" }.joined()
        Socket.all(c, Data("HTTP/1.1 \(a.status) X\r\nContent-Type: application/json\r\nContent-Length: \(b.count)\r\n\(more)Connection: close\r\n\r\n".utf8) + b)
        Darwin.close(c)
    }

    final class Socket: @unchecked Sendable {
        let fd: Int32
        private var shut = false
        init(fd: Int32) { self.fd = fd }

        static func all(_ fd: Int32, _ d: Data) {
            d.withUnsafeBytes { r in var o = 0; while o < r.count { let n = Darwin.write(fd, r.baseAddress! + o, r.count - o); if n <= 0 { return }; o += n } }
        }
        static func exactly(_ fd: Int32, _ n: Int) -> Data? {
            var d = Data(), b = [UInt8](repeating: 0, count: 65536)
            while d.count < n { let r = Darwin.read(fd, &b, min(b.count, n - d.count)); if r <= 0 { return nil }; d.append(contentsOf: b[0..<r]) }
            return d
        }
        func send(_ d: Data, op: UInt8 = 2) {
            var h = Data([0x80 | op])
            if d.count < 126 { h.append(UInt8(d.count)) }
            else if d.count < 65536 { h.append(126); withUnsafeBytes(of: UInt16(d.count).bigEndian) { h.append(contentsOf: $0) } }
            else { h.append(127); withUnsafeBytes(of: UInt64(d.count).bigEndian) { h.append(contentsOf: $0) } }
            Self.all(fd, h + d)
        }
        func send(_ s: String) { send(Data(s.utf8)) }
        /// What a ping brings back, if at all.
        func ping(_ s: String) -> String? {
            send(Data(s.utf8), op: 9)
            while let h = Self.exactly(fd, 2), let m = Self.exactly(fd, 4), var d = Self.exactly(fd, Int(h[1] & 127)) {
                for i in 0..<d.count { d[i] ^= m[i % 4] }
                if h[0] & 15 == 10 { return String(decoding: d, as: UTF8.self) }
            }
            return nil
        }
        /// The next message ("text" for the text eof), pongs apart.
        func next() -> (text: Bool, data: Data)? {
            while true {
                guard let h = Self.exactly(fd, 2) else { return nil }
                let op = h[0] & 15; var n = Int(h[1] & 127)
                if n == 126 { guard let x = Self.exactly(fd, 2) else { return nil }; n = x.reduce(0) { $0 << 8 | Int($1) } }
                if n == 127 { guard let x = Self.exactly(fd, 8) else { return nil }; n = x.reduce(0) { $0 << 8 | Int($1) } }
                guard let m = Self.exactly(fd, 4), var d = Self.exactly(fd, n) else { return nil }
                for i in 0..<d.count { d[i] ^= m[i % 4] }
                switch op { case 1: return (true, d); case 0, 2: return (false, d); case 8: return nil; case 9: send(d, op: 10); default: continue }
            }
        }
        /// One HTTP request, as a daemon reads it: its head and body.
        func request() -> (head: String, body: Data)? {
            var d = Data()
            while let m = next(), !m.text {
                d.append(m.data)
                guard let s = d.range(of: Data("\r\n\r\n".utf8)) else { continue }
                let head = String(decoding: d[..<s.lowerBound], as: UTF8.self)
                let len = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if d.count - s.upperBound >= len { return (head, Data(d[s.upperBound...])) }
            }
            return nil
        }
        func answer(_ status: Int, _ json: [String: Any], length: Bool = true) {
            let b = try! JSONSerialization.data(withJSONObject: json)
            send("HTTP/1.1 \(status) X\r\nConnection: close\r\n" + (length ? "Content-Length: \(b.count)\r\n" : "") + "\r\n")
            send(b)
        }
        func close() { if !shut { shut = true; Darwin.close(fd) } }
    }
}
