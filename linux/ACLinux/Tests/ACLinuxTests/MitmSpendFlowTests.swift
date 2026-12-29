import Foundation
import Glibc
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import Testing
@testable import ACLinux

/// A model provider's stand-in: each request's head as it arrives, then,
/// once its body is whole, a reply that used `output` tokens of Opus
/// (closed 200 ms later: bytes that come after the body still recorded).
/// `received`: every byte after the head, as it came. `readEvery`: reads
/// paced (a slow upstream: the proxy has to wait for it), not while
/// `paused`. `leaf`: TLS, under that certificate.
final class TurnUpstream: @unchecked Sendable {
    let heads = NIOLockedValueBox<[String]>([])
    let received = NIOLockedValueBox(Data())
    /// Connections that ended without a whole body (the proxy closed them).
    let cut = NIOLockedValueBox(0)
    let paused = NIOLockedValueBox(false)
    let channel: Channel
    var port: Int { channel.localAddress!.port! }

    /// `reserve`: room for that much received, taken up front (a test that
    /// measures the process: it grows by what's received, not by copies).
    init(host: String, output: Int, readEvery: TimeAmount? = nil, leaf: (String, String)? = nil, reserve: Int = 0) throws {
        if reserve > 0 { received.withLockedValue { $0.reserveCapacity(reserve) } }
        let (heads, received, cut, paused) = (self.heads, self.received, self.cut, self.paused)
        let tls = try leaf.map { leaf in
            try NIOSSLContext(configuration: .makeServerConfiguration(
                certificateChain: try NIOSSLCertificate.fromPEMBytes(Array(leaf.0.utf8)).map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(leaf.1.utf8), format: .pem))))
        }
        var boot = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        if readEvery != nil { boot = boot.childChannelOption(.autoRead, value: false) }
        channel = try boot
            .childChannelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    if let tls { try ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls)) }
                    try ch.pipeline.syncOperations.addHandler(Handler(heads, received, cut, paused, output: output, readEvery: readEvery))
                }
            }
            .bind(host: host, port: 0).wait()
    }

    func stop() { channel.close(promise: nil) }

    final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let heads: NIOLockedValueBox<[String]>
        let received: NIOLockedValueBox<Data>
        let cut: NIOLockedValueBox<Int>
        let paused: NIOLockedValueBox<Bool>
        let output: Int
        let readEvery: TimeAmount?
        var head: String?
        var left: Int?
        var chunked = false
        var tail = Data()
        var answered = false
        init(_ h: NIOLockedValueBox<[String]>, _ r: NIOLockedValueBox<Data>, _ c: NIOLockedValueBox<Int>,
             _ p: NIOLockedValueBox<Bool>, output: Int, readEvery: TimeAmount?) {
            heads = h; received = r; cut = c; paused = p; self.output = output; self.readEvery = readEvery
        }

        func channelActive(context: ChannelHandlerContext) {
            if readEvery != nil { pace(context) }
            context.fireChannelActive()
        }

        /// A slow reader: one read, then the next a while later.
        func pace(_ context: ChannelHandlerContext) {
            guard let every = readEvery else { return }
            if !paused.withLockedValue({ $0 }) { context.read() }
            context.eventLoop.scheduleTask(in: every) { [self] in
                if context.channel.isActive { pace(context) }
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            if !answered { cut.withLockedValue { $0 += 1 } }
            context.fireChannelInactive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var b = unwrapInboundIn(data)
            var d = Data(b.readBytes(length: b.readableBytes) ?? [])
            if head == nil {
                tail += d
                guard let end = tail.range(of: Data("\r\n\r\n".utf8)) else { return }
                let h = String(decoding: tail[..<end.upperBound], as: UTF8.self)
                head = h
                heads.withLockedValue { $0.append(h) }
                chunked = h.lowercased().contains("transfer-encoding: chunked")
                left = h.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) }
                d = Data(tail[end.upperBound...])
                tail = Data()
            }
            received.withLockedValue { $0 += d }
            guard !answered else { return }
            if chunked {
                tail = (tail + d).suffix(5)
                guard tail == Data("0\r\n\r\n".utf8) else { return }
            } else if let l = left {
                left = l - d.count
                guard left! <= 0 else { return }
            }
            answered = true
            let body = #"{"model":"claude-opus-5-6","usage":{"input_tokens":0,"output_tokens":\#(output)}}"#
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(
                string: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")),
                promise: nil)
            context.eventLoop.scheduleTask(in: .milliseconds(200)) { context.close(promise: nil) }
        }
    }
}

