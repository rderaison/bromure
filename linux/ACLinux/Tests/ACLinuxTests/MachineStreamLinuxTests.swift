import Foundation
import Testing
@testable import ACLinux

/// A client's streams to an attached Sidecar through this daemon (the
/// server in between): `POST /vms/<machine>/browser-calls` (a Bromure window
/// parked for the machine's agents' browser calls, up to minutes at a time)
/// and `POST /vms/<machine>/tunnel` (a page's connection to a port on the
/// machine's loopback). The request reaches the Sidecar as sent, the stream
/// stays open while nothing moves, bytes go both ways as they come, either
/// end's close closes the other, and neither counts as a state change.
@Suite("Streams to an attached machine", .serialized)
struct MachineStreamLinuxTests {
    /// How long each stream sits quiet before bytes move. A client parks up
    /// to 180 s; BROMURE_TEST_STREAM_QUIET runs it that long by hand.
    static var quiet: Double {
        ProcessInfo.processInfo.environment["BROMURE_TEST_STREAM_QUIET"].flatMap(Double.init) ?? 3
    }

    static let streamHead = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"

    /// The Sidecar's end of one parked link: what it was asked, and what it
    /// read after its reply's head.
    final class FakeSidecar: @unchecked Sendable {
        let lock = NSLock()
        var verb = "", requestHead = "", body: [String: Any] = [:], got = Data(), sawEOF = false
        let fd: Int32
        init(fd: Int32) { self.fd = fd }

        func read(_ want: (Data) -> Bool) -> Data? {
            var acc = Data(), b = [UInt8](repeating: 0, count: 65536)
            while !want(acc) {
                let n = Glibc.read(fd, &b, b.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return nil }
                acc.append(contentsOf: b[0..<n])
            }
            return acc
        }

