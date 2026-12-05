import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket

// MARK: - ws-relay link over SwiftNIO (Linux)
//
// WSRelayListener's WebSocket to bromure.io's relay (shared P2P/WSRelay.swift).
// Not swift-corelibs' URLSessionWebSocketTask: its send fails as soon as the
// socket's buffer is full (curl_ws_send's partial write, retried with the
// whole length: libcurl error 43, half a frame on the wire), so a transcript
// burst to a browser on the far side of the internet ended the session; and
// its cancel neither sent the close nor closed the connection, so the relay and
// the browser kept a session nobody served. Here a send completes once the
// socket takes it (NIO buffers the rest: the pump's wait is the backpressure),
// and close() sends the close frame and closes the connection.
//
// Messages from the relay go to the owner (which writes them to the local
// sshd, blocking) on a queue of their own, never on the event loop: a loop
// blocked on an sshd that waits for its own output to drain could no longer
// flush that output. Past `highWater` bytes not yet delivered, the link stops
// reading from the relay until they drain (TCP's backpressure, back through
// the relay to the browser).

// @port openWSRelayLink(url: URL, bearer: String, owner: WSRelayLinkOwner) h=a6f6c79a9147d144 @58cbc5703
func openWSRelayLink(url: URL, bearer: String, owner: WSRelayLinkOwner) -> WSRelayLink {
    NIOWSRelayLink(url: url, bearer: bearer, owner: owner)
}

// @port-skip linux-only: the ws-relay link over SwiftNIO (see openWSRelayLink)
final class NIOWSRelayLink: WSRelayLink, @unchecked Sendable {
    /// Largest message accepted from the relay (the relay's own cap is lower).
    static let maxMessage = 4 * 1024 * 1024
    /// From connecting to the relay's 101.
    static let joinTimeout: TimeAmount = .seconds(60)
    /// Undelivered bytes from the relay above which reading pauses, and below
    /// which it resumes.
    static let highWater = 4 * 1024 * 1024
    static let lowWater = 1024 * 1024

    // @port-skip linux-only: see NIOWSRelayLink
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let lock = NIOLock()
    private weak var owner: WSRelayLinkOwner?
    /// The upgraded channel, once the relay answered 101.
    private var channel: Channel?
    /// Sends from before the upgrade, in order.
    private var queued: [(Data, @Sendable (Error?) -> Void)] = []
    private var closed = false
    private var ended = false
    /// The owner's calls, in order.
    private let deliveries = DispatchQueue(label: "ws-relay.deliveries")
    private var undelivered = 0
    private var paused = false

    // @port URLSessionWSRelayLink.init(url: URL, bearer: String, owner: WSRelayLinkOwner) h=83bf31fff55d3750 @58cbc5703
    init(url: URL, bearer: String, owner: WSRelayLinkOwner) {
        self.owner = owner
        do {
            try connect(url: url, bearer: bearer)
        } catch {
            let loop = group.next()
            loop.execute { self.end("couldn't reach the relay: \(error)") }
        }
    }

    // MARK: WSRelayLink

    // @port URLSessionWSRelayLink.send(_: Data, done: @escaping@Sendable(Error?)->Void) h=02fecc44aa2d6071 @58cbc5703
    func send(_ data: Data, done: @escaping @Sendable (Error?) -> Void) {
        let ch: Channel? = lock.withLock {
            if closed || ended { return nil }
            if channel == nil { queued.append((data, done)); return nil }
            return channel
        }
        guard let ch else {
            if lock.withLock({ closed || ended }) { done(Failure(description: "the relay link is closed")) }
            return
        }
        write(data, on: ch, done: done)
    }

