import Foundation
import SandboxEngine

// The browser of a machine with no VM (a Mac or PC running a Sidecar). Its
// agents' browser calls come here over the machine's control API, and the
// pages see that machine's localhost through it: the same two routes whether
// it is attached to this app, connected to directly, or behind a server.

/// A stream opened on a machine's control API: `dial` gives a connection to
/// it, and a 200's head is read off; nil otherwise.
enum MachineStream {
    typealias Dial = @Sendable () -> Int32?

    static func open(_ dial: Dial, _ path: String, _ body: [String: Any], headWithin: Int = 20) -> Int32? {
        guard let fd = dial(), fd >= 0 else { return nil }
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let head = "POST \(path) HTTP/1.1\r\nHost: machine\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        FatForward.setReadTimeout(fd, seconds: headWithin)
        guard MachineLinkHub.writeAll(fd, Data(head.utf8) + payload), readOK(fd) else { Darwin.close(fd); return nil }
        FatForward.setReadTimeout(fd, seconds: 0)
        return fd
    }

    /// The reply's head, a byte at a time: what follows it is the stream's.
    private static func readOK(_ fd: Int32) -> Bool {
        var head = [UInt8](), b: UInt8 = 0
        while head.count < 4096 {
            let n = Darwin.read(fd, &b, 1)
            if n < 0, errno == EINTR { continue }
            guard n == 1 else { return false }
            head.append(b)
            if head.suffix(4) == [13, 10, 13, 10] {
                return String(decoding: head, as: UTF8.self).hasPrefix("HTTP/1.1 200")
            }
        }
        return false
    }
}

/// What answers a remote's agents' browser calls with this app's browser.
protocol BrowserRelay: AnyObject {
    @MainActor func stop()
}
extension BrowserMCPRelayClient: BrowserRelay {}
extension BrowserCallRelay: BrowserRelay {}

/// Answers a machine's agents' browser calls with this app's browser. Keeps
/// one `browser-calls` stream parked on the machine; as soon as a call comes
/// down it, another is parked (BrowserCallHub, on the machine).
final class BrowserCallRelay: @unchecked Sendable {
    /// Tells this app's calls from another window's.
    static let client = UUID().uuidString
    /// A stream nobody called on in this long is parked again: over a relayed
    /// path the machine's end can die without this one hearing.
    static let parkedFor: TimeInterval = 180

    private let machine: UUID
    private let dial: MachineStream.Dial
    private let idleMillis: @Sendable () -> Int
    private let answer: @MainActor (String) async -> String?
    private let lock = NSLock()
    private var running = false
    private var fds = Set<Int32>()
    private var parked: Int32 = -1
    private var parkedAt = Date.distantPast
    private var watcher: NSObjectProtocol?

    /// `mirror`: the window is a fat client's, not this app's own.
    init(machine: UUID, mirror: Bool, dial: @escaping MachineStream.Dial,
         answer: @escaping @MainActor (String) async -> String?) {
        self.machine = machine
        self.dial = dial
        self.answer = answer
        idleMillis = { mirror ? ConsolePresence.shared.idleMillis() : ConsolePresence.shared.localIdleMillis() }
        // The machine calls the window used last: it's told again while this
        // one is in use.
        watcher = NotificationCenter.default.addObserver(
            forName: mirror ? ConsolePresence.mirrorUsed : ConsolePresence.localUsed, object: nil, queue: nil
        ) { [weak self] _ in self?.parkAgain() }
    }

    static let windowClosed = "Bromure's window is closed on the user's Mac, and the browser is in it. Ask them to open it, then try again."

    /// A tool result that says why nothing was done.
    static func refusal(_ line: String, _ text: String) -> String? {
        let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        let reply: [String: Any] = ["jsonrpc": "2.0", "id": msg?["id"] ?? NSNull(), "result": [
            "content": [["type": "text", "text": text]], "isError": true]]
        return (try? JSONSerialization.data(withJSONObject: reply)).map { String(decoding: $0, as: UTF8.self) }
    }

    deinit { watcher.map(NotificationCenter.default.removeObserver) }

    func start() {
        lock.lock()
        let was = running
        running = true
        lock.unlock()
        guard !was else { return }
        Thread.detachNewThread { [weak self] in
            var backoff = RelayBackoff()
            while let self, self.isRunning {
                // One pool per dial: a raw Thread never drains its implicit pool.
                autoreleasepool { self.once(&backoff) }
            }
        }
    }

