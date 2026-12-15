import Foundation
import Glibc
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import SandboxEngine

/// The transparent entry of the Linux proxy (macOS: MitmEngine's
/// acceptTransparentFlow): a guest flow the switch diverted, with no CONNECT,
/// its destination recovered from the TLS SNI or the HTTP Host header, and the
/// same policy chain as the cooperative path.
extension MitmProxy {
    /// Accept a transparently-intercepted TCP flow (from SwitchInterceptor).
    /// `appFD` is the guest side of a socketpair carrying the raw stream.
    /// Passthrough hosts (the built-in pinners plus the operator's list) and
    /// non-TLS / unparseable flows are spliced raw (fail open); everything
    /// else is MiTM'd through the workspace's policy chain. Takes ownership
    /// of `appFD`.
    // @port MitmEngine.acceptTransparentFlow(appFD: Int32, profileID: UUID, destIP: String, destPort: Int, srcPort: Int) h=3012f0e1914e6a58 @b1189dfc4
    func acceptTransparentFlow(appFD: Int32, profileID: UUID, destIP: String, destPort: Int, srcPort: Int = 0) {
        // Off the event loops, on a thread of its own: the peeks block on the
        // socket, and a pool would let a few hundred idle guest connections
        // starve every other VM's.
        Thread.detachNewThread { [self] in
            // A quarantined workspace's flows go nowhere.
            if WorkspaceQuarantine.shared.contains(profileID) { close(appFD); return }
            // A frame the guest addressed to loopback / link-local reaches
            // the switch only if it was forged; never dial the host's own.
            // A multi-user server's own addresses are refused too, as the
            // switch refuses them on the native path (blockedDestination),
            // which a diverted flow never takes.
            if let ip = OpenShellPolicy.IPAddress(destIP),
               let reason = Self.destinationDenial(host: destIP, resolved: [ip], hostAddresses: true, hostOwn: refusedDestination) {
                SupplyChainLog.shared.record(
                    "[firewall] ✗ deny tcp \(destIP):\(destPort) — \(reason) (\(profileID.uuidString.prefix(8)))")
                close(appFD); return
            }
            let guardrails = guardrailsConfig(for: profileID)
            // Strict sandbox: ask the guest's root attestor which executable
            // opened this connection (by its source port), at once, as macOS
            // does: before any read, so the guest doesn't pick the moment.
            // No answer = no identity: a rule scoped to `binaries` doesn't
            // match it (fail closed), only provider rules apply.
            var identity: OpenShellPolicy.BinaryIdentity?
            let attests = guardrails?.egressPolicy?.enforceBinaries == true && srcPort > 0
            let sport = UInt16(truncatingIfNeeded: srcPort), dport = UInt16(truncatingIfNeeded: destPort)
            if attests {
                guard case .answered(let id) = attestedIdentity(profileID, sport, destIP, dport) else {
                    Self.refuseUnattested(profileID: profileID, destIP: destIP, destPort: destPort,
                                          reason: "too many connections waiting for the attestor")
                    close(appFD); return
                }
                identity = id
            }
            // A brokered Postgres / MySQL server: the database proxy signs in
            // with the real password. Before the first-byte wait and any peek:
            // a MySQL server speaks first.
            if acceptWireDatabaseFlow(appFD: appFD, profileID: profileID, destIP: destIP, destPort: destPort,
                                      identity: identity) {
                return
            }
            // Nothing from the guest within 5 s (or it closed first): no
            // decision to make and nothing to splice, so no host connect.
            guard Self.waitForData(appFD, timeoutMs: Self.firstByteTimeoutMs) else {
                close(appFD); return
            }
            // And again once the guest has written: the socket mustn't have
            // changed hands meanwhile (a refused program connecting, then
            // passing the descriptor to an allowed one that writes). Another
            // answer, or none now, refuses the flow.
            if attests {
                guard case .answered(let again) = attestedIdentity(profileID, sport, destIP, dport), again == identity else {
                    Self.refuseUnattested(profileID: profileID, destIP: destIP, destPort: destPort,
                                          reason: "the connection's program changed before it sent anything",
                                          exe: identity?.exe)
                    close(appFD); return
                }
            }

            // Plain HTTP (:80) — no TLS. Peek the Host header to identify the
            // destination, apply the egress policy, then MiTM as cleartext (or
            // splice on passthrough / non-HTTP).
            let destAddr = EgressPolicy.parseIPv4Address(destIP)
            // An OpenShell L7 endpoint on another port: the switch diverted it
            // here, and cleartext HTTP on it gets the same treatment as :80.
            var plainHTTP = destPort == 80
            var tlsPeek: TLSClientHello.Result?
            if !plainHTTP,
               guardrails?.egressPolicy?.inspectedPorts.contains(UInt16(truncatingIfNeeded: destPort)) == true {
                let d = TLSClientHello.peek(fd: appFD)
                if case .notTLS = d { plainHTTP = true } else { tlsPeek = d }
            }
            if plainHTTP {
                let peeked = Self.peekHTTPHost(fd: appFD).map(EgressPolicy.normalizedHost)
                let host = peeked ?? destIP
                BinaryIdentityService.shared.noteHost(identity, profileID: profileID, host: peeked, port: destPort)
                let strict80 = guardrails?.strictCredentials ?? false
                var shouldSplice = !strict80 && PassthroughList.current().matches(host)
                // `policy.local` on its reserved address: the advisor, answered
                // by the proxy (no egress decision, never forwarded).
                let advisor = destIP == EgressPolicy.advisorAddressString && host == OpenShellAdvisor.host
                if !advisor, let policy = guardrails?.egressPolicy {
                    // pf rules keep their name-only check here; OpenShell also
                    // needs the address (allowed_ips, private-range guard).
                    let os = policy.openShell != nil
                    switch policy.verdict(ip: os ? destAddr : nil,
                                          hostnames: os ? (peeked.map { [$0] } ?? []) : [host], proto: .tcp,
                                          port: UInt16(truncatingIfNeeded: destPort), identity: identity) {
                    case .deny:
                        Self.reportTransparentDeny(policy: policy, profileID: profileID, label: host,
                                                   hostnames: [host], destIP: destIP, destPort: destPort, layer: "l4",
                                                   exe: identity?.exe, reasonHostnames: peeked.map { [$0] } ?? [],
                                                   destAddr: destAddr)
                        close(appFD); return
                    case .mitm:   shouldSplice = false
                    case .splice: shouldSplice = true
                    case .allow:  break
                    }
                }
                if shouldSplice {
                    spliceRaw(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
                } else {
                    serveTransparent(appFD: appFD, profileID: profileID, host: host, port: destPort, tls: false,
                                     identity: identity)
                }
                return
            }

            let decision = tlsPeek ?? TLSClientHello.peek(fd: appFD)
            // Strict credential mode inspects every flow: no passthrough list.
            let strict = guardrails?.strictCredentials ?? false
            let passthrough = strict ? PassthroughList.none : PassthroughList.current()
            let host: String
            var shouldSplice: Bool
            switch decision {
            case .sni(let s):
                host = EgressPolicy.normalizedHost(s)          // the SNI as every decision sees it
                shouldSplice = passthrough.matches(host)       // pinned / operator-listed
            case .noSNI:
                host = destIP                                  // MiTM with an IP-literal leaf
                shouldSplice = false
            case .notTLS, .needMoreData:
                host = destIP
                shouldSplice = true                            // fail open — not our protocol
            }

            // Egress firewall by SNI hostname (the authoritative check for
            // TLS, and the fallback for names the switch couldn't map at L4).
            // An OpenShell policy also decides SNI-less and non-TLS flows (by
            // destination address) instead of letting them fail open.
            let sniHost: String? = { if case .sni(let s) = decision { return EgressPolicy.normalizedHost(s) }; return nil }()
            BinaryIdentityService.shared.noteHost(identity, profileID: profileID, host: sniHost, port: destPort)
            if let policy = guardrails?.egressPolicy, sniHost != nil || policy.openShell != nil {
                switch policy.verdict(ip: policy.openShell != nil ? destAddr : nil,
                                      hostnames: sniHost.map { [$0] } ?? [], proto: .tcp,
                                      port: UInt16(truncatingIfNeeded: destPort), identity: identity) {
                case .deny:
                    Self.reportTransparentDeny(policy: policy, profileID: profileID, label: sniHost ?? destIP,
                                               hostnames: sniHost.map { [$0] } ?? [], destIP: destIP,
                                               destPort: destPort, layer: "sni", exe: identity?.exe,
                                               reasonHostnames: sniHost.map { [$0] } ?? [], destAddr: destAddr)
                    close(appFD); return
                case .mitm:   shouldSplice = false              // `web` rule / inspected endpoint overrides passthrough
                case .splice: shouldSplice = true               // OpenShell `tls: skip`
                case .allow:  break
                }
            }

            if shouldSplice {
                // Strict credential mode can't vouch for an uninspected
                // non-TLS stream on an HTTP(S) port; only an explicit
                // OpenShell `tls: skip` endpoint is relayed raw.
                if strict, sniHost == nil {
                    SupplyChainLog.shared.record(
                        "[firewall] ✗ deny uninspectable tcp \(destIP):\(destPort) — strict credentials (\(profileID.uuidString.prefix(8)))")
                    close(appFD); return
                }
                spliceRaw(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
                return
            }
            serveTransparent(appFD: appFD, profileID: profileID, host: host, port: destPort, tls: true,
                             identity: identity)
        }
    }

    /// The attested identity of a transparent flow's guest socket
    /// (BinaryIdentityService.identity, bounded: an attestor not up yet is
    /// waited for briefly, then none). Called on the flow's own thread,
    /// which waits for it as macOS's flow task awaits it.
    // @port-skip linux-only: the transparent flow's thread waiting on BinaryIdentityService.identity (macOS awaits it in a task)
    func attestedIdentity(_ profileID: UUID, _ sport: UInt16, _ dst: String, _ dport: UInt16) -> Attested {
        // At most maxIdentityLookups questions in flight per workspace (the
        // gate's maxGateQueries): a stuck attestor can't pile up waiting
        // flows; one past the cap is refused, and the guest retries.
        let admitted = identityLookupsInFlight.withLockedValue { n -> Bool in
            guard n[profileID, default: 0] < Self.maxIdentityLookups else { return false }
            n[profileID, default: 0] += 1
            return true
        }
        guard admitted else { return .busy }
        defer {
            identityLookupsInFlight.withLockedValue { n in
                n[profileID] = (n[profileID] ?? 1) > 1 ? n[profileID]! - 1 : nil
            }
        }
        let lookup = identityLookup
        let answer = NIOLockedValueBox<OpenShellPolicy.BinaryIdentity?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let id = await lookup(profileID, sport, dst, dport)
            answer.withLockedValue { $0 = id }
            done.signal()
        }
        done.wait()
        return .answered(answer.withLockedValue { $0 })
    }

    /// An attestor question's outcome: its answer (nil: no identity), or not
    /// asked (the workspace's questions in flight are at the cap).
    enum Attested { case answered(OpenShellPolicy.BinaryIdentity?), busy }
    static let maxIdentityLookups = BinaryIdentityService.maxGateQueries

    /// A transparent flow refused on its identity's account before any
    /// policy step: the log line and the Timeline row.
    // @port-skip linux-only: the Linux transparent flow's identity refusals (busy, or changed hands)
    static func refuseUnattested(profileID: UUID, destIP: String, destPort: Int, reason: String, exe: String? = nil) {
        SupplyChainLog.shared.record(
            "[firewall] ✗ deny tcp \(destIP):\(destPort) — \(reason) (\(profileID.uuidString.prefix(8)))")
        BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall", eventData: [
            "action": .string("deny"), "layer": .string("identity"), "proto": .string("tcp"),
            "host": .string(destIP), "port": .int(destPort), "dst_ip": .string(destIP),
            "exe": .of(exe), "reason": .string(reason)])
    }

    /// The Timeline row for a transparent flow the egress policy refused
    /// (macOS: acceptTransparentFlow's two deny reports, `l4` for HTTP and
    /// `sni` for TLS), once a minute per destination. A destination the
    /// policy allows but not for this program (binaries enforced) says so:
    /// which rule, which program, not "default policy".
    // @port-skip linux-only: acceptTransparentFlow's deny report, factored once
    static func reportTransparentDeny(policy: EgressPolicy, profileID: UUID, label: String, hostnames: [String],
                                      destIP: String, destPort: Int, layer: String, exe: String? = nil,
                                      reasonHostnames: [String] = [], destAddr: UInt32? = nil) {
        guard EgressReportDeduper.shared.shouldReport(profileID: profileID, host: label,
                                                      port: destPort, denied: true, exe: exe) else { return }
        SupplyChainLog.shared.record(
            "[firewall] ✗ deny tcp \(label):\(destPort) (\(profileID.uuidString.prefix(8)))")
        BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall",
            eventData: ["action": .string("deny"), "proto": .string("tcp"),
                        "host": .string(label), "port": .int(destPort), "layer": .string(layer),
                        "dst_ip": .string(destIP), "exe": .of(exe),
                        "rule": .of(policy.firstMatch(ip: nil, hostnames: hostnames, proto: .tcp,
                                                      port: UInt16(truncatingIfNeeded: destPort))?.text),
                        "reason": .of(exe.flatMap {
                            policy.identityDenialReason(hostnames: reasonHostnames, ip: destAddr,
                                                        port: UInt16(truncatingIfNeeded: destPort), exe: $0)
                        }),
                        "by_policy": .bool(true)])
    }

    /// The flow MiTM'd: the unread stream (the peeks only looked) through the
    /// TLS leaf for `host` when `tls`, then the request pipeline, registered
    /// with the firewall's registry (macOS: runTransparentTLS /
    /// runTransparentHTTP, route "transparent").
    // partial: NIO handler reads policy from MitmProxy directly
    // @port MitmEngine.makeConnection(fd: Int32, profileID: UUID, identity: OpenShellPolicy.BinaryIdentity?) h=08bcead14e4cfb85 @45a144c8
    func serveTransparent(appFD: Int32, profileID: UUID, host: String, port: Int, tls: Bool,
                          identity: OpenShellPolicy.BinaryIdentity? = nil) {
        // A quarantine since the entry's checks (the first-byte wait, the
        // attestor) is seen before anything else.
        if WorkspaceQuarantine.shared.contains(profileID) { close(appFD); return }
        // The leaf first: until withConnectedSocket takes `appFD`, a failure
        // is ours to close.
        let context: NIOSSLContext?
        do { context = tls ? try serverContext(host: host) : nil } catch { close(appFD); return }
        let bootstrap = ClientBootstrap(group: group).channelInitializer { [self] ch in
            do {
                let ops = ch.pipeline.syncOperations
                if TransparentTrace.enabled { try ops.addHandler(TransparentTrace(label: "\(host):\(port) guest")) }
                if let context { try ops.addHandler(NIOSSLServerHandler(context: context)) }
                try ops.addHandler(RequestReader(proxy: self, profileID: profileID, host: host, port: port, tls: tls,
                                                 identity: identity))
                return ch.eventLoop.makeSucceededVoidFuture()
            } catch {
                return ch.eventLoop.makeFailedFuture(error)
            }
        }
        // Not closed on a failure: NIO took `appFD` over as it made the
        // channel and closes it on any failure after that; a close here
        // would hit whoever has the number by then. (The one failure before
        // it, BaseSocket's ignoreSIGPIPE, can't happen on Linux.)
        guard let ch = try? bootstrap.withConnectedSocket(appFD).wait() else { return }
        // Tracked (a quarantine's cutAll reaches it from now), then checked:
        // one that started since the flow arrived is seen.
        if !trackForFirewall(ch, profileID: profileID, host: host, port: port, route: "transparent", identity: identity)
            || WorkspaceQuarantine.shared.contains(profileID) {
            ch.close(promise: nil)
        }
    }

    /// Splice `appFD` to a fresh TCP connection to `destIP:destPort` — the
    /// exact address the guest chose, never re-resolved, so a pinned host
    /// reaches its real endpoint (macOS: MitmPassthrough.splice). Closes both
    /// when either side ends.
    // partial: NIO
    // @port MitmPassthrough.static splice(appFD: Int32, destIP: String, destPort: Int, profileID: UUID?) h=ac648426c5c022b0 @4bd8405e
    // partial: NIO ClientBootstrap to the IP literal
    // @port MitmPassthrough.static connectRawTCP(ip: String, port: Int) h=f75ed440ef40ca29 @4bd8405e
    func spliceRaw(appFD: Int32, destIP: String, destPort: Int, profileID: UUID? = nil) {
        // The relay is in the pipeline from the channel's first read: the
        // bytes the peeks left in the socket (a ClientHello) are held, not lost.
        let glue = ByteGlue(peer: nil)
        let bootstrap = ClientBootstrap(group: group).channelInitializer { ch in
            TransparentTrace.enabled
                ? ch.pipeline.addHandlers([TransparentTrace(label: "\(destIP):\(destPort) splice"), glue])
                : ch.pipeline.addHandler(glue)
        }
        guard let ip = OpenShellPolicy.IPAddress(destIP) else { close(appFD); return }
        // The entry's checks were seconds ago (the first-byte wait, the
        // attestor): a quarantine since then is seen before anything dials.
        if let profileID, WorkspaceQuarantine.shared.contains(profileID) { close(appFD); return }
        // Past here NIO owns `appFD` (serveTransparent): never closed here.
        guard let ch = try? bootstrap.withConnectedSocket(appFD).wait() else { return }
        if let profileID {
            // A quarantine cuts the splice (the channel, never a raw fd that
            // could be reused); registered, then checked again.
            let cut = WorkspaceQuarantine.shared.onQuarantine(profileID, runNow: false) { [weak ch] in
                ch?.eventLoop.execute { ch?.close(promise: nil) }
            }
            ch.closeFuture.whenComplete { _ in WorkspaceQuarantine.shared.remove(cut, for: profileID) }
            if WorkspaceQuarantine.shared.contains(profileID) { ch.close(promise: nil); return }
        }
        ch.eventLoop.execute { [self] in splice(ch, to: [ip], port: destPort, pending: ByteBuffer(), glue: glue) }
    }

    /// How long a diverted flow may stay silent before it's closed.
    nonisolated(unsafe) static var firstByteTimeoutMs: Int32 = 5000

    /// Whether `fd` has a byte to read within `timeoutMs` (not an EOF).
    // @port-skip linux-only: the transparent entry's first-byte wait (macOS peeks without one)
    static func waitForData(_ fd: Int32, timeoutMs: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, timeoutMs) > 0 else { return false }
        var b: UInt8 = 0
        return recv(fd, &b, 1, Int32(MSG_PEEK)) == 1
    }

    /// The HTTP request's host, peeked (not consumed): an absolute-form
    /// target's, else the Host header's, lowercased; nil when the stream
    /// doesn't look like HTTP.
    // @port MitmEngine.static peekHTTPHost(fd: Int32) h=dc2d3c5b62f40e6f @d7bd69f5
    static func peekHTTPHost(fd: Int32) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 4096, Int32(MSG_PEEK)) }
        guard n > 0, let text = String(bytes: buf.prefix(n), encoding: .isoLatin1),
              let firstLineEnd = text.range(of: "\r\n") else { return nil }
        let parts = text[..<firstLineEnd.lowerBound].split(separator: " ")
        guard parts.count >= 3, parts[2].hasPrefix("HTTP/") else { return nil }   // looks like HTTP?
        // absolute-form target: METHOD http://host[:port]/path HTTP/1.1
        let target = String(parts[1])
        if let schemeSep = target.range(of: "://") {
            let hostPart = target[schemeSep.upperBound...].prefix { $0 != "/" }
            let host = EgressPolicy.normalizedHost(hostPart.split(separator: ":").first.map(String.init) ?? String(hostPart))
            if !host.isEmpty { return host }
        }
        // origin-form: pull the Host header.
        for line in text.split(separator: "\r\n") where line.lowercased().hasPrefix("host:") {
            let v = line.dropFirst("host:".count).trimmingCharacters(in: .whitespaces)
            let host = EgressPolicy.normalizedHost(v.split(separator: ":").first.map(String.init) ?? v)
            if !host.isEmpty { return host }
        }
        return nil
    }
}