    // @port URLSessionWSRelayLink.close() h=b15c320a873124dc @58cbc5703
    func close() {
        let (ch, pending): (Channel?, [(Data, @Sendable (Error?) -> Void)]) = lock.withLock {
            if closed { return (nil, []) }
            closed = true
            let p = queued; queued = []
            return (channel, p)
        }
        for (_, done) in pending { done(Failure(description: "the relay link is closed")) }
        if let ch {
            let frame = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(),
                                       data: Self.closePayload(ch.allocator, code: 1000))
            ch.writeAndFlush(frame).whenComplete { _ in ch.close(promise: nil) }
            // A relay that never reads: don't wait on the close frame forever.
            ch.eventLoop.scheduleTask(in: .seconds(5)) { ch.close(promise: nil) }
            ch.closeFuture.whenComplete { _ in self.shutDownGroup() }
        } else {
            // Not upgraded yet: whatever connection there is closes with the group.
            shutDownGroup()
        }
    }

    // MARK: Connecting

    // @port-skip linux-only: see NIOWSRelayLink
    private func connect(url: URL, bearer: String) throws {
        guard let host = url.host, !host.isEmpty else { throw Failure(description: "no host in \(url)") }
        let tls = url.scheme == "wss" || url.scheme == "https"
        let port = url.port ?? (tls ? 443 : 80)
        var uri = url.path.isEmpty ? "/" : url.path
        if let q = url.query { uri += "?" + q }
        let isIPLiteral = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        let sslContext = tls ? try NIOSSLContext(configuration: .makeClientConfiguration()) : nil

        var headers = HTTPHeaders()
        headers.add(name: "Host", value: (tls ? port == 443 : port == 80) ? host : "\(host):\(port)")
        headers.add(name: "Authorization", value: "Bearer \(bearer)")
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: uri, headers: headers)

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(30))
            .channelInitializer { [weak self] ch in
                guard let self else { return ch.eventLoop.makeFailedFuture(Failure(description: "gone")) }
                return ch.eventLoop.makeCompletedFuture {
                    if let sslContext {
                        let h = try NIOSSLClientHandler(context: sslContext, serverHostname: isIPLiteral ? nil : host)
                        try ch.pipeline.syncOperations.addHandler(h)
                    }
                    let upgrader = NIOTypedWebSocketClientUpgrader<Bool>(
                        maxFrameSize: Self.maxMessage,
                        enableAutomaticErrorHandling: true,
                        upgradePipelineHandler: { ch, _ in
                            ch.eventLoop.makeCompletedFuture {
                                try ch.pipeline.syncOperations.addHandler(
                                    NIOWebSocketFrameAggregator(minNonFinalFragmentSize: 0,
                                                                maxAccumulatedFrameCount: 4096,
                                                                maxAccumulatedFrameSize: Self.maxMessage))
                                try ch.pipeline.syncOperations.addHandler(FrameHandler(link: self))
                                return true
                            }
                        })
                    let config = NIOTypedHTTPClientUpgradeConfiguration<Bool>(
                        upgradeRequestHead: head, upgraders: [upgrader],
                        notUpgradingCompletionHandler: { ch in ch.eventLoop.makeSucceededFuture(false) })
                    // The relay sends the dialer's bytes from before the
                    // pairing (the browser's SSH identification and KEXINIT)
                    // right after the 101, often in the same segment: NIO's
                    // default drops what follows the response in its read,
                    // and the session then sat until sshd's login grace.
                    var pipeline = NIOUpgradableHTTPClientPipelineConfiguration(upgradeConfiguration: config)
                    pipeline.leftOverBytesStrategy = .forwardBytes
                    let upgraded = try ch.pipeline.syncOperations
                        .configureUpgradableHTTPClientPipeline(configuration: pipeline)
                    upgraded.whenComplete { result in
                        switch result {
                        case .success(true): self.didUpgrade(ch)
                        case .success(false): self.end("the relay refused the join"); ch.close(promise: nil)
                        case .failure(let e): self.end("the relay refused the join: \(e)"); ch.close(promise: nil)
                        }
                    }
                    let deadline = ch.eventLoop.scheduleTask(in: Self.joinTimeout) {
                        self.end("the relay didn't answer the join in time"); ch.close(promise: nil)
                    }
                    upgraded.whenComplete { _ in deadline.cancel() }
                    ch.closeFuture.whenComplete { _ in self.end("connection lost") }
                }
            }
        bootstrap.connect(host: host, port: port).whenFailure { [weak self] e in
            self?.end("couldn't reach the relay: \(e)")
        }
    }

    // @port-skip linux-only: see NIOWSRelayLink
    private func didUpgrade(_ ch: Channel) {
        let (pending, wasClosed): ([(Data, @Sendable (Error?) -> Void)], Bool) = lock.withLock {
            if closed || ended { return ([], true) }
            channel = ch
            let p = queued; queued = []
            return (p, false)
        }
        if wasClosed { ch.close(promise: nil); return }
        for (data, done) in pending { write(data, on: ch, done: done) }
    }

    // @port-skip linux-only: see NIOWSRelayLink
    private func write(_ data: Data, on ch: Channel, done: @escaping @Sendable (Error?) -> Void) {
        let frame = WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(),
                                   data: ch.allocator.buffer(bytes: data))
        ch.writeAndFlush(frame).whenComplete { result in
            switch result {
            case .success: done(nil)
            case .failure(let e): done(e)
            }
        }
    }

    // MARK: From the relay (on the link's event loop)

    // @port URLSessionWSRelayLink.receiveLoop() h=c2ae4f902b47ba64 @58cbc5703
    fileprivate func received(_ frame: WebSocketFrame, on ch: Channel) {
        switch frame.opcode {
        case .binary:
            var buf = frame.unmaskedData
            let data = buf.readData(length: buf.readableBytes) ?? Data()
            let pause: Bool = lock.withLock {
                undelivered += data.count
                if paused || undelivered <= Self.highWater { return false }
                paused = true
                return true
            }
            if pause { ch.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in } }
            deliveries.async {
                let ok = self.live?.relayLink(received: data) ?? false
                let resume: Bool = self.lock.withLock {
                    self.undelivered -= data.count
                    if !self.paused || self.undelivered >= Self.lowWater { return false }
                    self.paused = false
                    return true
                }
                if resume {
                    ch.eventLoop.execute {
                        ch.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
                        ch.read()
                    }
                }
                if !ok { self.close() }
            }
        case .text:
            // The relay is binary-only; a text frame is a protocol error.
            end("a text frame (the relay is binary-only)")
            close()
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.unmaskedData)
            ch.writeAndFlush(pong, promise: nil)
        case .connectionClose:
            var buf = frame.unmaskedData
            let code = buf.readInteger(as: UInt16.self).map { " (\($0))" } ?? ""
            end("closed by the relay\(code)")
            close()
        default:
            break
        }
    }

    // @port-skip linux-only: see NIOWSRelayLink
    fileprivate func failed(_ error: Error) {
        end("\(error)")
        close()
    }

    /// The owner, unless close() ran.
    // @port URLSessionWSRelayLink.var live h=fad2e3bb0ffe79c9 @58cbc5703
    private var live: WSRelayLinkOwner? { lock.withLock { closed ? nil : owner } }

    /// Tells the owner once, unless it closed the link itself.
    // @port URLSessionWSRelayLink.end(_: String) h=3eea95b8b472ff01 @58cbc5703
    private func end(_ why: String) {
        let o: WSRelayLinkOwner? = lock.withLock {
            if ended || closed { return nil }
            ended = true
            return owner
        }
        let pending: [(Data, @Sendable (Error?) -> Void)] = lock.withLock { let p = queued; queued = []; return p }
        for (_, done) in pending { done(Failure(description: why)) }
        // After the messages that came before it.
        guard let o else { return }
        deliveries.async { o.relayLinkEnded(why) }
    }

    // @port-skip linux-only: see NIOWSRelayLink
    private func shutDownGroup() {
        group.shutdownGracefully { _ in }
    }

    // @port-skip linux-only: see NIOWSRelayLink
    private static func closePayload(_ allocator: ByteBufferAllocator, code: UInt16) -> ByteBuffer {
        var b = allocator.buffer(capacity: 2)
        b.writeInteger(code)
        return b
    }
}

/// The upgraded pipeline's last handler: whole messages (after the
/// aggregator) to the link.
// @port-skip linux-only: see NIOWSRelayLink
private final class FrameHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    private let link: NIOWSRelayLink

    // @port-skip linux-only: see NIOWSRelayLink
    init(link: NIOWSRelayLink) { self.link = link }

    // @port-skip linux-only: see NIOWSRelayLink
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        link.received(unwrapInboundIn(data), on: context.channel)
    }

    // @port-skip linux-only: see NIOWSRelayLink
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        link.failed(error)
        context.close(promise: nil)
    }
}
