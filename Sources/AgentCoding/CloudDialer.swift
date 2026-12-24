import Darwin
import Foundation

// MARK: - Bromure Cloud: the way to an environment
//
// What SSHDialer is to a Mac: `dial` returns one end of a socketpair, and
// the callers write and read it as an SSH control channel. The other end is
// spliced to a WebSocket: one request to the environment's bromure-ac and
// its answer, for as long as it lasts, in binary messages.

/// What is known of an environment's link, shared by everything that uses it.
final class CloudLink: @unchecked Sendable {
    enum Trouble: Equatable { case signedOut, noEnvironment, unreachable }
    struct State: Equatable {
        /// Why the last dial failed; nil once one worked.
        var trouble: Trouble?
        /// What the server said instead of the environment's state.
        var answer: CloudAnswer?
        /// The same, of something asked (a VM's start): it doesn't end the
        /// mirror.
        var notice: CloudAnswer?
        /// A stream is open and nothing was answered since: the environment
        /// is being loaded, or a VM resumed.
        var waiting = false {
            didSet { if waiting != oldValue { waitingSince = waiting ? Date() : nil } }
        }
        private(set) var waitingSince: Date?
    }

    private static let registry = Registry()
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var links: [UUID: CloudLink] = [:]
    }
    static func shared(for host: UUID) -> CloudLink {
        registry.lock.withLock {
            if let l = registry.links[host] { return l }
            let l = CloudLink(host: host)
            registry.links[host] = l
            return l
        }
    }

    private let host: UUID
    private let lock = NSLock()
    private var state = State()
    private var generation = 0
    init(host: UUID) { self.host = host }

    var now: State { lock.withLock { state } }
    func set(_ change: (inout State) -> Void) { lock.withLock { change(&state) } }
    /// Those asking again stop.
    func cancelWaits() { lock.withLock { generation += 1 } }

    /// How often to ask again while a server starts: asking is what keeps
    /// the start wanted (the server drops it after 90 s without).
    static let askAgain: TimeInterval = 5
    /// No answer in this long is none: loading an environment's disk or
    /// resuming a large VM is silent for up to a minute. A dead connection is
    /// found sooner, by the stream's own pings.
    static let patience: TimeInterval = 120
    static let longestStart: TimeInterval = 600
    /// The cloud's own front is being replaced: 503 `restarting`, or a 503
    /// from the proxy before it, with no JSON. The request went nowhere, so
    /// sending it again can't do it twice. A 502 may have been done.
    /// Someone else's server may say a bare 503 after all: `bare` is for what
    /// can be sent twice, and for our own cloud.
    static func restarting(_ status: Int, _ json: [String: Any], bare: Bool, since: Date) -> Bool {
        status == 503 && (json["code"] as? String == "restarting" || (json.isEmpty && bare))
            && Date().timeIntervalSince(since) < longestRestart
    }
    static let restartPause: TimeInterval = 1
    /// From the first attempt. The front itself holds a request for up to
    /// 40 s before it says so; half a minute more for it to come back.
    static let longestRestart: TimeInterval = 70

    /// The requests that are about the environment as a whole. Their callers
    /// ask again themselves.
    static func isState(_ path: String) -> Bool { path == "/state" || path == "/health" || path == "/state/subscribe" }

    /// Notes an answer. True: the server is starting for this request, which
    /// wasn't carried out, and it's time to send it again.
    func answered(_ status: Int, _ json: [String: Any], _ path: String, since: Date) -> Bool {
        let a = CloudAnswer(status: status, json: json)
        let mine = lock.withLock { () -> Int in
            state.waiting = false
            state.trouble = nil
            if Self.isState(path) { state.answer = a }
            else if let a { state.notice = a }
            else if case .starting? = state.notice { state.notice = nil }
            return generation
        }
        guard !Self.isState(path) else { return false }
        if case .starting? = a {
            guard Date().timeIntervalSince(since) < Self.longestStart else { return false }
            Thread.sleep(forTimeInterval: Self.askAgain)
        } else {
            guard Self.restarting(status, json, bare: false, since: since) else { return false }
            Thread.sleep(forTimeInterval: Self.restartPause)
        }
        return lock.withLock { generation == mine } && !CloudSleep.isAsleep(host)
    }
}

