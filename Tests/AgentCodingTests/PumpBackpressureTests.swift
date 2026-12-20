import Foundation
import Testing
import NIOCore
import NIOPosix
import NIOSSH
@testable import bromure_ac

/// Finding: "SSH read pump can outrun the new backpressure check". The pump
/// looked at `isWritable` on its own queue right after handing a write to the
/// loop -- the state from before that write -- and handled only a writable
/// change, so a fast control socket queued its whole reply in the channel
/// while the loop was busy or the link slow. Now what the pump has in flight
/// is bounded, and writability is taken as the loop reports it, both ways.
@Suite("SSH bridge: the read pump keeps a bounded amount in flight")
struct PumpBackpressureTests {
    /// Holds every write's promise, like a client that hasn't taken the data
    /// yet -- the channel stays writable, so only the in-flight bound stops
    /// the pump. Fails what it holds on close.
    private final class HeldWrites: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = SSHChannelData
        private let lock = NSLock()
        private var held: [(EventLoopPromise<Void>, Int)] = []
        private var total = 0
        var bytes: Int { lock.lock(); defer { lock.unlock() }; return total }
        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            let d = unwrapOutboundIn(data)
            guard case .byteBuffer(let bb) = d.data else { promise?.succeed(()); return }
            lock.lock(); total += bb.readableBytes
            if let promise { held.append((promise, bb.readableBytes)) }
            lock.unlock()
        }
        func flush(context: ChannelHandlerContext) {}
        /// Complete the writes held so far (on the loop).
        func complete() {
            lock.lock(); let ps = held; held.removeAll(); lock.unlock()
            for (p, _) in ps { p.succeed(()) }
        }
        func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
            lock.lock(); let ps = held; held.removeAll(); lock.unlock()
            for (p, _) in ps { p.fail(ChannelError.ioOnClosedChannel) }
            context.close(mode: mode, promise: promise)
        }
        func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
            promise?.succeed(())
        }
    }

    /// A Unix socket whose one connection gets `size` bytes as fast as it
    /// takes them (a large control-plane reply), and stays open.
    private func controlSocket(size: Int) throws -> (path: String, listener: Int32, conn: () -> Int32) {
        let path = NSTemporaryDirectory() + "pump-bp-\(UUID().uuidString.prefix(8)).sock"
        let l = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(raw.count))) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(l, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(ok == 0)
        listen(l, 1)
        let lock = NSLock()
        var accepted: Int32 = -1
        Thread.detachNewThread {
            let c = accept(l, nil, nil)
            guard c >= 0 else { return }
            // Closed under a blocked write at the end: EPIPE, not SIGPIPE.
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            lock.lock(); accepted = c; lock.unlock()
            let chunk = [UInt8](repeating: 0x61, count: 1 << 16)
            var left = size
            while left > 0 {
                let n = chunk.withUnsafeBytes { write(c, $0.baseAddress, min(left, $0.count)) }
                if n <= 0 { return }
                left -= n
            }
        }
        return (path, l, { lock.lock(); defer { lock.unlock() }; return accepted })
    }

    @Test("a fast fd with nothing taken stops at the in-flight bound, and goes on once writes complete")
    func boundedInFlight() async throws {
        let size = 8 << 20
        let (path, listener, conn) = try controlSocket(size: size)
        defer { close(listener); unlink(path); let c = conn(); if c >= 0 { close(c) } }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var sv: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
        defer { close(sv[1]) }
        let held = HeldWrites()
        let handler = SSHPTYSessionHandler(menuExe: "/usr/bin/false", user: "test", controlSocketPath: path)
        let channel = try await NIOPipeBootstrap(group: group)
            .channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandlers([held, handler])
                }
            }
            .takingOwnershipOfDescriptor(inputOutput: sv[0]).get()
        channel.pipeline.fireUserInboundEventTriggered(
            SSHChannelRequestEvent.ExecRequest(command: FatClient.controlVerb, wantReply: false))
        try await Task.sleep(for: .milliseconds(500))

        // Before the fix: all 8 MB read and queued, nothing ever completed.
        let first = held.bytes
        let state = handler.pumpStateForTesting()
        #expect(first >= SSHPTYSessionHandler.maxPumpInFlight)
        #expect(first < SSHPTYSessionHandler.maxPumpInFlight + (1 << 16) * 2, "\(first) bytes queued")
        #expect(state.paused)

        // The client takes them: the pump goes on, to the next bound.
        try await channel.eventLoop.submit { held.complete() }.get()
        try await Task.sleep(for: .milliseconds(500))
        #expect(held.bytes > first)
        #expect(held.bytes - first < SSHPTYSessionHandler.maxPumpInFlight + (1 << 16) * 2)

        let atClose = held.bytes
        try await channel.close()
        try await channel.closeFuture.get()
        // Wait through the pump queue after the held writes fail. A failure
        // must not be treated as a successful drain that frees more capacity.
        let final = handler.pumpStateForTesting()
        #expect(final.inFlight == 0)
        #expect(held.bytes == atClose)
        try await group.shutdownGracefully()
    }
}
