import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Control-socket client
//
// Split out of CLICommands.swift (which is ArgumentParser CLI surface,
// macOS-only) so the iOS fat client can compile it: this client + the framed
// PTY codec are the entire wire contract with the control plane, local or
// tunneled.

/// Synchronous HTTP-over-Unix-socket client for the agent's control socket —
/// the `bromure-ac` CLI's transport. Mirrors how `docker` talks to
/// /var/run/docker.sock: plain HTTP/1.1 over an AF_UNIX stream.
struct ControlClient {
    let socketPath: String
    /// How to obtain a fresh bidirectional byte stream to the control plane.
    /// Default dials the local AF_UNIX control socket; the fat client swaps in
    /// a dial that spawns an `ssh … bromure-fatclient control` subprocess wired
    /// to a socketpair (macOS) or opens an in-process NIOSSH exec channel
    /// (iOS), so the exact same request/openStream logic runs over the SSH
    /// tunnel to a remote bromure-ac. Returns an fd the caller owns, or nil.
    let dial: () -> Int32?

    /// The process's default transport, when it isn't the local control
    /// socket: the CLI sets it once at startup from BROMURE_AC_REMOTE_HOST
    /// (RemoteTransport.installCLIRemote) so every subcommand rides the
    /// fat-client SSH tunnel to that remote — what the fat-client E2E suite
    /// runs the CLI tests through. nil = the local control socket.
    static var defaultRemote: (() -> ControlClient)?

    /// Whether this client rides a fat-client tunnel rather than the local socket.
    var isRemote: Bool { socketPath.hasPrefix("ssh://") || isCloud }
    /// It is a Bromure Cloud environment's (`answered` is set).
    var isCloud: Bool { answered != nil }

    /// A Bromure Cloud environment's (RemoteTransport.client): told of each
    /// answer (status, JSON, path, first asked at), it says whether to send
    /// the same request again, because a server is starting for it.
    var answered: ((Int, [String: Any], String, Date) -> Bool)?
    /// The least time an answer is waited for (seconds).
    var patience: TimeInterval = 0

    init(socketPath: String? = nil) {
        if socketPath == nil, let remote = ControlClient.defaultRemote {
            self = remote()
            return
        }
        let path = socketPath ?? ProfileStore().controlSocketURL.path
        self.socketPath = path
        self.dial = { ControlClient.connect(to: path) }
    }

    /// Build a client whose transport is a caller-supplied dial (e.g. the SSH
    /// tunnel). `socketPath` is retained only for diagnostics/labels.
    init(socketPath: String, dial: @escaping () -> Int32?) {
        self.socketPath = socketPath
        self.dial = dial
    }

    /// The remote link this client's requests ride, when it's a fat-client
    /// tunnel: requests feed it timings (RTT from cheap calls, throughput from
    /// big replies, progress from every read) and take their read timeout
    /// from it, so a slow WAN link stretches timeouts instead of failing. Nil
    /// for the local control socket (fixed, LAN-tuned timeouts).
    var linkStats: LinkStats?

    /// Calls whose time-to-first-byte is a fair round-trip sample: cheap,
    /// answered from memory. Anything that runs work server-side (an exec,
    /// a transcript read) would read as a slow link.
    static func samplesLatency(_ method: String, _ path: String) -> Bool {
        method == "GET" && (path == "/state" || path == "/health")
    }

    struct Response { let status: Int; let json: [String: Any] }

    enum ClientError: LocalizedError {
        case agentNotRunning
        case transport(String)
        var errorDescription: String? {
            switch self {
            case .agentNotRunning:  return "The bromure-ac agent isn't running."
            case .transport(let m): return m
            }
        }
    }

    // MARK: Request

    /// A request's head as this client sends it (one HTTP/1.1 request per
    /// connection), through the blank line.
    static func requestHead(_ method: String, _ path: String, bodyBytes: Int,
                            extraHeaders: [(String, String)] = []) -> String {
        var head = "\(method) \(path) HTTP/1.1\r\n"
        head += "Host: localhost\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(bodyBytes)\r\n"
        head += "X-Bromure-Gzip: 1\r\n"   // we accept a zlib-compressed response body
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        return head
    }