final class CloudDialer: NSObject, @unchecked Sendable {
    static let shared = CloudDialer()

    private let lock = NSLock()
    private var streams: [Int: CloudStream] = [:]
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 60
        // Each request, terminal and forward is a connection.
        c.httpMaximumConnectionsPerHost = 1000
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    /// A stream to the environment, or nil (CloudLink says why). Nothing is
    /// sent while the environment is left asleep. Blocks for the handshake.
    func dial(host: RemoteHost) -> Int32? { dial(host: host, since: Date()) }

    private func dial(host: RemoteHost, since: Date) -> Int32? {
        guard let cloud = host.cloud, !CloudSleep.isAsleep(host.id) else { return nil }
        let link = CloudLink.shared(for: host.id)
        guard let kept = CloudTokenStore.load(cloud.base), !kept.isOver() else {
            link.set { $0.trouble = .signedOut; $0.waiting = false }
            return nil
        }
        guard let url = try? BromureCloud.streamURL(cloud) else { link.set { $0.trouble = .unreachable }; return nil }
        var sp: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0 else { return nil }
        var one: Int32 = 1, size: Int32 = 256 << 10
        for fd in sp {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, 4)
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + kept.token, forHTTPHeaderField: "Authorization")
        r.setValue(BromureCloud.streamProtocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let task = session.webSocketTask(with: r)
        task.maximumMessageSize = 16 << 20
        let s = CloudStream(task: task, fd: sp[1], host: host.id, expires: kept.expires)
        lock.withLock { streams[task.taskIdentifier] = s }
        task.resume()
        // Held for up to 40 s while the cloud's front is replaced.
        switch s.waitOpen(45) {
        case .open:
            link.set { $0.trouble = nil; $0.waiting = true }
            s.run()
            return sp[0]
        case .refused(503) where CloudLink.restarting(503, [:], bare: true, since: since):
            // Nothing was opened (CloudLink.restarting).
            task.cancel()
            Darwin.close(sp[0]); Darwin.close(sp[1])
            Thread.sleep(forTimeInterval: CloudLink.restartPause)
            return dial(host: host, since: since)
        case .refused(let status):
            FatClientLog.log("cloud: \(host.connectLabel) refused the stream (\(status))")
            if status == 401 { CloudTokenStore.forget(cloud.base, token: kept.token) }
            link.set {
                $0.waiting = false
                $0.trouble = status == 401 ? .signedOut : status == 404 ? .noEnvironment : .unreachable
            }
        case .waiting:
            link.set { $0.waiting = false; $0.trouble = .unreachable }
        }
        task.cancel()
        Darwin.close(sp[0]); Darwin.close(sp[1])
        return nil
    }

    /// Ends all that is open to an environment.
    func closeHost(_ id: UUID) {
        CloudLink.shared(for: id).cancelWaits()
        lock.withLock { streams.values.filter { $0.host == id } }.forEach { $0.end() }
    }

    var openCount: Int { lock.withLock { streams.count } }
    private func stream(_ t: URLSessionTask) -> CloudStream? { lock.withLock { streams[t.taskIdentifier] } }
}

extension CloudDialer: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask t: URLSessionWebSocketTask, didOpenWithProtocol p: String?) {
        // Something that isn't a cloud server took the WebSocket.
        stream(t)?.opened(p == BromureCloud.streamProtocol ? .open : .refused(0))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let s = lock.withLock { streams.removeValue(forKey: task.taskIdentifier) }
        s?.opened(.refused((task.response as? HTTPURLResponse)?.statusCode ?? 0))
        s?.end()
    }

    /// The token goes to the server that gave it and nowhere it points to.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One WebSocket and the socket it is spliced to.
private final class CloudStream: @unchecked Sendable {
    enum Opening: Equatable { case waiting, open, refused(Int) }