/// Held model turns through the proxy, on real sockets (a transparent flow
/// to an address that's never dialed: `routeAllTo` takes it to the stand-in).
@Suite("Held model turns on the Linux proxy", .serialized)
struct MitmSpendFlowTests {
    final class Rig {
        let dir: String
        let proxy: MitmProxy
        let pid = UUID()
        let upstream: TurnUpstream
        init(output: Int = 60_000, readEvery: TimeAmount? = nil, leaf: (String, String)? = nil,
             roots: [NIOSSLCertificate] = [], reserve: Int = 0) throws {
            let ip = try #require(Daemon.primaryIPv4(), "a host address (loopback is always blocked)")
            dir = try shortTempDir()
            proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true), extraRoots: roots)
            proxy.spendLedger = ModelSpendLedger(file: nil)
            proxy.spoolDirectory = dir + "/spool"
            upstream = try TurnUpstream(host: ip, output: output, readEvery: readEvery, leaf: leaf, reserve: reserve)
            proxy.routeAllTo = (ip, upstream.port)
        }
        func flow() throws -> Int32 {
            let (guest, app) = try GuestEnd.pair()
            proxy.acceptTransparentFlow(appFD: app, profileID: pid, destIP: "198.51.100.9", destPort: 80)
            return guest
        }
        /// A guest whose TLS the proxy has already ended (the reader on the
        /// plain side, as after its TLS server): the upstream dialed over TLS.
        func tlsFlow() async throws -> (Int32, Channel) {
            let (guest, app) = try GuestEnd.pair()
            let (proxy, pid) = (self.proxy, self.pid)
            let ch = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { $0.pipeline.addHandler(RequestReader(proxy: proxy, profileID: pid, host: "api.anthropic.com",
                                                                          port: 443, tls: true,
                                                                          pinned: [MitmProxy.IPAddress("198.51.100.9")!])) }
                .withConnectedSocket(app).get()
            return (guest, ch)
        }
        /// Counted against a budget it can't reach: what was spent is kept.
        func counting(_ conversation: String) {
            proxy.spendLedger.setBudgets([UUID(): .init(profileID: pid, conversations: [conversation], dollars: 1000)])
        }
        func spent(_ conversation: String) -> Double { proxy.spendLedger.spend(pid, [conversation]).dollars }
        func stop() { upstream.stop(); try? FileManager.default.removeItem(atPath: dir) }
    }

    /// A chunked request: its head, then `body` in chunks of uneven sizes.
    static func chunkedRequest(_ body: Data) -> Data {
        var out = Data("POST /v1/messages HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let sizes = [100_003, 7, 1 << 20, 65_536, 333_333]
        var at = body.startIndex, i = 0
        while at < body.endIndex {
            let n = min(sizes[i % sizes.count], body.endIndex - at)
            out += Data((String(n, radix: 16) + "\r\n").utf8) + body[at..<at + n] + Data("\r\n".utf8)
            at += n; i += 1
        }
        return out + Data("0\r\n\r\n".utf8)
    }

    /// `wire` read strictly as a chunked body: its data, the last chunks
    /// seen (one, for a body sent whole), and what came after the first.
    static func dechunk(_ wire: Data) -> (body: Data, lastChunks: Int, after: Data) {
        var body = Data(), at = wire.startIndex
        while let eol = wire[at...].range(of: Data("\r\n".utf8)),
              let n = Int(String(decoding: wire[at..<eol.lowerBound], as: UTF8.self), radix: 16) {
            let start = eol.upperBound
            if n == 0 {
                guard wire[start...].starts(with: Data("\r\n".utf8)) else { break }
                let after = Data(wire[(start + 2)...])
                return (body, 1 + (after.starts(with: Data("0\r\n\r\n".utf8)) ? 1 : 0), after)
            }
            guard wire.endIndex - start >= n + 2 else { break }
            body += wire[start..<start + n]
            at = start + n + 2
        }
        return (body, 0, Data(wire[at...]))
    }

    /// This process's descriptor on a spool in `dir` (a nameless file:
    /// "<dir>/#<inode> (deleted)").
    static func spoolFD(in dir: String) -> Int32? {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd")) ?? [] {
            guard let fd = Int32(name),
                  let to = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(name)"),
                  to.hasPrefix(dir + "/") else { continue }
            return fd
        }
        return nil
    }

    static func head(type: String, length: Int, session: String? = nil, path: String = "/v1/messages") -> String {
        "POST \(path) HTTP/1.1\r\nHost: api.anthropic.com\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\n"
            + (session.map { "x-claude-code-session-id: \($0)\r\n" } ?? "") + "\r\n"
    }

    /// A turn of `size` bytes that only its body names (Claude's metadata).
    static func headlessTurn(_ conversation: String, size: Int) -> Data {
        let pre = #"{"model":"claude-opus-5-6","metadata":{"user_id":"user_x_account__session_\#(conversation)"},"messages":[{"role":"user","content":""#
        let post = #""}]}"#
        return Data(pre.utf8) + Data(repeating: UInt8(ascii: "x"), count: size - pre.utf8.count - post.utf8.count) + Data(post.utf8)
    }

    /// Blocking: all of `d` into the guest's end (the proxy reads it).
    static func sendAll(_ fd: Int32, _ d: Data) {
        d.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Glibc.send(fd, raw.baseAddress! + off, min(1 << 20, raw.count - off), Int32(MSG_NOSIGNAL))
                if n <= 0 { if errno == EINTR { continue }; return }
                off += n
            }
        }
    }

    static func until(_ seconds: Double = 10, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return cond()
    }

    static func rss() -> Int {
        let f = (try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8)) ?? ""
        return (Int(f.split(separator: " ").dropFirst().first ?? "") ?? 0) * Int(sysconf(Int32(_SC_PAGESIZE)))
    }

    @Test func aLargeUploadStreamsWithoutWaitingForItsEnd() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let open = SpendSpool.openCount(in: rig.dir + "/spool")
        let guest = try rig.flow(); defer { close(guest) }
        // 20 MB declared, 9 sent: an upload is never held for its end.
        let h = Self.head(type: "multipart/form-data; boundary=b", length: 20 << 20, path: "/v1/files")
        let part = Data(h.utf8) + Data(repeating: 0x41, count: 9 << 20)
        let sender = Task.detached { Self.sendAll(guest, part) }
        #expect(await Self.until { rig.upstream.heads.withLockedValue { $0.count } == 1 }, "the head went up before the body's end")
        #expect(rig.upstream.heads.withLockedValue { $0.first?.hasPrefix("POST /v1/files") } == true)
        #expect(SpendSpool.openCount(in: rig.dir + "/spool") == open, "nothing held")
        shutdown(guest, Int32(SHUT_RDWR))
        _ = await sender.value
    }

    @Test func twoLargeTurnsHeldAtOnceStayOnDiskAndGoWithTheirGuests() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let open = SpendSpool.openCount(in: rig.dir + "/spool")
        let size = 40 << 20
        let turn = Self.headlessTurn("ffff-6666", size: size)
        let parts = [Data(Self.head(type: "application/json", length: size).utf8) + turn.prefix(size - 1024)]
        let guests = try [rig.flow(), rig.flow()]
        let before = Self.rss()
        let senders = guests.map { g in Task.detached { Self.sendAll(g, parts[0]) } }
        for s in senders { _ = await s.value }
        #expect(await Self.until { SpendSpool.openCount(in: rig.dir + "/spool") == open + 2 })
        let grew = Self.rss() - before
        // 80 MB taken in; held in memory they'd be at least that.
        #expect(grew < 24 << 20, "RSS grew \(grew >> 20) MB holding 2 × 40 MB")
        #expect(rig.upstream.heads.withLockedValue { $0.isEmpty }, "held until whole")
        // A guest that hangs up mid-hold frees what it held.
        for g in guests { close(g) }
        #expect(await Self.until { SpendSpool.openCount(in: rig.dir + "/spool") == open }, "the spools went with their guests")
    }

    /// A held chunked turn of many pieces goes up as it came: the same
    /// bytes, framed again, with exactly one last chunk and nothing after
    /// it, to an upstream that drains at once (a piece's flush makes it
    /// writable again inside the write) and to a slow one (the pump waits
    /// for it, and is woken again); over TLS too, where a piece's flush
    /// calls the pump again inside the write.
    @Test(arguments: [false, true], [false, true])
    func aHeldChunkedTurnGoesUpWholeWithOneLastChunk(slowUpstream: Bool, tls: Bool) async throws {
        let ca = try TestCA("test model CA")
        let rig = try Rig(output: 1000, readEvery: slowUpstream ? .milliseconds(1) : nil,
                          leaf: tls ? try ca.leaf("api.anthropic.com", dns: ["api.anthropic.com"], client: false) : nil,
                          roots: [ca.nio])
        defer { rig.stop() }
        rig.counting("abab-1212")
        let turn = Self.headlessTurn("abab-1212", size: 12 << 20)
        let (g, ch): (Int32, Channel?) = tls ? try await rig.tlsFlow() : (try rig.flow(), nil)
        defer { ch?.close(promise: nil); close(g) }
        let sender = Task.detached { Self.sendAll(g, Self.chunkedRequest(turn)) }
        let reply = GuestEnd.readAll(g) ?? "TIMEOUT"
        _ = await sender.value
        #expect(reply.hasPrefix("HTTP/1.1 200"), "\(reply.prefix(200))")
        #expect(await Self.until { rig.spent("abab-1212") > 0 }, "held (its body named it) and counted")
        try await Task.sleep(for: .milliseconds(300))   // anything after the body reaches the upstream before it closes
        let (body, lastChunks, after) = Self.dechunk(rig.upstream.received.withLockedValue { $0 })
        #expect(body.count == turn.count && body == turn, "the body as it came (\(body.count) of \(turn.count) bytes)")
        #expect(lastChunks == 1 && after.isEmpty, "one last chunk, nothing after it (\(after.count) stray bytes)")
        #expect(rig.upstream.heads.withLockedValue { $0.count } == 1)
    }

    /// A held body whose spool can't be read back (shortened under the
    /// pump) is never sent as whole: no last chunk, the upstream closed,
    /// the guest told why, the spool let go.
    @Test func aHeldBodyThatCantBeReadBackIsNeverSentAsWhole() async throws {
        let rig = try Rig(output: 1000, readEvery: .milliseconds(2))
        defer { rig.stop() }
        let open = SpendSpool.openCount(in: rig.dir + "/spool")
        let turn = Self.headlessTurn("cdcd-3434", size: 40 << 20)
        let g = try rig.flow(); defer { close(g) }
        let sender = Task.detached { Self.sendAll(g, Self.chunkedRequest(turn)) }
        _ = await sender.value
        // The upstream stops reading once the pump began: the pump waits.
        #expect(await Self.until { rig.upstream.heads.withLockedValue { $0.count } == 1 })
        rig.upstream.paused.withLockedValue { $0 = true }
        try await Task.sleep(for: .milliseconds(300))
        let sent = rig.upstream.received.withLockedValue { $0.count }
        let fd = try #require(Self.spoolFD(in: rig.dir + "/spool"))
        #expect(ftruncate(fd, 24 << 20) == 0)
        rig.upstream.paused.withLockedValue { $0 = false }
        let reply = GuestEnd.readAll(g) ?? "TIMEOUT"
        #expect(reply.hasPrefix("HTTP/1.1 502") && reply.contains("budget_hold_read_failed"), "\(reply.prefix(300))")
        #expect(await Self.until { rig.upstream.cut.withLockedValue { $0 } == 1 }, "the upstream closed, its body not whole")
        let (body, lastChunks, _) = Self.dechunk(rig.upstream.received.withLockedValue { $0 })
        #expect(lastChunks == 0, "no last chunk")
        #expect(body.count <= 24 << 20 && body == turn.prefix(body.count), "\(body.count) bytes, from the start (\(sent) before the cut)")
        #expect(await Self.until { SpendSpool.openCount(in: rig.dir + "/spool") == open }, "the spool let go")
    }

    /// Over TLS (the flush fix): a held 40 MB turn goes up whole, a piece at
    /// a time to a slow upstream, without the body piling up in memory on
    /// its way (unflushed writes in the TLS handler, which the channel's
    /// writability doesn't count).
    @Test func aHeldTurnGoesUpOverTLSAPieceAtATime() async throws {
        let ca = try TestCA("test model CA")
        let rig = try Rig(output: 1000, readEvery: .milliseconds(1),
                          leaf: try ca.leaf("api.anthropic.com", dns: ["api.anthropic.com"], client: false), roots: [ca.nio],
                          reserve: 48 << 20)
        defer { rig.stop() }
        rig.counting("efef-5656")
        let turn = Self.headlessTurn("efef-5656", size: 40 << 20)
        let wire = Self.chunkedRequest(turn)
        let (g, ch) = try await rig.tlsFlow()
        defer { ch.close(promise: nil); close(g) }
        // The stand-in upstream is in this process: what it has received
        // (in room reserved for it) isn't the proxy's.
        let received = rig.upstream.received
        let before = Self.rss()
        let peak = NIOLockedValueBox(before)
        let done = NIOLockedValueBox(false)
        let sampler = Task.detached {
            while !done.withLockedValue({ $0 }) {
                let r = Self.rss() - received.withLockedValue { $0.count }
                peak.withLockedValue { $0 = max($0, r) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        let sender = Task.detached { Self.sendAll(g, wire) }
        // The pump starts with the head upstream: the peak until then is
        // the hold's (the chunked body read up to the inline cap before it's
        // held, and what the allocator keeps of it), not the upload's.
        let heads = rig.upstream.heads
        let atPump = Task.detached { () -> Int in
            while heads.withLockedValue({ $0.isEmpty }) { try? await Task.sleep(for: .milliseconds(1)) }
            return peak.withLockedValue { $0 }
        }
        let reply = GuestEnd.readAll(g) ?? "TIMEOUT"
        done.withLockedValue { $0 = true }
        _ = await sender.value
        _ = await sampler.value
        let held = await atPump.value
        #expect(reply.hasPrefix("HTTP/1.1 200"), "\(reply.prefix(200))")
        // Measured: +0 MB with each piece flushed; +72 MB with the pieces
        // flushed only at the end (the body, and its ciphertext, in memory).
        let grew = peak.withLockedValue { $0 } - held
        #expect(grew < 16 << 20, "RSS grew \(grew >> 20) MB (less what the upstream received) while a held 40 MB turn went up over TLS (\((held - before) >> 20) MB while it was held)")
        try await Task.sleep(for: .milliseconds(300))
        let (body, lastChunks, after) = Self.dechunk(rig.upstream.received.withLockedValue { $0 })
        #expect(body == turn, "the body as it came (\(body.count) of \(turn.count) bytes)")
        #expect(lastChunks == 1 && after.isEmpty)
        #expect(await Self.until { rig.spent("efef-5656") > 0 }, "held and counted")
    }

    @Test func aTurnOnlyItsBodyNamesIsCountedThenRefusedPastItsBudget() async throws {
        let rig = try Rig(output: 60_000)   // $1.20 a turn
        defer { rig.stop() }
        rig.proxy.spendLedger.setBudgets([UUID(): .init(profileID: rig.pid, conversations: ["eeee-5555"], dollars: 1)])
        let size = 9_400_000
        let turn = Data(Self.head(type: "application/json", length: size).utf8) + Self.headlessTurn("eeee-5555", size: size)
        let first = try rig.flow(); defer { close(first) }
        let s1 = Task.detached { Self.sendAll(first, turn) }
        let reply = GuestEnd.readAll(first) ?? "TIMEOUT"
        _ = await s1.value
        #expect(reply.hasPrefix("HTTP/1.1 200"), "\(reply.prefix(200))")
        #expect(await Self.until { rig.proxy.spendLedger.spend(rig.pid, ["eeee-5555"]).dollars >= 1.2 }, "counted")
        let second = try rig.flow(); defer { close(second) }
        let s2 = Task.detached { Self.sendAll(second, turn) }
        let refused = GuestEnd.readAll(second) ?? "TIMEOUT"
        _ = await s2.value
        #expect(refused.hasPrefix("HTTP/1.1 402 ") && refused.contains("bromure_budget_used_up"), "\(refused.prefix(200))")
        #expect(rig.upstream.heads.withLockedValue { $0.count } == 1, "the refused turn never went up")
    }
}