    /// `recvTimeoutSeconds` bounds the response read; the 12s default suits
    /// quick control calls. A call that legitimately runs long server-side
    /// (`/exec` with a slow command) must pass its own budget — with the
    /// default, the response lands after the client has already given up and
    /// surfaces as "Invalid HTTP response from agent".
    @discardableResult
    func request(_ method: String, _ path: String, body: [String: Any]? = nil,
                 recvTimeoutSeconds: Int = 12,
                 extraHeaders: [(String, String)] = []) throws -> Response {
        let since = Date()
        while true {
            let r = try requestOnce(method, path, body: body, recvTimeoutSeconds: recvTimeoutSeconds, extraHeaders: extraHeaders)
            if answered?(r.status, r.json, path, since) != true { return r }
        }
    }

    private func requestOnce(_ method: String, _ path: String, body: [String: Any]?,
                             recvTimeoutSeconds: Int, extraHeaders: [(String, String)]) throws -> Response {
        let dialStart = Date()
        guard let fd = dial() else {
            if linkStats != nil {
                RequestLedger.shared.record(method: method, path: path, bytesOut: 0, bytesIn: 0,
                                            dial: Date().timeIntervalSince(dialStart), wait: nil,
                                            total: Date().timeIntervalSince(dialStart), failed: true)
            }
            throw ClientError.agentNotRunning
        }
        defer { Darwin.close(fd) }
        let dialed = Date().timeIntervalSince(dialStart)

        // Bound the response read. A control call is small and answers in well
        // under a second on a live link; a wedged/half-dead connection (notably
        // the iOS multiplexed transport, where a backed-up terminal channel can
        // stall the shared connection) would otherwise block this read FOREVER —
        // and since polls/sends run on one serial queue, a single hung request
        // freezes the whole mirror on "Connecting…" with no recovery. On timeout
        // the read returns -1, the response is incomplete, and this throws — the
        // poll then fails and the reconnect path takes over. Generous so a slow
        // but alive response over a WAN relay is never truncated.
        // Over a measured remote link the bound adapts (never below the
        // caller's): a 200 ms+ WAN path with a relay's loss recovery can go
        // quiet for longer than a LAN ever does, without being down.
        let idle = max(patience, linkStats?.recvIdleTimeout(base: TimeInterval(max(1, recvTimeoutSeconds)))
            ?? TimeInterval(max(1, recvTimeoutSeconds)))
        var rcvTimeout = timeval(tv_sec: Int(idle), tv_usec: Int32((idle - idle.rounded(.down)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rcvTimeout, socklen_t(MemoryLayout<timeval>.size))
        let started = Date()
        var firstByteAt: Date?

        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var out = Data(Self.requestHead(method, path, bodyBytes: bodyData.count,
                                        extraHeaders: extraHeaders).utf8)
        out.append(bodyData)
        Self.writeAll(fd, out)

        var resp = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        // To Content-Length when the reply states one, else to EOF: a hop
        // whose close is slow to arrive (an SSH-linked machine behind the
        // server) must not hold a complete reply until the receive timeout.
        var expected: Int?
        while true {
            let n = buf.withUnsafeMutableBufferPointer { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if n <= 0 { break }
            if let stats = linkStats {
                let now = Date()
                if firstByteAt == nil { firstByteAt = now }
                stats.noteProgress(at: now)
            }
            resp.append(contentsOf: buf[0..<n])
            if expected == nil, let sep = resp.range(of: Data([13, 10, 13, 10])) {
                let header = String(decoding: resp[..<sep.lowerBound], as: UTF8.self)
                for line in header.components(separatedBy: "\r\n") {
                    let kv = line.split(separator: ":", maxSplits: 1)
                    if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                       let len = Int(kv[1].trimmingCharacters(in: .whitespaces)) {
                        expected = sep.upperBound - resp.startIndex + len
                    }
                }
                if expected == nil { expected = -1 }   // none stated: to EOF
            }
            if let e = expected, e >= 0, resp.count >= e { break }
        }
        if let stats = linkStats, let first = firstByteAt {
            if Self.samplesLatency(method, path) {
                stats.recordLatency(first.timeIntervalSince(started))
            }
            stats.recordTransfer(bytes: resp.count, seconds: Date().timeIntervalSince(first))
        }
        if linkStats != nil {
            RequestLedger.shared.record(method: method, path: path, bytesOut: out.count, bytesIn: resp.count,
                                        dial: dialed, wait: firstByteAt.map { $0.timeIntervalSince(started) },
                                        total: Date().timeIntervalSince(dialStart), failed: firstByteAt == nil)
        }
        // Split header/body on the RAW bytes: the body may be BINARY (a
        // zlib-compressed response, negotiated via X-Bromure-Gzip) and a
        // whole-response UTF-8 decode would fail on it.
        guard let sep = resp.range(of: Data([13, 10, 13, 10])) else {
            throw ClientError.transport("Invalid HTTP response from agent")
        }
        let headerStr = String(decoding: resp[..<sep.lowerBound], as: UTF8.self)
        var respBody = Data(resp[sep.upperBound...])
        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let status = firstLine.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        if headerStr.range(of: "x-bromure-gzip: 1", options: .caseInsensitive) != nil,
           let inflated = try? (respBody as NSData).decompressed(using: .zlib) {
            respBody = inflated as Data
        }
        let json = (try? JSONSerialization.jsonObject(with: respBody) as? [String: Any]) ?? [:]
        // Diagnose a 200 with an empty/unparseable body (the `keys=[]` degenerate
        // snapshot). total≈header-size ⇒ the body never arrived (RST right after
        // the header); total>header ⇒ a partial/truncated body. Either way points
        // at a transport truncation, not a server serialization failure.
        if status == 200 && json.isEmpty {
            FatClientLog.log("request \(method) \(path): 200 but empty JSON — total=\(resp.count)B")
        }
        return Response(status: status, json: json)
    }

    /// Write the whole buffer, looping over short writes. A single
    /// `Darwin.write` returns as few as one byte when the socket's send buffer
    /// fills — which it does for a multi-megabyte body (a base64 image/file
    /// upload) over the ssh-tunnel socketpair. Ignoring the count silently
    /// truncated the request body, so large uploads never reached the remote
    /// guest while small control calls and all downloads (tiny requests) worked.
    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 {
                    base = base.advanced(by: n)
                    remaining -= n
                } else if n < 0 && errno == EINTR {
                    continue          // interrupted before any byte moved — retry
                } else {
                    break             // hard error or peer gone; response read reports it
                }
            }
        }
    }

