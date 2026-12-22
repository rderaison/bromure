import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import ACLinux

/// An upstream that takes the connection and never answers the TLS
/// handshake is given up on (macOS ee5abc5a9), not waited for without end.
@Suite("Upstream TLS handshake deadline")
struct UpstreamHandshakeTimeoutTests {
    @Test func aSilentPeerFailsTheDial() async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        proxy.upstreamHandshakeTimeout = .milliseconds(300)
        let ip = try #require(Daemon.primaryIPv4(), "a host address (loopback is always refused)")
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        // Accepts, reads, never writes.
        let silent = try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
            .bind(host: ip, port: 0).get()
        let port = try #require(silent.localAddress?.port)
        proxy.routeAllTo = (ip, port)
        let started = Date()
        do {
            let ch = try await proxy.connectUpstream(host: "silent.example.test", port: 443, tls: true,
                                                     pinned: [try #require(MitmProxy.IPAddress(ip))],
                                                     on: group.next()).get()
            ch.close(promise: nil)
            Issue.record("the dial succeeded")
        } catch {
            #expect(Date().timeIntervalSince(started) < 10, "given up on, not waited for: \(error)")
        }
        try await silent.close()
        try await group.shutdownGracefully()
    }
}