    let host: UUID
    private let task: URLSessionWebSocketTask
    private let fd: Int32
    private let expires: Date?
    private let lock = NSLock()
    private let openSignal = DispatchSemaphore(value: 0)
    private var opening = Opening.waiting
    private var ended = false
    private var running = 0
    /// Bytes or a pong last came; nil while the reader is behind, when
    /// neither can.
    private var heard: Date? = Date()

    init(task: URLSessionWebSocketTask, fd: Int32, host: UUID, expires: Date?) {
        self.task = task; self.fd = fd; self.host = host; self.expires = expires
    }

    func opened(_ o: Opening) {
        let first = lock.withLock { () -> Bool in
            guard opening == .waiting else { return false }
            opening = o
            return true
        }
        if first { openSignal.signal() }
    }

    func waitOpen(_ seconds: TimeInterval) -> Opening {
        _ = openSignal.wait(timeout: .now() + seconds)
        return lock.withLock { opening }
    }

    func run() {
        // One each way: a read or a write waits for the other side, which is
        // the backpressure. Nothing is received while the reader is full.
        lock.withLock { running = 2 }
        for way in [up, down] {
            let t = Thread { way(); self.finish() }
            t.stackSize = 256 << 10
            t.name = "bromure-cloud-stream"
            t.start()
        }
    }

    /// Wakes both; the last out closes the socket. What the reader hasn't
    /// read yet stays readable.
    func end() {
        lock.withLock {
            guard !ended else { return }
            ended = true
            if running > 0 { Darwin.shutdown(fd, SHUT_RDWR) }
        }
        task.cancel(with: .normalClosure, reason: nil)
    }

    private func finish() {
        end()
        lock.withLock { running -= 1; if running == 0 { Darwin.close(fd) } }
    }

    private var isEnded: Bool { lock.withLock { ended } }
    private func hear(_ d: Date?) { lock.withLock { heard = d } }

    private func send(_ m: URLSessionWebSocketTask.Message) -> Bool {
        let done = DispatchSemaphore(value: 0)
        let ok = OSAllocatedBool()
        task.send(m) { ok.value = $0 == nil; done.signal() }
        done.wait()
        return ok.value
    }
    private final class OSAllocatedBool: @unchecked Sendable { var value = false }

    private func up() {
        var buf = [UInt8](repeating: 0, count: 64 << 10)
        var eof = false, pinged = Date()
        while !isEnded {
            var ready = false
            if eof {
                // It is done sending and may still read. Closed altogether, it
                // isn't there to: only a send tells the two apart.
                Thread.sleep(forTimeInterval: 1)
                if Darwin.send(fd, &buf, 0, 0) < 0, errno == EPIPE { return }
            } else {
                var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                ready = Darwin.poll(&p, 1, 2000) > 0
            }
            if ready {
                let n = Darwin.read(fd, &buf, buf.count)
                if n < 0, errno == EINTR { continue }
                if n > 0 {
                    guard autoreleasepool(invoking: { send(.data(Data(buf[0..<n]))) }) else { return }
                } else {
                    guard !isEnded, send(.string("eof")) else { return }
                    eof = true
                }
            }
            let now = Date()
            // Left asleep (a terminal's own process learns of it here), or
            // the session is over.
            if CloudSleep.isAsleep(host) || expires.map({ $0 <= now }) == true { return }
            if now.timeIntervalSince(pinged) >= 20 {
                pinged = now
                if let h = lock.withLock({ heard }), now.timeIntervalSince(h) > 60 {
                    FatClientLog.log("cloud: a stream went silent")
                    return
                }
                task.sendPing { [weak self] e in if e == nil { self?.lock.withLock { if self?.heard != nil { self?.heard = Date() } } } }
            }
        }
    }

    private func down() {
        while !isEnded {
            let ok = autoreleasepool { () -> Bool in
                let got = DispatchSemaphore(value: 0)
                let box = Box()
                task.receive { box.value = try? $0.get(); got.signal() }
                got.wait()
                guard case .data(let d)? = box.value else { return false }
                hear(nil)
                defer { hear(Date()) }
                return write(d)
            }
            if !ok { return }
        }
    }
    private final class Box: @unchecked Sendable { var value: URLSessionWebSocketTask.Message? }

    private func write(_ d: Data) -> Bool {
        d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}