    /// Open a streaming connection: send the request, consume the response
    /// header, and hand back the raw fd for bidirectional streaming. The caller
    /// owns the fd and must close it. Throws on non-200.
    func openStream(_ method: String, _ path: String, body: [String: Any],
                    headers: [String: String] = [:]) throws -> Int32 {
        let since = Date()
        while true {
            if let fd = try openStreamOnce(method, path, body: body, headers: headers, since: since) { return fd }
        }
    }

    /// nil: to be asked again (see `answered`).
    private func openStreamOnce(_ method: String, _ path: String, body: [String: Any],
                                headers: [String: String], since: Date) throws -> Int32? {
        guard let fd = dial() else { throw ClientError.agentNotRunning }
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        var head = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(bodyData)
        Self.writeAll(fd, out)

        // Bound the HANDSHAKE (response-header read) so a wedged stream connection
        // doesn't hang a terminal forever on connect ("some terminals don't
        // connect"). Cleared once the header lands, so an idle terminal — no
        // output for a while — is never dropped by a read timeout on the live fd.
        let hs = max(patience, linkStats?.recvIdleTimeout(base: 12) ?? 12)
        var hsTimeout = timeval(tv_sec: Int(hs), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &hsTimeout, socklen_t(MemoryLayout<timeval>.size))

        // Read exactly up to the end of the response header (\r\n\r\n) one byte
        // at a time, so we don't swallow any stream bytes that follow it.
        var header = [UInt8]()
        var one = [UInt8](repeating: 0, count: 1)
        while true {
            let r = Darwin.read(fd, &one, 1)
            if r <= 0 { Darwin.close(fd); throw ClientError.transport("Agent closed during handshake") }
            header.append(one[0])
            let c = header.count
            if c >= 4, header[c-4] == 13, header[c-3] == 10, header[c-2] == 13, header[c-1] == 10 { break }
            if c > 16384 { Darwin.close(fd); throw ClientError.transport("Oversized response header") }
        }
        let headStr = String(decoding: header, as: UTF8.self)
        let firstLine = headStr.components(separatedBy: "\r\n").first ?? ""
        let status = firstLine.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        if status != 200 {
            var rest = Data(); var b = [UInt8](repeating: 0, count: 4096)
            while true { let r = Darwin.read(fd, &b, b.count); if r <= 0 { break }; rest.append(contentsOf: b[0..<r]) }
            Darwin.close(fd)
            let json = (try? JSONSerialization.jsonObject(with: rest)) as? [String: Any]
            if answered?(status, json ?? [:], path, since) == true { return nil }
            let msg = json?["error"] as? String
                ?? "request failed (HTTP \(status))"
            throw ClientError.transport(msg)
        }
        _ = answered?(status, [:], path, since)
        // Handshake done — clear the read timeout for the live bidirectional
        // stream so an idle terminal is never disconnected by it.
        var noTimeout = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &noTimeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// True if the agent answers a health probe on the control socket.
    func isAgentRunning() -> Bool {
        ((try? request("GET", "/health"))?.status ?? 0) == 200
    }

#if os(macOS)
    /// Ensure the agent is up — autostart `bromure-ac run --headless` if not,
    /// then poll the control socket until it answers (or `timeout` elapses).
    func ensureAgentRunning(timeout: TimeInterval = 40) throws {
        if isAgentRunning() { return }
        // A remote agent can't be started from here.
        if isRemote { throw ClientError.transport("The remote bromure-ac (\(socketPath)) isn't answering.") }

        let exe = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = ["run", "--headless"]
        // Detach from this CLI's stdio so the agent survives us exiting.
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() }
        catch { throw ClientError.transport("Couldn't start the agent: \(error.localizedDescription)") }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isAgentRunning() { return }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw ClientError.transport("Agent didn't come up within \(Int(timeout))s.")
    }
#endif