/// BROMURE_DEBUG_TRANSPARENT: a diverted flow's guest channel, traced: bytes
/// each way, its errors, why it ended.
// @port-skip linux-only: a diagnostic for the transparent path
final class TransparentTrace: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    static let enabled = ProcessInfo.processInfo.environment["BROMURE_DEBUG_TRANSPARENT"] != nil
    let label: String
    var inBytes = 0, outBytes = 0
    // @port-skip linux-only: see TransparentTrace
    init(label: String) { self.label = label }
    // @port-skip linux-only: see TransparentTrace
    private func log(_ s: String) { FileHandle.standardError.write(Data("[transparent] \(label): \(s)\n".utf8)) }
    // @port-skip linux-only: see TransparentTrace
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        inBytes += unwrapInboundIn(data).readableBytes
        context.fireChannelRead(data)
    }
    // @port-skip linux-only: see TransparentTrace
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        outBytes += unwrapOutboundIn(data).readableBytes
        let p = promise ?? context.eventLoop.makePromise()
        let at = outBytes
        p.futureResult.whenFailure { [self] e in log("write failed at \(at) B out: \(e)") }
        context.write(data, promise: p)
    }
    // @port-skip linux-only: see TransparentTrace
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        log("error \(error) after \(inBytes) B in, \(outBytes) B out")
        context.fireErrorCaught(error)
    }
    // @port-skip linux-only: see TransparentTrace
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        log("event \(event)")
        context.fireUserInboundEventTriggered(event)
    }
    // @port-skip linux-only: see TransparentTrace
    func channelInactive(context: ChannelHandlerContext) {
        log("inactive after \(inBytes) B in, \(outBytes) B out, writable \(context.channel.isWritable)")
        context.fireChannelInactive()
    }
    // @port-skip linux-only: see TransparentTrace
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        log("close(\(mode)) asked after \(inBytes) B in, \(outBytes) B out")
        context.close(mode: mode, promise: promise)
    }
}