    func stop() {
        // Under the lock: an fd still tracked hasn't been closed.
        lock.lock()
        running = false
        for fd in fds { Darwin.shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Park again with the user's latest activity, unless that was just done.
    private func parkAgain() {
        lock.lock()
        if parked >= 0, Date().timeIntervalSince(parkedAt) > ConsolePresence.usedEvery / 2 {
            Darwin.shutdown(parked, SHUT_RDWR)
        }
        lock.unlock()
    }

    private func once(_ backoff: inout RelayBackoff) {
        guard let fd = MachineStream.open(dial, "/vms/\(machine.uuidString)/browser-calls",
                                          ["client": Self.client, "idleMs": idleMillis()]) else {
            Thread.sleep(forTimeInterval: backoff.next(lived: 0))
            return
        }
        lock.lock()
        guard running else { lock.unlock(); Darwin.close(fd); return }
        fds.insert(fd); parked = fd; parkedAt = Date()
        lock.unlock()
        let opened = Date()
        let line = Self.readLine(fd, within: Self.parkedFor)
        lock.lock(); parked = -1; lock.unlock()
        guard let line else {
            release(fd)
            // Dropped at once, over and over: the machine isn't taking them.
            Thread.sleep(forTimeInterval: backoff.next(lived: Date().timeIntervalSince(opened)))
            return
        }
        backoff = RelayBackoff()
        Thread.detachNewThread { [self] in
            autoreleasepool { serve(fd, line) }
            release(fd)
        }
    }

    private func serve(_ fd: Int32, _ line: String) {
        guard MachineLinkHub.writeAll(fd, Data("bromure-ack\n".utf8)) else { return }
        let done = DispatchSemaphore(value: 0)
        let reply = LockedReply()
        let answer = self.answer
        Task { @MainActor in
            reply.value = await answer(line)
            done.signal()
        }
        done.wait()
        if let text = reply.value { _ = MachineLinkHub.writeAll(fd, Data((text + "\n").utf8)) }
    }

    private final class LockedReply: @unchecked Sendable { var value: String? }

    private func release(_ fd: Int32) {
        lock.lock()
        fds.remove(fd)
        Darwin.close(fd)
        lock.unlock()
    }

    /// One line, waiting at most `within` for it; nil when there's none.
    private static func readLine(_ fd: Int32, within: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(within)
        var data = Data(), buf = [UInt8](repeating: 0, count: 65536)
        while data.count < 16 << 20 {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, Int32(left * 1000) + 1)
            if r < 0, errno != EINTR { return nil }
            guard r > 0 else { continue }
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            data.append(contentsOf: buf[0..<n])
            if let nl = data.firstIndex(of: 0x0A) { return String(decoding: data[..<nl], as: UTF8.self) }
        }
        return nil
    }
}

/// `localhost` in a machine's browser: a SOCKS proxy its VM sends loopback
/// addresses to (and nothing else), which carries them to the same port on
/// the machine. Only ports the agent or the user opened go through — a page
/// from the web can't look around the services on a real computer.
final class MachineLoopbackProxy: @unchecked Sendable {
    let port: Int
    private let lfd: Int32
    private let lock = NSLock()
    private var allowed = Set<Int>()
    private var peer: String?

    /// `tunnel`: a stream to a port on the machine's loopback.
    init?(tunnel: @escaping @Sendable (Int) -> Int32?) {
        let (fd, port) = FatForward.listenEphemeral(bindAll: true)
        guard fd >= 0 else { return nil }
        lfd = fd
        self.port = port
        Thread.detachNewThread { [weak self] in
            var from = sockaddr_in()
            while let cfd = FatForward.acceptConnection(fd, peer: &from, label: "machine-browser") {
                guard let self, self.admits(FatForward.peerIPv4(from)) else { Darwin.close(cfd); continue }
                Thread.detachNewThread { [weak self] in
                    FatForward.handleSocks(cfd) { host, port in
                        guard Self.isLoopback(host), self?.isOpen(port) == true else {
                            FatClientLog.log("machine-browser: refused \(host):\(port)")
                            return nil
                        }
                        return tunnel(port)
                    }
                }
            }
        }
    }

    deinit {
        // Wakes the accept with the listener still this fd.
        Darwin.shutdown(lfd, SHUT_RDWR)
        Darwin.close(lfd)
    }

    /// The machine's own browser VM, by its MAC: other VMs on the switch (a
    /// sandboxed workspace) must not get at this computer through here.
    /// A new VM starts with nothing opened.
    func setPeer(mac: String?) {
        lock.lock(); peer = mac; allowed = []; lock.unlock()
    }

    func open(_ ports: [Int]) {
        lock.lock(); allowed.formUnion(ports.filter { (1...65535).contains($0) }); lock.unlock()
    }

    /// Open the port of a loopback address someone asked for.
    func open(url: String) {
        if let p = Self.loopbackPort(url) { open([p]) }
    }

    func isOpen(_ port: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return allowed.contains(port) }

    private func admits(_ ip: String) -> Bool {
        lock.lock(); let mac = peer; lock.unlock()
        guard let mac else { return false }
        return VMNetSwitch.shared.leasedIP(forMAC: mac) == ip
    }

    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        return h == "localhost" || h.hasSuffix(".localhost") || h == "::1"
            || (h.hasPrefix("127.") && inet_addr(h) != INADDR_NONE)
    }

    /// The port a loopback URL leads to; nil for any other address.
    static func loopbackPort(_ url: String) -> Int? {
        guard let c = URLComponents(string: url), let host = c.host, isLoopback(host) else { return nil }
        if let p = c.port { return p }
        switch c.scheme?.lowercased() {
        case "http", "ws": return 80
        case "https", "wss": return 443
        default: return nil
        }
    }
}
