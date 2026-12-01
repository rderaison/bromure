// A check of the MITM's upstream dial shape on Windows (MitmProxy.dialOne):
// TCP_NODELAY, a connect timeout, NIOSSL's client handler in the pipeline.
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

final class Done: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    let p: EventLoopPromise<String>
    init(_ p: EventLoopPromise<String>) { self.p = p }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let e = event as? TLSUserEvent, case .handshakeCompleted(let proto) = e { p.succeed("handshake ok (\(proto ?? "-"))") }
        context.fireUserInboundEventTriggered(event)
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) { p.fail(error) }
}

let host = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "example.com"
let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
let addrs = try! group.next().makeSucceededFuture(()).flatMapThrowing { try SocketAddress.makeAddressResolvingHost(host, port: 443) }.wait()
print("address:", addrs)
for nodelay in [false, true] {
    for tls in [false, true] {
        let t0 = Date()
        let loop = group.next()
        let p = loop.makePromise(of: String.self)
        var b = ClientBootstrap(group: loop).connectTimeout(.seconds(8))
        if nodelay { b = b.channelOption(.tcpOption(.tcp_nodelay), value: 1) }
        let ctx = try! NIOSSLContext(configuration: .makeClientConfiguration())
        let f = b.channelInitializer { ch in
            guard tls else { return ch.eventLoop.makeSucceededVoidFuture() }
            return ch.pipeline.addHandlers([try! NIOSSLClientHandler(context: ctx, serverHostname: host), Done(p)])
        }.connect(to: addrs)
        do {
            let ch = try f.wait()
            if !tls { p.succeed("tcp connected") }
            let r = try p.futureResult.wait()
            print("nodelay=\(nodelay) tls=\(tls):", r, String(format: "%.2fs", Date().timeIntervalSince(t0)))
            try? ch.close().wait()
        } catch { p.succeed(""); print("nodelay=\(nodelay) tls=\(tls): FAILED after", String(format: "%.2fs", Date().timeIntervalSince(t0)), error) }
    }
}
