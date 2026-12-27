import Foundation
import NIOCore
import NIOPosix

/// No checked address of an upstream answered: why, address by address
/// (macOS: the text of UpstreamPinning.connectFailure).
// @port-skip linux-only: MitmError.upstreamFailed's connect failure, for the NIO dial
struct UpstreamConnectFailed: Error, CustomStringConvertible {
    let port: Int
    let failures: [(address: String, error: Error)]

    // @port UpstreamPinning.static connectFailure(_: [IPAddress], port: Int, failures: [String]) h=962de51ed1e47b91 @578d196d
    var description: String {
        if failures.isEmpty { return "no validated address to connect to on port \(port)" }
        return "could not connect on port \(port): "
            + failures.map { "\($0.address): \(Self.why($0.error))" }.joined(separator: "; ")
    }

    /// The system's words for it, never the library's.
    // @port-skip linux-only: the NIO connect errors in UpstreamPinning.connect's words
    static func why(_ error: Error) -> String {
        switch error {
        case ChannelError.connectTimeout: return "timed out after \(UpstreamRace.timeoutSeconds) s"
        case let e as IOError: return String(cString: strerror(e.errnoCode))
        default: return "the connection failed"
        }
    }

    /// One class for them all: a timeout only when every address timed out.
    // @port-skip linux-only: NSURLError classes as describeUpstreamError groups them
    var kind: UpstreamFailure {
        !failures.isEmpty && failures.allSatisfy { UpstreamFailure($0.error) == .timedOut } ? .timedOut : .cannotConnect
    }
}

/// A TCP connection to the first of an upstream's checked addresses that
/// answers: all of them dialed at once, so one that drops packets (a dead
/// IPv6 route, a host that went away) costs nothing when another answers.
/// The ones that lose are closed. On one event loop throughout.
final class UpstreamRace: @unchecked Sendable {
    static let timeoutSeconds = 10

    private let loop: EventLoop
    private let port: Int
    private let promise: EventLoopPromise<Channel>
    private var dialing: [Int: Channel] = [:]
    private var failures: [Int: (address: String, error: Error)] = [:]
    private var over = false

    // @port-skip linux-only: NIO plumbing of the Linux proxy
    private init(port: Int, on loop: EventLoop) {
        self.loop = loop
        self.port = port
        promise = loop.makePromise(of: Channel.self)
    }

    /// The winner: connected, with no handler in its pipeline. The callback
    /// runs before it reads anything: handlers added there miss no byte.
    // partial: NIO; the addresses' failures are the error's
    // @port UpstreamPinning.static connect(_: [IPAddress], port: Int) h=ab11c3acd71559c0 @578d196d
    static func connect(_ addresses: [SocketAddress], timeout: TimeAmount = .seconds(Int64(timeoutSeconds)),
                        on loop: EventLoop) -> EventLoopFuture<Channel> {
        loop.flatSubmit {
            let race = UpstreamRace(port: addresses.first?.port ?? 0, on: loop)
            race.start(addresses, timeout: timeout)
            return race.promise.futureResult
        }
    }

    // partial: TCP_NODELAY channel option; SIGPIPE ignored daemon-wide
    // @port UpstreamPinning.static prepared(_: Int32) h=c7efcd6348fead01 @578d196d
    private func start(_ addresses: [SocketAddress], timeout: TimeAmount) {
        guard !addresses.isEmpty else { return lost(of: 0) }
        for (i, to) in addresses.enumerated() {
            // One that connected at once: the rest aren't dialed.
            if over { return }
            ClientBootstrap(group: loop)
                .channelOption(.tcpOption(.tcp_nodelay), value: 1)
                .connectTimeout(timeout)
                .channelInitializer { [self] ch in
                    dialing[i] = ch
                    return ch.eventLoop.makeSucceededVoidFuture()
                }
                .connect(to: to)
                .whenComplete { [self] r in
                    dialing[i] = nil
                    switch r {
                    case .success(let ch):
                        guard !over else { ch.close(promise: nil); return }
                        over = true
                        let losers = Array(dialing.values)
                        dialing.removeAll()
                        promise.succeed(ch)
                        for l in losers { l.close(promise: nil) }
                    case .failure(let e):
                        failures[i] = (to.ipAddress ?? "?", e)
                        lost(of: addresses.count)
                    }
                }
        }
    }

    // @port-skip linux-only: NIO plumbing of the Linux proxy
    private func lost(of count: Int) {
        guard !over, failures.count == count else { return }
        over = true
        promise.fail(UpstreamConnectFailed(port: port, failures: failures.sorted { $0.key < $1.key }.map(\.value)))
    }
}
