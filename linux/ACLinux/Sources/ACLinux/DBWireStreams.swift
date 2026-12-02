import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOConcurrencyHelpers

// The byte streams the database proxy (DBWireProxy, shared) reads and writes,
// over a connected socket fd: macOS's TLSServerStream.swift, on NIOSSL.
//
// A TLS stream's handshake moves the TLS onto NIO: the network socket goes
// to a channel with NIOSSL, and the fd number the proxy holds becomes the
// other end of a socketpair carrying the plaintext. Every later read, write,
// poll, shutdown and close on that fd is then plain socket I/O, as the
// proxy's relay pump and its connection bookkeeping (FDBox) expect; closing
// or shutting it ends the TLS channel too.

/// Outcome of a non-blocking pump read.
// @port-skip linux-only: macOS's StreamReadOutcome (TLSServerStream.swift isn't built here)
enum StreamReadOutcome {
    case bytes(Data)   // decrypted/plain bytes available now
    case wouldBlock    // nothing available yet — poll and retry
    case eof           // peer closed cleanly
}

/// The guest side of a relayed connection (macOS: TLSServerStream.swift's).
// @port-skip linux-only: macOS's MitmServerStream protocol
protocol MitmServerStream: AnyObject {
    func handshake() throws
    func read(maxBytes: Int) throws -> Data
    func write(_ data: Data) throws
    var pumpFD: Int32 { get }
    func setNonBlocking()
    func readNB(maxBytes: Int) throws -> StreamReadOutcome
    func writeNB(_ data: Data) throws -> Int
}

extension MitmServerStream {
    // @port-skip linux-only: macOS's MitmServerStream defaults
    func handshake() throws {}
    // @port-skip linux-only: macOS's MitmServerStream defaults
    func read(maxBytes: Int) throws -> Data { Data() }
    // @port-skip linux-only: macOS's MitmServerStream defaults
    var pumpFD: Int32 { -1 }
    // @port-skip linux-only: macOS's MitmServerStream defaults
    func setNonBlocking() {}
    // @port-skip linux-only: macOS's MitmServerStream defaults
    func readNB(maxBytes: Int) throws -> StreamReadOutcome {
        let d = try read(maxBytes: maxBytes)
        return d.isEmpty ? .eof : .bytes(d)
    }
    // @port-skip linux-only: macOS's MitmServerStream defaults
    func writeNB(_ data: Data) throws -> Int { try write(data); return data.count }
}

/// The upstream side of a relayed connection.
// @port-skip linux-only: macOS's MitmClientStream protocol
protocol MitmClientStream: AnyObject {
    func handshake() throws
    func read(maxBytes: Int) throws -> Data
    func write(_ data: Data) throws
    func setNonBlocking()
    func readNB(maxBytes: Int) throws -> StreamReadOutcome
    func writeNB(_ data: Data) throws -> Int
}

/// Blocking and non-blocking socket I/O on one fd, both stream roles'.
// @port-skip linux-only: the socket I/O macOS's Plaintext*Stream classes each carry
struct WireSocketIO {
    let fd: Int32

    // @port-skip linux-only: see the type
    func read(maxBytes: Int) throws -> Data {
        var buf = [UInt8](repeating: 0, count: max(1, maxBytes))
        while true {
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, maxBytes, 0) }
            if n > 0 { return Data(buf.prefix(n)) }
            if n == 0 { return Data() }
            if errno == EINTR { continue }
            throw MitmError.tlsReadFailed(errno)
        }
    }

    // @port-skip linux-only: see the type
    func write(_ data: Data) throws {
        var off = 0
        while off < data.count {
            let n = data.withUnsafeBytes { send(fd, $0.baseAddress! + off, data.count - off, Int32(MSG_NOSIGNAL)) }
            if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { throw MitmError.tlsWriteFailed(errno) }
        }
    }

    // @port-skip linux-only: see the type
    func readNB(maxBytes: Int) throws -> StreamReadOutcome {
        var buf = [UInt8](repeating: 0, count: max(1, maxBytes))
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, maxBytes, 0) }
        if n > 0 { return .bytes(Data(buf.prefix(n))) }
        if n == 0 { return .eof }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return .wouldBlock }
        throw MitmError.tlsReadFailed(errno)
    }

    // @port-skip linux-only: see the type
    func writeNB(_ data: Data) throws -> Int {
        let n = data.withUnsafeBytes { send(fd, $0.baseAddress, data.count, Int32(MSG_NOSIGNAL)) }
        if n >= 0 { return n }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return 0 }
        throw MitmError.tlsWriteFailed(errno)
    }
}