    /// Percent-encode an id/name as a single path segment so values with
    /// spaces (e.g. a profile named "Default profile") survive the HTTP request
    /// line. The agent decodes it before resolving.
    static func encodeSegment(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: Socket

    private static let cliDebug = ProcessInfo.processInfo.environment["BROMURE_CLI_DEBUG"] != nil

    private static func connect(to path: String) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            if cliDebug { FileHandle.standardError.write(Data("[cli] socket() failed: \(String(cString: strerror(errno)))\n".utf8)) }
            return nil
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else {
            if cliDebug { FileHandle.standardError.write(Data("[cli] path too long (\(bytes.count) >= \(cap)): \(path)\n".utf8)) }
            Darwin.close(fd); return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: cap) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
                dst[bytes.count] = 0
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 {
            if cliDebug { FileHandle.standardError.write(Data("[cli] connect() failed: \(String(cString: strerror(errno))) path=\(path)\n".utf8)) }
            Darwin.close(fd); return nil
        }
        return fd
    }
}

// MARK: - Framed PTY wire codec

/// The interactive-attach frame codec, shared by the macOS `InteractiveExec`
/// pump (CLI/TUI, over a real tty) and the iOS in-process pump (SwiftTerm).
/// Wire format: `[type:u8][len:u32be][payload]`; types 0=data 1=resize
/// 2=exit 3=stdin-EOF.
enum PTYFrame {
    static let data: UInt8 = 0
    static let resize: UInt8 = 1
    static let exit: UInt8 = 2
    static let eof: UInt8 = 3

    static func encode(_ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [type]
        let len = UInt32(payload.count)
        out.append(UInt8((len >> 24) & 0xff)); out.append(UInt8((len >> 16) & 0xff))
        out.append(UInt8((len >> 8) & 0xff));  out.append(UInt8(len & 0xff))
        out.append(contentsOf: payload)
        return out
    }

    static func resizePayload(cols: Int, rows: Int) -> [UInt8] {
        let c = UInt16(clamping: cols), r = UInt16(clamping: rows)
        return [UInt8(c >> 8), UInt8(c & 0xff), UInt8(r >> 8), UInt8(r & 0xff)]
    }

    /// Write one frame to a blocking fd (short-write safe).
    static func send(_ fd: Int32, _ type: UInt8, _ payload: [UInt8]) {
        let out = encode(type, payload)
        out.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 { base += n; remaining -= n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
        }
    }

    /// Drain complete frames off the front of `buffer`, calling `handle` for
    /// each. Leaves any trailing partial frame in place.
    static func drain(_ buffer: inout [UInt8], handle: (UInt8, [UInt8]) -> Void) {
        while buffer.count >= 5 {
            let type = buffer[0]
            let len = (Int(buffer[1]) << 24) | (Int(buffer[2]) << 16)
                    | (Int(buffer[3]) << 8) | Int(buffer[4])
            if buffer.count < 5 + len { break }
            let payload = Array(buffer[5 ..< 5 + len])
            buffer.removeFirst(5 + len)
            handle(type, payload)
        }
    }
}
