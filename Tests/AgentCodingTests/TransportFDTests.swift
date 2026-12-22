import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Testing
@testable import bromure_ac

/// The byte pumps of the remote transport: who writes to a descriptor, and
/// when it's closed.
@Suite("Remote transport: descriptors")
struct TransportFDTests {
    private static func pair() -> (Int32, Int32) {
        var p: [Int32] = [0, 0], one: Int32 = 1
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &p)
        for fd in p { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        return (p[0], p[1])
    }

    /// Runs `body` on a thread; false when it hasn't ended in `seconds`.
    private static func ends(within seconds: Double, _ body: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { body(); done.signal() }
        return done.wait(timeout: .now() + seconds) == .success
    }

    private static func writeAll(_ fd: Int32, _ n: Int) {
        let chunk = [UInt8](repeating: 0x61, count: 1 << 16)
        var left = n
        while left > 0 { let w = write(fd, chunk, min(left, chunk.count)); if w <= 0 { return }; left -= w }
    }

    private static func readAll(_ fd: Int32, atMost: Int = .max) -> Int {
        var buf = [UInt8](repeating: 0, count: 1 << 16), got = 0
        while got < atMost { let r = read(fd, &buf, buf.count); if r <= 0 { break }; got += r }
        return got
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var v: T
        init(_ v: T) { self.v = v }
        var value: T { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
    }

    // MARK: splice

    @Test("a splice carries heavy traffic both ways, and closes both ends once")
    func spliceBothWays() {
        let (near, a) = Self.pair(), (b, far) = Self.pair()
        let spliced = DispatchSemaphore(value: 0)
        Thread.detachNewThread { FatForward.splice(a, b); spliced.signal() }
        // The far end answers each chunk before it reads the next.
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while case let r = read(far, &buf, buf.count), r > 0 { Self.writeAll(far, r * 4) }
            shutdown(far, SHUT_WR)
        }
        let got = Box(0), n = 4 << 20
        let finished = Self.ends(within: 20) {
            let reader = DispatchSemaphore(value: 0)
            Thread.detachNewThread { got.value = Self.readAll(near); reader.signal() }
            Self.writeAll(near, n)
            shutdown(near, SHUT_WR)
            reader.wait()
        }
        #expect(finished && got.value == n * 4, "\(got.value) of \(n * 4) bytes came back")
        #expect(spliced.wait(timeout: .now() + 5) == .success)
        close(near); close(far)
    }