/// The guest's side in clear.
// @port-skip linux-only: macOS's PlaintextServerStream (no prefix: only the database proxy uses it here)
final class PlaintextServerStream: MitmServerStream, @unchecked Sendable {
    private let io: WireSocketIO
    // @port-skip linux-only: see the type
    init(fd: Int32) { io = WireSocketIO(fd: fd) }
    // @port-skip linux-only: see the type
    func handshake() throws {}
    // @port-skip linux-only: see the type
    func read(maxBytes: Int) throws -> Data { try io.read(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func write(_ data: Data) throws { try io.write(data) }
    // @port-skip linux-only: see the type
    var pumpFD: Int32 { io.fd }
    // @port-skip linux-only: see the type
    func setNonBlocking() { fdSetNonBlocking(io.fd) }
    // @port-skip linux-only: see the type
    func readNB(maxBytes: Int) throws -> StreamReadOutcome { try io.readNB(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func writeNB(_ data: Data) throws -> Int { try io.writeNB(data) }
}

/// The server's side in clear.
// @port-skip linux-only: macOS's PlaintextClientStream
final class PlaintextClientStream: MitmClientStream, @unchecked Sendable {
    private let io: WireSocketIO
    // @port-skip linux-only: see the type
    init(fd: Int32) { io = WireSocketIO(fd: fd) }
    // @port-skip linux-only: see the type
    func handshake() throws {}
    // @port-skip linux-only: see the type
    func read(maxBytes: Int) throws -> Data { try io.read(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func write(_ data: Data) throws { try io.write(data) }
    // @port-skip linux-only: see the type
    func setNonBlocking() { fdSetNonBlocking(io.fd) }
    // @port-skip linux-only: see the type
    func readNB(maxBytes: Int) throws -> StreamReadOutcome { try io.readNB(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func writeNB(_ data: Data) throws -> Int { try io.writeNB(data) }
}

/// The certificate the proxy presents to a guest that asks for TLS: the
/// server context of its Bromure-CA leaf (macOS: a SecIdentity).
// @port-skip linux-only: WirePlatform.swift's WireTLSIdentity, on NIOSSL
typealias WireTLSIdentity = NIOSSLContext

/// The guest's side over TLS, terminated with a Bromure-CA leaf.
// NIOSSL on a channel the fd's socket moves to (see the file's note), instead of SecureTransport on the fd.
// @port-skip linux-only: macOS's TLSServerStream on NIOSSL
final class TLSServerStream: MitmServerStream, @unchecked Sendable {
    private let io: WireSocketIO
    private let context: NIOSSLContext
    // @port-skip linux-only: see the type
    init(fd: Int32, identity: WireTLSIdentity) throws {
        io = WireSocketIO(fd: fd)
        context = identity
    }
    // @port-skip linux-only: see the type
    func handshake() throws {
        let ctx = context
        try WireTLSBridge.engage(fd: io.fd, peer: "guest") { try NIOSSLServerHandler(context: ctx) }
    }
    // @port-skip linux-only: see the type
    func read(maxBytes: Int) throws -> Data { try io.read(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func write(_ data: Data) throws { try io.write(data) }
    // @port-skip linux-only: see the type
    var pumpFD: Int32 { io.fd }
    // @port-skip linux-only: see the type
    func setNonBlocking() { fdSetNonBlocking(io.fd) }
    // @port-skip linux-only: see the type
    func readNB(maxBytes: Int) throws -> StreamReadOutcome { try io.readNB(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func writeNB(_ data: Data) throws -> Int { try io.writeNB(data) }
}

/// The server's side over TLS: the system's roots (and the daemon's extra
/// ones), the certificate bound to `peerName`; a leaf the user pinned for
/// it is trusted as is.
// NIOSSL on a channel the fd's socket moves to. With pins for the host, only a
// pinned leaf is trusted (NIOSSL's custom verifier replaces its own validation,
// and a database connection can't be dialed twice as the HTTPS one is).
// @port-skip linux-only: macOS's TLSClientStream on NIOSSL
final class TLSClientStream: MitmClientStream, @unchecked Sendable {
    private let io: WireSocketIO
    private let peerName: String
    private let pinnedFingerprints: Set<String>
    // @port-skip linux-only: see the type
    init(fd: Int32, peerName: String, pinnedFingerprints: Set<String> = []) throws {
        io = WireSocketIO(fd: fd)
        self.peerName = peerName
        self.pinnedFingerprints = pinnedFingerprints
    }
    // @port-skip linux-only: see the type
    func handshake() throws {
        let host = peerName, pins = pinnedFingerprints
        guard let ctx = pins.isEmpty ? WireTLSBridge.upstreamContext : WireTLSBridge.pinnedContext else {
            throw MitmError.upstreamFailed("no TLS configuration for upstream database connections")
        }
        // No SNI for an IP literal (RFC 6066); its certificate is still bound
        // to the connected address.
        let isIP = host.contains(":") || host.split(separator: ".").allSatisfy { UInt8($0) != nil }
        let sni = isIP ? nil : host
        try WireTLSBridge.engage(fd: io.fd, peer: host) {
            guard !pins.isEmpty else { return try NIOSSLClientHandler(context: ctx, serverHostname: sni) }
            return try NIOSSLClientHandler(context: ctx, serverHostname: sni) { chain, promise in
                guard let der = try? chain.first?.toDERBytes() else { promise.succeed(.failed); return }
                let fp = TrustedUpstreamCertificate.fingerprint(ofDER: Data(der))
                if pins.contains(fp) {
                    FileHandle.standardError.write(Data(
                        "[dbwire] \(host): leaf certificate matches a user-pinned fingerprint — trusted\n".utf8))
                    promise.succeed(.certificateVerified)
                } else {
                    FileHandle.standardError.write(Data(
                        "[dbwire] \(host): leaf certificate \(fp) is not a pinned certificate for this host\n".utf8))
                    promise.succeed(.failed)
                }
            }
        }
    }
    // @port-skip linux-only: see the type
    func read(maxBytes: Int) throws -> Data { try io.read(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func write(_ data: Data) throws { try io.write(data) }
    // @port-skip linux-only: see the type
    func setNonBlocking() { fdSetNonBlocking(io.fd) }
    // @port-skip linux-only: see the type
    func readNB(maxBytes: Int) throws -> StreamReadOutcome { try io.readNB(maxBytes: maxBytes) }
    // @port-skip linux-only: see the type
    func writeNB(_ data: Data) throws -> Int { try io.writeNB(data) }
}

/// Moves a socket's TLS onto NIO (see the file's note).
// @port-skip linux-only: NIO plumbing of the database proxy's TLS
enum WireTLSBridge {
    /// The upstream trust (the proxy's: system roots plus the daemon's extra
    /// ones), without ALPN: a Postgres 17 server refuses an ALPN other than
    /// its own, and SecureTransport on macOS offers none. `pinned`: the same
    /// without the name check, for a host with pinned leaves (macOS trusts
    /// a pinned leaf as it is: no chain, name or validity check; the custom
    /// verifier then accepts nothing else). Set by MitmProxy; until then,
    /// the system's roots alone.
    private static let contexts = NIOLockedValueBox<(verified: NIOSSLContext, pinned: NIOSSLContext)?>(nil)

    /// Both contexts from `cfg` (a client configuration; its ALPN is dropped).
    // @port-skip linux-only: see the type
    static func configure(_ cfg: TLSConfiguration) throws {
        let made = try makeContexts(cfg)
        contexts.withLockedValue { $0 = made }
    }

    // @port-skip linux-only: see the type
    private static func makeContexts(_ base: TLSConfiguration) throws -> (verified: NIOSSLContext, pinned: NIOSSLContext) {
        var cfg = base
        cfg.applicationProtocols = []
        cfg.certificateVerification = .fullVerification
        var pinned = cfg
        pinned.certificateVerification = .noHostnameVerification
        return (try NIOSSLContext(configuration: cfg), try NIOSSLContext(configuration: pinned))
    }

    // @port-skip linux-only: see the type
    private static var current: (verified: NIOSSLContext, pinned: NIOSSLContext)? {
        contexts.withLockedValue { c in
            if c == nil { c = try? makeContexts(TLSConfiguration.makeClientConfiguration()) }
            return c
        }
    }
    // @port-skip linux-only: see the type
    static var upstreamContext: NIOSSLContext? { current?.verified }
    // @port-skip linux-only: see the type
    static var pinnedContext: NIOSSLContext? { current?.pinned }
    /// Longest a handshake waits (the proxy's own deadline cuts it sooner).
    nonisolated(unsafe) static var handshakeTimeout: TimeAmount = .seconds(40)

    /// TLS on `fd`'s socket, from `makeHandler`; once the handshake is done,
    /// `fd` carries the plaintext. Blocks; throws when the handshake fails.
    // @port-skip linux-only: see the type
    static func engage(fd: Int32, peer: String, makeHandler: @escaping () throws -> ChannelHandler) throws {
        let net = dup(fd)
        guard net >= 0 else { throw MitmError.tlsHandshakeFailed(errno) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0, &pair) == 0 else {
            let e = errno
            fdClose(net)
            throw MitmError.tlsHandshakeFailed(e)
        }
        // The proxy's fd is the plaintext end from now on; the network
        // socket lives on as `net`, NIO's.
        guard dup2(pair[0], fd) == fd, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            let e = errno
            fdClose(net); fdClose(pair[0]); fdClose(pair[1])
            throw MitmError.tlsHandshakeFailed(e)
        }
        fdClose(pair[0])
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let ready = OncePromise(loop.makePromise(of: Channel.self))
        let tlsGlue = ByteGlue(peer: nil), plainGlue = ByteGlue(peer: nil)
        let tls: Channel, plain: Channel
        do {
            tls = try ClientBootstrap(group: loop)
                .channelInitializer { ch in
                    do {
                        return ch.pipeline.addHandlers([try makeHandler(), HandshakeWaiter(ready), tlsGlue])
                    } catch { return ch.eventLoop.makeFailedFuture(error) }
                }
                .withConnectedSocket(net).wait()
        } catch {
            fdClose(net); fdClose(pair[1])
            throw MitmError.upstreamFailed("TLS with \(peer): \(error)")
        }
        do {
            plain = try ClientBootstrap(group: loop)
                .channelInitializer { $0.pipeline.addHandler(plainGlue) }
                .withConnectedSocket(pair[1]).wait()
        } catch {
            fdClose(pair[1])
            tls.close(promise: nil)
            throw MitmError.upstreamFailed("TLS with \(peer): \(error)")
        }
        let timeout = loop.scheduleTask(in: handshakeTimeout) {
            ready.fail(MitmError.upstreamFailed("TLS with \(peer): handshake timed out"))
            tls.close(promise: nil)
        }
        // The plaintext side gone first (the proxy gave up): no handshake.
        plain.closeFuture.whenComplete { _ in
            ready.fail(MitmError.upstreamFailed("TLS with \(peer): connection closed"))
            tls.close(promise: nil)
        }
        do {
            _ = try ready.promise.futureResult.wait()
            timeout.cancel()
        } catch {
            timeout.cancel()
            tls.close(promise: nil)
            plain.close(promise: nil)
            throw error
        }
        // Each side's bytes to the other, with backpressure both ways.
        loop.execute {
            tlsGlue.attach(plain)
            plainGlue.attach(tls)
        }
    }
}
