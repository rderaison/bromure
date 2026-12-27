import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import SandboxEngine
import Testing
@testable import ACLinux

/// A listener on a loopback address (127/8 is all this host's). `full`: its
/// queue is taken, so the kernel drops every further SYN: an address that
/// never answers, without leaving the machine.
private final class LoopbackListener {
    let port: Int
    private var fds: [Int32] = []

    init(_ ip: String, port: Int = 0, full: Bool = false) throws {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        fds.append(fd)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        let sa = try SocketAddress(ipAddress: ip, port: port)
        try #require(sa.withSockAddr { p, len in bind(fd, p, socklen_t(len)) } == 0, "bind \(ip): \(errno)")
        try #require(listen(fd, full ? 0 : 16) == 0)
        var a = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        self.port = Int(UInt16(bigEndian: a.sin_port))
        guard full else { return }
        let to = try SocketAddress(ipAddress: ip, port: self.port)
        for _ in 0..<4 {
            let c = socket(AF_INET, Int32(SOCK_STREAM.rawValue | SOCK_NONBLOCK.rawValue), 0)
            _ = to.withSockAddr { p, len in connect(c, p, socklen_t(len)) }
            fds.append(c)
        }
    }

    func stop() { fds.forEach { close($0) }; fds = [] }
}

/// An upstream's checked addresses are dialed at once and the first that
/// answers wins (macOS: UpstreamPinning.connect), so a dead one costs nothing.
@Suite("Upstream address race", .serialized)
struct UpstreamRaceTests {
    @Test func aDeadAddressCostsNothing() async throws {
        let dead = try LoopbackListener("127.0.0.2", full: true), live = try LoopbackListener("127.0.0.3")
        defer { dead.stop(); live.stop() }
        let t0 = ContinuousClock.now
        let ch = try await UpstreamRace.connect([try SocketAddress(ipAddress: "127.0.0.2", port: dead.port),
                                                 try SocketAddress(ipAddress: "127.0.0.3", port: live.port)],
                                                on: MultiThreadedEventLoopGroup.singleton.next()).get()
        #expect(ch.remoteAddress?.ipAddress == "127.0.0.3")
        #expect(ch.isActive && ContinuousClock.now - t0 < .seconds(5))
        try await ch.close()
    }

    @Test func everyAddressIsNamedWhenNoneAnswers() async throws {
        let dead = try LoopbackListener("127.0.0.2", full: true), gone = try LoopbackListener("127.0.0.3")
        defer { dead.stop() }
        let refused = gone.port
        gone.stop()
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let error = await #expect(throws: UpstreamConnectFailed.self) {
            _ = try await UpstreamRace.connect([try SocketAddress(ipAddress: "127.0.0.2", port: dead.port),
                                                try SocketAddress(ipAddress: "127.0.0.3", port: refused)],
                                               timeout: .milliseconds(300), on: loop).get()
        }
        let e = try #require(error)
        #expect("\(e)" == "could not connect on port \(dead.port): 127.0.0.2: timed out after 10 s; 127.0.0.3: Connection refused")
        #expect(UpstreamFailure(e) == .cannotConnect)
        #expect(describeUpstreamError(e, host: "h.example").reason
                == "the host running Bromure AC could not connect to h.example (\(e))")
        let slow = await #expect(throws: UpstreamConnectFailed.self) {
            _ = try await UpstreamRace.connect([try SocketAddress(ipAddress: "127.0.0.2", port: dead.port)],
                                               timeout: .milliseconds(300), on: loop).get()
        }
        #expect(UpstreamFailure(try #require(slow)) == .timedOut, "nothing but timeouts")
        await #expect(throws: UpstreamConnectFailed.self) { _ = try await UpstreamRace.connect([], on: loop).get() }
    }

    @Test func theDatabaseProxysDialRacesToo() throws {
        typealias IP = OpenShellPolicy.IPAddress
        let dead = try LoopbackListener("127.0.0.2", full: true)
        defer { dead.stop() }
        let live = try LoopbackListener("127.0.0.3", port: dead.port)
        let ips = [IP.v4(0x7f00_0002), IP.v4(0x7f00_0003)]
        let t0 = ContinuousClock.now
        let fd = try MitmProxy.connectBlocking(ips, port: dead.port)
        #expect(ContinuousClock.now - t0 < .seconds(5))
        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK == 0, "handed over blocking")
        close(fd)
        live.stop()
        let error = #expect(throws: WireError.self) { _ = try MitmProxy.connectBlocking([ips[1]], port: dead.port) }
        #expect("\(try #require(error))".contains("could not connect on port \(dead.port): 127.0.0.3: Connection refused"))
    }

    /// A raw splice took the first address only.
    @Test func aSpliceReachesTheAddressThatAnswers() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        let dead = try LoopbackListener("127.0.0.2", full: true)
        defer { dead.stop() }
        final class Echo: ChannelInboundHandler {
            typealias InboundIn = ByteBuffer
            func channelActive(context: ChannelHandlerContext) {
                context.writeAndFlush(NIOAny(ByteBuffer(string: "hello ")), promise: nil)   // speaks first
            }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) { context.writeAndFlush(data, promise: nil) }
        }
        let group = MultiThreadedEventLoopGroup.singleton
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandler(Echo()) } }
            .bind(host: "127.0.0.3", port: dead.port).get()
        defer { server.close(promise: nil) }
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair) == 0)
        defer { close(pair[0]) }
        let guest = try await ClientBootstrap(group: group).withConnectedSocket(pair[1]).get()
        let port = dead.port
        guest.eventLoop.execute {
            proxy.splice(guest, to: [.v4(0x7f00_0002), .v4(0x7f00_0003)], port: port, pending: ByteBuffer(string: "ping"))
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var got = ""
        var buf = [UInt8](repeating: 0, count: 64)
        while got.count < 10 {
            let n = read(pair[0], &buf, buf.count)
            guard n > 0 else { break }
            got += String(decoding: buf.prefix(n), as: UTF8.self)
        }
        #expect(got == "hello ping")
    }
}