    @Test("a dead peer ends a splice, both ways")
    func spliceStalled() {
        let (near, a) = Self.pair(), (b, far) = Self.pair()
        var tv = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(b, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Thread.detachNewThread { Self.writeAll(near, 8 << 20) }   // `far` never reads
        #expect(Self.ends(within: 10) { FatForward.splice(a, b) })
        close(near); close(far)
    }

    // MARK: The dialer's pump

    private final class TakesWrites: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = SSHChannelData
        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
        func flush(context: ChannelHandlerContext) {}
        func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
            promise?.succeed(())
        }
    }

    @Test("the dialer's pump reads an app that writes before it reads, and gives it every byte after the channel closed")
    func dialerPump() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (pumpFD, app) = Self.pair(), (chan, other) = Self.pair()
        let channel = try await NIOPipeBootstrap(group: group)
            .channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandlers([TakesWrites(), ExecFDPumpHandler(command: "t", fd: pumpFD)])
                }
            }
            .takingOwnershipOfDescriptor(inputOutput: chan).get()
        // More than the socketpair holds, before the app reads any of it.
        let inbound = 1 << 20
        channel.pipeline.fireChannelRead(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(
            ByteBuffer(repeating: 0x62, count: inbound)))))
        try await Task.sleep(for: .milliseconds(200))
        let wrote = Self.ends(within: 5) { Self.writeAll(app, 2 << 20) }
        #expect(wrote, "the app's write waited for the app to read")
        channel.close(promise: nil)
        try await Task.sleep(for: .milliseconds(100))
        // Still writing after the close, then it reads.
        #expect(Self.ends(within: 5) { Self.writeAll(app, 1 << 20) })
        let got = Box(0)
        #expect(Self.ends(within: 5) { got.value = Self.readAll(app) })
        #expect(got.value == inbound)
        close(app); close(other)
        try? await group.shutdownGracefully()
    }

    // MARK: The SSH server's session channel

    /// Never completes a request's promise: the channel stays open after the
    /// exit status, as with a client slow to take it.
    private final class KeepsOpen: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = SSHChannelData
        let out = Box("")
        private var events: [EventLoopPromise<Void>] = []
        func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            if case .byteBuffer(let b) = unwrapOutboundIn(data).data { out.value += String(buffer: b) }
            promise?.succeed(())
        }
        func flush(context: ChannelHandlerContext) {}
        func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
            if let promise { events.append(promise) }
        }
        func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
            for p in events { p.fail(ChannelError.ioOnClosedChannel) }
            events = []
            context.close(mode: mode, promise: promise)
        }
    }

    private static func session(menu: String, control: String, forward: Int32? = nil)
        async throws -> (Channel, KeepsOpen, Int32, MultiThreadedEventLoopGroup) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (chan, other) = pair(), keeps = KeepsOpen()
        let handler = SSHPTYSessionHandler(menuExe: menu, user: "test", controlSocketPath: control)
        let channel = try await NIOPipeBootstrap(group: group)
            .channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture { try ch.pipeline.syncOperations.addHandlers([keeps, handler]) }
            }
            .takingOwnershipOfDescriptor(inputOutput: chan).get()
        return (channel, keeps, other, group)
    }

    private static func end(_ ch: Channel, _ other: Int32, _ group: MultiThreadedEventLoopGroup) async {
        try? await ch.close()
        // The pump's own queue lets go of the channel before its loop goes.
        try? await Task.sleep(for: .milliseconds(300))
        close(other)
        try? await group.shutdownGracefully()
    }

    private static func send(_ ch: Channel, _ s: String) {
        ch.pipeline.fireChannelRead(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: s)))))
    }

    private static func script(_ body: String) throws -> String {
        let path = NSTemporaryDirectory() + "menu-\(UUID().uuidString.prefix(8)).sh"
        try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    @Test("bytes sent after the menu ended aren't written to whatever has its number now")
    func nothingAfterTheEnd() async throws {
        let menu = try Self.script("exit 0")
        defer { unlink(menu) }
        let (ch, _, other, group) = try await Self.session(menu: menu, control: "/nonexistent")
        ch.pipeline.fireUserInboundEventTriggered(SSHChannelRequestEvent.ShellRequest(wantReply: false))
        try await Task.sleep(for: .milliseconds(700))
        // One of these gets the closed number.
        let reuse = (0..<40).map { _ in Self.pair() }
        Self.send(ch, "stray")
        try await Task.sleep(for: .milliseconds(200))
        var got = 0
        for (a, b) in reuse {
            for fd in [a, b] {
                var c = [UInt8](repeating: 0, count: 16)
                got += max(0, recv(fd, &c, c.count, MSG_DONTWAIT))
            }
            close(a); close(b)
        }
        #expect(got == 0, "\(got) bytes went to another connection")
        await Self.end(ch, other, group)
    }

    @Test("what was typed before the menu started reaches it, in order")
    func earlyInput() async throws {
        let menu = try Self.script("stty -echo; read a; read b; echo \"got $a $b\"")
        defer { unlink(menu) }
        let (ch, keeps, other, group) = try await Self.session(menu: menu, control: "/nonexistent")
        Self.send(ch, "one\n")
        ch.pipeline.fireUserInboundEventTriggered(SSHChannelRequestEvent.ShellRequest(wantReply: false))
        Self.send(ch, "two\n")
        for _ in 0..<100 where !keeps.out.value.contains("got") { try await Task.sleep(for: .milliseconds(50)) }
        #expect(keeps.out.value.contains("got one two"), Comment(rawValue: keeps.out.value))
        await Self.end(ch, other, group)
    }

    @Test("a menu whose client left is reaped, and killed if it won't go", arguments: [
        ("trap 'exit 0' HUP; while :; do sleep 0.1; done", 5.0), ("trap '' HUP; while :; do sleep 0.1; done", 0.5),
    ])
    func reaped(body: String, grace: Double) async throws {
        let sh = try Self.script(body)
        defer { unlink(sh) }
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(sh), nil]
        defer { free(argv[0]) }
        // A dispatch thread blocks SIGHUP, and a child inherits the mask.
        var attr: posix_spawnattr_t?, none = sigset_t()
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGMASK))
        try #require(posix_spawn(&pid, sh, nil, &attr, &argv, nil) == 0)
        try await Task.sleep(for: .milliseconds(300))
        SSHPTYSessionHandler.hangUp(pid, grace: grace)
        // A zombie still answers kill(0); a reaped one doesn't.
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    // MARK: UDP through the tunnel

    @Test("a guest that stops taking its datagrams doesn't hold the packet reader, nor the tunnel's stop")
    func udpDropsWhenFull() async throws {
        let (fd, guest) = Self.pair()
        let ch = UDPChannel(host: RemoteHost(name: "t", address: "x", port: 1, user: "u"), guestIP: 1, targetIP: "10.0.0.2", udpDial: { _, _ in fd },
                            emit: { _ in }, onClosed: { _ in })
        let payload = [UInt8](repeating: 7, count: 1400)[...]
        ch.send(srcIP: 2, srcPort: 3, dstPort: 4, payload: payload)
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.ends(within: 5) { for _ in 0..<4000 { ch.send(srcIP: 2, srcPort: 3, dstPort: 4, payload: payload) } })
        #expect(Self.ends(within: 5) { ch.close() })
        // What did go out is whole frames, up to where the channel closed.
        let got = Box(0)
        #expect(Self.ends(within: 5) { got.value = Self.readAll(guest) })
        #expect(got.value > 0)
        close(guest)
    }

    @Test("a reply larger than a datagram can be is skipped; the next one arrives")
    func udpOversizedReply() async throws {
        let (fd, guest) = Self.pair(), packets = Box<[[UInt8]]>([])
        let ch = UDPChannel(host: RemoteHost(name: "t", address: "x", port: 1, user: "u"), guestIP: 0x0a000002, targetIP: "10.0.0.2", udpDial: { _, _ in fd },
                            emit: { packets.value.append($0) }, onClosed: { _ in })
        ch.send(srcIP: 2, srcPort: 3, dstPort: 4, payload: [1])
        func reply(_ body: Int) {
            let f = [UInt8(body >> 8), UInt8(body & 0xff), 0, 0, 0, 2, 0, 3, 0, 4] + [UInt8](repeating: 9, count: body - 8)
            var off = 0
            while off < f.count { let w = f.withUnsafeBytes { write(guest, $0.baseAddress! + off, f.count - off) }; if w <= 0 { return }; off += w }
        }
        Thread.detachNewThread { reply(65_535); reply(8 + 65_507); reply(12) }
        for _ in 0..<100 where packets.value.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(packets.value.map(\.count) == [65_535, 28 + 4])
        ch.close(); close(guest)
    }

    // MARK: The CLI's terminal

    @Test("terminal output is written whole to a terminal that takes it slowly")
    func terminalOutput() {
        let (out, tty) = Self.pair()
        _ = fcntl(out, F_SETFL, fcntl(out, F_GETFL) | O_NONBLOCK)
        let got = Box(0), n = 1 << 20
        Thread.detachNewThread { usleep(100_000); got.value = Self.readAll(tty, atMost: n) }
        #expect(Self.ends(within: 10) { InteractiveExec.writeAll(out, [UInt8](repeating: 1, count: n)) })
        for _ in 0..<100 where got.value < n { usleep(20_000) }
        #expect(got.value == n)
        close(out); close(tty)
    }
}