        /// Takes the verb line and the request, answers the stream's head,
        /// then echoes what comes, as it came, until EOF, unless
        /// `closeAfter` bytes came first: then it closes itself.
        func serve(closeAfter: Int? = nil) {
            Thread {
                guard let line = self.read({ $0.contains(10) }) else { return }
                let nl = line.firstIndex(of: 10)!
                var rest = Data(line[(nl + 1)...])
                let verb = String(decoding: line[..<nl], as: UTF8.self)
                // The request: its head, then Content-Length bytes.
                while rest.range(of: Data("\r\n\r\n".utf8)) == nil {
                    guard let more = self.read({ !$0.isEmpty }) else { return }
                    rest.append(more)
                }
                let sep = rest.range(of: Data("\r\n\r\n".utf8))!
                let head = String(decoding: rest[..<sep.lowerBound], as: UTF8.self)
                let length = head.lowercased().components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
                var body = Data(rest[sep.upperBound...])
                while body.count < length {
                    guard let more = self.read({ !$0.isEmpty }) else { return }
                    body.append(more)
                }
                self.lock.lock()
                self.verb = verb; self.requestHead = head
                self.body = (try? JSONSerialization.jsonObject(with: body.prefix(length))) as? [String: Any] ?? [:]
                self.lock.unlock()
                LinuxMachineTests.say(self.fd, MachineStreamLinuxTests.streamHead)
                var b = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = Glibc.read(self.fd, &b, b.count)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { self.lock.lock(); self.sawEOF = true; self.lock.unlock(); break }
                    self.lock.lock(); self.got.append(contentsOf: b[0..<n]); let total = self.got.count; self.lock.unlock()
                    if let closeAfter, total >= closeAfter { break }
                    _ = MachineLinkHub.writeAll(self.fd, Data(b[0..<n]))
                }
                close(self.fd)
            }.start()
        }
        var snapshot: (verb: String, head: String, body: [String: Any], got: Data, eof: Bool) {
            lock.lock(); defer { lock.unlock() }
            return (verb, requestHead, body, got, sawEOF)
        }
    }

    /// A daemon serving its control socket, and a machine attached to it with
    /// one link parked: its Sidecar end.
    static func setUp() async throws -> (Daemon, ControlServer, String, UUID, FakeSidecar, String) {
        let (d, _, dir) = try await DaemonRepairGateTests.daemon()
        let path = dir + "/c.sock"
        let srv = try await ControlServer.start(path: path) { await d.handle($0) }
        let id = UUID()
        var sp: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &sp) == 0)
        let hub = MachineLinkHub.shared
        #expect(hub.park(fd: sp[0], id: id, name: "sidecar-test", owner: nil))
        #expect(hub.decide(id: id, allow: true), "let in")
        #expect(hub.target(method: "POST", path: "/vms/\(id.uuidString)/tunnel", body: [:]) == id)
        return (d, srv, path, id, FakeSidecar(fd: sp[1]), dir)
    }

    static func tearDown(_ d: Daemon, _ srv: ControlServer, _ id: UUID, _ dir: String) async {
        MachineLinkHub.shared.forget(id: id)
        _ = MachineLinkHub.shared.detach(id: id, owner: nil)
        await srv.close()
        await d.shutdown()
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// The client's side: the request, then the reply's head a byte at a
    /// time (MachineStream.open), so what follows is the stream's.
    static func open(_ path: String, _ target: String, _ body: [String: Any]) throws -> (Int32, String) {
        let fd = try #require(LinuxMachineTests.dial(path))
        let payload = try JSONSerialization.data(withJSONObject: body)
        LinuxMachineTests.say(fd, "POST \(target) HTTP/1.1\r\nHost: machine\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(payload.count)\r\nConnection: close\r\n\r\n" + String(decoding: payload, as: UTF8.self))
        setTimeout(fd, 20)
        var head = [UInt8](), b: UInt8 = 0
        while head.count < 4096, head.suffix(4) != [13, 10, 13, 10] {
            guard Glibc.read(fd, &b, 1) == 1 else { break }
            head.append(b)
        }
        return (fd, String(decoding: head, as: UTF8.self))
    }

    static func setTimeout(_ fd: Int32, _ secs: Int) {
        var tv = timeval(tv_sec: secs, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Reads until `n` bytes came, EOF or the receive timeout.
    static func read(_ fd: Int32, count n: Int) -> (Data, eof: Bool) {
        var acc = Data(), b = [UInt8](repeating: 0, count: 65536)
        while acc.count < n {
            let r = Glibc.read(fd, &b, min(b.count, n - acc.count))
            if r < 0, errno == EINTR { continue }
            if r == 0 { return (acc, true) }
            if r < 0 { break }
            acc.append(contentsOf: b[0..<r])
        }
        return (acc, false)
    }

    static func until(_ secs: Double, _ ok: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(secs)
        while !ok() && Date() < end { usleep(20_000) }
        return ok()
    }

    @Test("browser-calls: reaches the Sidecar as sent, stays open while quiet, two ways, the client's close ends it")
    func browserCallsStream() async throws {
        let (d, srv, path, id, sidecar, dir) = try await Self.setUp()
        sidecar.serve()
        let target = "/vms/\(id.uuidString)/browser-calls"
        let (fd, head) = try Self.open(path, target, ["client": "window-1", "idleMs": 1234])
        #expect(head.hasPrefix("HTTP/1.1 200"), "the stream's head: \(head)")
        let asked = sidecar.snapshot
        #expect(asked.verb == "control")
        #expect(asked.head.hasPrefix("POST \(target) HTTP/1.1"), "\(asked.head)")
        #expect(asked.body["client"] as? String == "window-1" && asked.body["idleMs"] as? Int == 1234)

        // Nothing moves for a while (the client parks), and the stream holds.
        try await Task.sleep(for: .seconds(Self.quiet))
        // Every byte value, then 1 MB: echoed back as it was.
        let bytes = Data((0...255).map { UInt8($0) }) + Data(repeating: 0x5A, count: 1 << 20)
        let writer = Thread { _ = MachineLinkHub.writeAll(fd, bytes) }
        writer.start()
        Self.setTimeout(fd, 20)
        let (back, eof) = Self.read(fd, count: bytes.count)
        #expect(!eof && back == bytes, "all of it came back as sent (\(back.count) bytes)")
        #expect(Self.until(5) { sidecar.snapshot.got == bytes }, "the Sidecar got every byte as sent")

        // Quiet again, then a few bytes more: the stream still carries them.
        try await Task.sleep(for: .seconds(Self.quiet))
        _ = MachineLinkHub.writeAll(fd, Data("call".utf8))
        let (echo, _) = Self.read(fd, count: 4)
        #expect(echo == Data("call".utf8))

        // The client goes: the Sidecar's end is closed.
        close(fd)
        #expect(Self.until(5) { sidecar.snapshot.eof }, "the Sidecar sees the client's close")
        await Self.tearDown(d, srv, id, dir)
    }

    @Test("tunnel: the Sidecar's close ends the client's stream")
    func tunnelStreamClosedBySidecar() async throws {
        let (d, srv, path, id, sidecar, dir) = try await Self.setUp()
        sidecar.serve(closeAfter: 4)
        let target = "/vms/\(id.uuidString)/tunnel"
        let (fd, head) = try Self.open(path, target, ["port": 8080])
        defer { close(fd) }
        #expect(head.hasPrefix("HTTP/1.1 200"), "the stream's head: \(head)")
        #expect(sidecar.snapshot.body["port"] as? Int == 8080)
        try await Task.sleep(for: .seconds(Self.quiet))
        _ = MachineLinkHub.writeAll(fd, Data("GET ".utf8))
        // The Sidecar takes four bytes and hangs up (the port's service
        // closed): the client reads EOF, not a timeout.
        Self.setTimeout(fd, 10)
        let (_, eof) = Self.read(fd, count: 1)
        #expect(eof, "the client sees the Sidecar's close")
        #expect(sidecar.snapshot.got == Data("GET ".utf8))
        await Self.tearDown(d, srv, id, dir)
    }

    @Test("a machine's stream routes change nothing /state reports")
    func streamsAreNotMutations() {
        let m = UUID().uuidString
        #expect(!StateGeneration.isMutating("POST", path: "/vms/\(m)/browser-calls"))
        #expect(!StateGeneration.isMutating("POST", path: "/vms/\(m)/tunnel"))
        #expect(!StateGeneration.isMutating("POST", path: "/vms/\(m)/tunnel?x=1"))
        #expect(StateGeneration.isMutating("POST", path: "/vms/\(m)/start"), "the rest still do")
    }
}
