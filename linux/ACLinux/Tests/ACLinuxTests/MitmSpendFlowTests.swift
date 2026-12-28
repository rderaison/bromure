import Foundation
import Glibc
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing
@testable import ACLinux

/// A model provider's stand-in: each request's head as it arrives, then,
/// once its body is whole, a reply that used `output` tokens of Opus.
final class TurnUpstream: @unchecked Sendable {
    let heads = NIOLockedValueBox<[String]>([])
    let channel: Channel
    var port: Int { channel.localAddress!.port! }

    init(host: String, output: Int) throws {
        let heads = self.heads
        channel = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { $0.pipeline.addHandler(Handler(heads, output: output)) }
            .bind(host: host, port: 0).wait()
    }

    func stop() { channel.close(promise: nil) }

    final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let heads: NIOLockedValueBox<[String]>
        let output: Int
        var head: String?
        var left: Int?
        var chunked = false
        var tail = Data()
        init(_ h: NIOLockedValueBox<[String]>, output: Int) { heads = h; self.output = output }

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
            if chunked {
                tail = (tail + d).suffix(5)
                guard tail == Data("0\r\n\r\n".utf8) else { return }
            } else if let l = left {
                left = l - d.count
                guard left! <= 0 else { return }
            }
            let body = #"{"model":"claude-opus-5-6","usage":{"input_tokens":0,"output_tokens":\#(output)}}"#
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(
                string: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")))
                .whenComplete { _ in context.close(promise: nil) }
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
        init(output: Int = 60_000) throws {
            let ip = try #require(Daemon.primaryIPv4(), "a host address (loopback is always blocked)")
            dir = try shortTempDir()
            proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
            proxy.spendLedger = ModelSpendLedger(file: nil)
            proxy.spoolDirectory = dir + "/spool"
            upstream = try TurnUpstream(host: ip, output: output)
            proxy.routeAllTo = (ip, upstream.port)
        }
        func flow() throws -> Int32 {
            let (guest, app) = try GuestEnd.pair()
            proxy.acceptTransparentFlow(appFD: app, profileID: pid, destIP: "198.51.100.9", destPort: 80)
            return guest
        }
        func stop() { upstream.stop(); try? FileManager.default.removeItem(atPath: dir) }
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