@Suite("Router port mapping")
struct PortMappingFateTests {
    @Test("a mapping that arrives after serving stopped or moved is released, unless the same port is served again")
    func fate() {
        #expect(P2PBroker.mappingFate(cancelled: false, servingPort: 2222, port: 2222) == .keep)
        #expect(P2PBroker.mappingFate(cancelled: true, servingPort: nil, port: 2222) == .release)
        #expect(P2PBroker.mappingFate(cancelled: true, servingPort: 2200, port: 2222) == .release)
        #expect(P2PBroker.mappingFate(cancelled: true, servingPort: 2222, port: 2222) == .leave)
    }
}

@Suite("Guest sockets that say nothing")
struct SilentGuestTests {
    /// Not async: it must not need the pool it measures.
    @Test("more silent ssh-agent and AWS connections than cores leave the app's async work running")
    func silentConnections() {
        let agent = SSHAgentServer(consent: ConsentBroker()), aws = AWSCredentialServer(consent: ConsentBroker())
        let guests = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { i -> Int32 in
            var p: [Int32] = [0, 0]
            _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &p)
            if i % 4 == 3 { aws.accept(fd: p[1], profileID: UUID()) } else { agent.accept(fd: p[1], profileID: UUID()) }
            return p[0]
        }
        defer { guests.forEach { close($0) } }
        usleep(300_000)
        let ran = DispatchSemaphore(value: 0)
        Task.detached { ran.signal() }
        #expect(ran.wait(timeout: .now() + 10) == .success)
    }
}
