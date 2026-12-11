import Foundation
import NIOCore
import SandboxEngine

/// Where the proxy may send a guest: never to an address on this server.
/// macOS refuses those only under an OpenShell policy (its proxy runs on
/// the user's own Mac); a Linux server's loopback carries other users'
/// daemons and every host-local service, so here OpenShell's always-blocked
/// set (loopback, link-local with the cloud metadata address, unspecified)
/// is refused for every workspace, and on a multi-user server the host's own
/// addresses too, as the switch refuses them. The local-inference sentinel
/// (`bromure.llm`) stays the one remap (MitmProxy.route).
/// The name didn't resolve (timeout, SERVFAIL, a dropped query): the
/// proxy fails closed, never dialing the name itself.
struct ProxyDestinationUnresolved: Error, CustomStringConvertible {
    let host: String
    let port: Int
    // @port-skip linux-only: the refusal's text
    var description: String { "DNS resolution returned no addresses for \(host)" }
}

struct ProxyDestinationDenied: Error, CustomStringConvertible {
    let host: String
    let port: Int
    let reason: String
    // @port-skip linux-only: the refusal's text
    var description: String { reason }
}

extension MitmProxy {
    typealias IPAddress = OpenShellPolicy.IPAddress

    /// Resolve `host` and check every answer, off the event loop: the
    /// addresses to dial, or ProxyDestinationDenied, or
    /// ProxyDestinationUnresolved (no answer: never dialed by name). The
    /// sentinel is the one name not looked up (MitmProxy.route remaps it).
    /// Under the workspace's OpenShell policy every answer is also validated
    /// against its route's address authorization (macOS: UpstreamPinning.pin),
    /// so a private or rebinding answer can't redirect a request the policy
    /// allowed by name. A refusal is a Security Timeline event, as on macOS.
    // @port HTTPMitmConnection.checkDestination(host: String, port: Int) h=dd146338138184b2 @32a528c5
    // partial: async; connectUpstream calls it when nothing was pinned
    // @port UpstreamPinning.static checkedForDial(host: String, port: Int) h=d11184dafffd7c1d @578d196d
    func checkDestination(host: String, port: Int, profileID: UUID? = nil,
                          identity: OpenShellPolicy.BinaryIdentity? = nil,
                          on loop: EventLoop) -> EventLoopFuture<[IPAddress]> {
        // A host the workspace's routing serves on this machine isn't looked
        // up (nor its provider told, offline or DNS-filtered): its turn is
        // dialled to the engine. An upgrade to it, dialled for real, is
        // checked then (connectUpstream, no pinned addresses).
        if servedLocally(host: host, port: port, profileID: profileID) { return loop.makeSucceededFuture([]) }
        let egress = profileID.flatMap { guardrailsConfig(for: $0)?.egressPolicy }
        let refused = refusedDestination
        var future = Self.checkDestination(host: host, port: port, hostAddresses: true,
                                           openShell: egress?.openShell, identity: identity,
                                           enforceBinaries: egress?.enforceBinaries ?? false,
                                           hostOwn: refused, on: loop)
        // No policy to judge it by: a name with no answer yet isn't refused
        // here but at the dial, as macOS fails it lazily (the request may be
        // one answered on this machine).
        // As macOS's UpstreamPinning.pin(policy: policy?.openShell, …): it's
        // the OpenShell policy that decides, not the egress settings around it.
        if egress?.openShell == nil {
            future = future.flatMapError { e in
                e is ProxyDestinationUnresolved ? loop.makeSucceededFuture([]) : loop.makeFailedFuture(e)
            }
        }
        guard let profileID else { return future }
        return future.flatMapErrorThrowing { e in
            if let d = e as? ProxyDestinationDenied {
                SupplyChainLog.shared.record(
                    "[firewall] ✗ deny tcp \(host):\(port) — \(d.reason) (\(profileID.uuidString.prefix(8)))")
                BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall", eventData: [
                    "action": .string("deny"), "layer": .string("l4"), "proto": .string("tcp"),
                    "host": .string(host), "port": .int(port), "reason": .string(d.reason),
                ])
            }
            throw e
        }
    }

    // partial: async on an EventLoop; unresolved name is a typed error the instance method forgives without a policy
    // @port UpstreamPinning.static checkedAddresses(host: String, port: Int, resolver: (String,Int)->[IPAddress]) h=34ebf574a174d919 @578d196d
    static func checkDestination(host: String, port: Int, hostAddresses: Bool,
                                 openShell: OpenShellPolicy? = nil,
                                 identity: OpenShellPolicy.BinaryIdentity? = nil, enforceBinaries: Bool = false,
                                 resolver: @escaping @Sendable (String, Int) -> [IPAddress] = { resolve($0, port: $1) },
                                 hostOwn: @escaping @Sendable (IPAddress) -> Bool = { isHostOwn($0) },
                                 on loop: EventLoop) -> EventLoopFuture<[IPAddress]> {
        if host.lowercased() == InferenceService.localMitmHost { return loop.makeSucceededFuture([]) }
        let promise = loop.makePromise(of: [IPAddress].self)
        DispatchQueue.global(qos: .userInitiated).async {
            let resolved = resolver(host, port)
            if resolved.isEmpty {
                // An OpenShell policy judges a name with no answer as macOS's
                // UpstreamPinning.pin does: its denial (a 403 with the reason),
                // or, for a Bromure-managed endpoint, nothing pinned (dialed
                // later). Without one it's the dial's to fail.
                if openShell != nil {
                    if let reason = Self.openShellDenial(openShell, host: host, port: port, resolved: [],
                                                         identity: identity, enforceBinaries: enforceBinaries) {
                        FileHandle.standardError.write(Data("[mitm] ✗ deny tcp \(host):\(port) — \(reason)\n".utf8))
                        promise.fail(ProxyDestinationDenied(host: host, port: port, reason: reason))
                    } else {
                        promise.succeed([])
                    }
                    return
                }
                FileHandle.standardError.write(Data("[mitm] ✗ deny tcp \(host):\(port) — no address\n".utf8))
                promise.fail(ProxyDestinationUnresolved(host: host, port: port))
            } else if let reason = Self.destinationDenial(host: host, resolved: resolved, hostAddresses: hostAddresses,
                                                          hostOwn: hostOwn)
                        ?? Self.openShellDenial(openShell, host: host, port: port, resolved: resolved,
                                                identity: identity, enforceBinaries: enforceBinaries) {
                FileHandle.standardError.write(Data("[mitm] ✗ deny tcp \(host):\(port) — \(reason)\n".utf8))
                promise.fail(ProxyDestinationDenied(host: host, port: port, reason: reason))
            } else {
                promise.succeed(resolved)
            }
        }
        return promise.futureResult
    }

    /// Why OpenShell's address authorization refuses `resolved` for
    /// `host:port`; nil: allowed, or no policy. A Bromure-managed provider
    /// endpoint isn't pinned (UpstreamPinning.pin), but still gets the
    /// always-blocked check every destination gets here.
    // partial: runs on the answers checkDestination resolved
    // @port UpstreamPinning.static pin(policy: OpenShellPolicy?, host: String, port: Int, identity: OpenShellPolicy.BinaryIdentity?, enforceBinaries: Bool) h=a927a513c963a90b @578d196d
    static func openShellDenial(_ policy: OpenShellPolicy?, host: String, port: Int, resolved: [IPAddress],
                                identity: OpenShellPolicy.BinaryIdentity?, enforceBinaries: Bool) -> String? {
        guard let policy else { return nil }
        let p = UInt16(truncatingIfNeeded: port)
        if policy.networkPolicies.contains(where: { $0.endpoints.contains { $0.managed && $0.matches(host: host.lowercased(), port: p) } }) {
            return nil
        }
        switch policy.destinationPlan(host: host, port: p, identity: identity, enforceBinaries: enforceBinaries)
            .flatMap({ OpenShellPolicy.validateDestination($0, host: host, port: p, resolved: resolved) }) {
        case .success: return nil
        case .failure(let d): return d.reason
        }
    }

    /// Why `resolved` (the answers for `host`) may not be dialed; nil: it may.
    // partial: also refuses the server's own addresses (multi-user isolation)
    // @port UpstreamPinning.static defaultCheck(host: String, port: Int, resolver: (String,Int)->[IPAddress]) h=f8c0b23a8b74a92c @578d196d
    // partial: inline always-blocked check incl. embedded IPv4
    // @port UpstreamPinning.static isAlwaysBlocked(_: IPAddress) h=d67867eaf2abd8e5 @578d196d
    static func destinationDenial(host: String, resolved: [IPAddress], hostAddresses: Bool,
                                  hostOwn: (IPAddress) -> Bool = { isHostOwn($0) }) -> String? {
        for ip in resolved {
            // An IPv6 form that carries an IPv4 address is judged by it.
            if OpenShellPolicy.isAlwaysBlocked(ip) || Self.v4(ip).map({ OpenShellPolicy.isAlwaysBlocked(.v4($0)) }) == true {
                return "\(host) resolves to always-blocked address \(ip), connection rejected"
            }
            if hostAddresses, hostOwn(ip) || Self.v4(ip).map({ hostOwn(.v4($0)) }) == true {
                return "\(host) resolves to this server's own address \(ip), connection rejected"
            }
        }
        return nil
    }

    // @port-skip linux-only: multi-user isolation
    static func isHostOwn(_ ip: IPAddress) -> Bool {
        switch ip {
        case .v4(let v): return HostAddresses.shared.contains(v) || LANPools.shared.contains(v)
        case .v6(let b): return HostAddresses.shared.contains6(b)
        }
    }

    /// Another account's LAN pool address (a single-user server's refusal).
    // @port-skip linux-only: multi-user isolation
    static func isOtherLANPool(_ ip: IPAddress) -> Bool {
        if case .v4(let v) = ip { return LANPools.shared.containsOther(v) }
        return false
    }

    /// The IPv4 address `ip` is or carries: v4-mapped (::ffff:a.b.c.d),
    /// IPv4-compatible (::a.b.c.d), NAT64 (64:ff9b::/96, 64:ff9b:1::/48)
    /// and 6to4 (2002:aabb:ccdd::/48) forms included. Unreachable on most
    /// hosts, but a NAT64 or 6to4 route would make each a path.
    // @port UpstreamPinning.static embeddedV4(_: IPAddress) h=12c38e01c6bcfdf7 @578d196d
    static func v4(_ ip: IPAddress) -> UInt32? {
        switch ip {
        case .v4(let v): return v
        case .v6(let b):
            if let m = ip.mappedV4 { return m }
            let tail = UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15])
            if b[0..<12].allSatisfy({ $0 == 0 }), tail > 1 { return tail }        // not :: or ::1 (those are v6's own)
            if b[0..<12] == [0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0] { return tail }
            if b[0..<6] == [0x00, 0x64, 0xff, 0x9b, 0x00, 0x01] { return tail }
            if b[0] == 0x20, b[1] == 0x02 {
                return UInt32(b[2]) << 24 | UInt32(b[3]) << 16 | UInt32(b[4]) << 8 | UInt32(b[5])
            }
            return nil
        }
    }

    /// Every A/AAAA answer for `host` (an IP literal is its own answer).
    // @port UpstreamPinning.static resolve(_: String, port: Int) h=017333f9aa2e6c7d @b52f56b0
    static func resolve(_ host: String, port: Int) -> [IPAddress] {
        let lookup = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let ip = IPAddress(lookup) { return [ip] }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_flags = AI_ADDRCONFIG     // only families this host can reach
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(lookup, String(port), &hints, &res) == 0 else { return [] }
        defer { freeaddrinfo(res) }
        var out: [IPAddress] = []
        var cursor = res
        while let info = cursor {
            cursor = info.pointee.ai_next
            if info.pointee.ai_family == AF_INET {
                let a = info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                out.append(.v4(UInt32(bigEndian: a.sin_addr.s_addr)))
            } else if info.pointee.ai_family == AF_INET6 {
                let a = info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                out.append(.v6(withUnsafeBytes(of: a.sin6_addr) { Array($0) }))
            }
        }
        var seen = Set<IPAddress>()
        return out.filter { seen.insert($0).inserted }
    }

    /// The CONNECT's (or request's) 403 for a refused destination, as macOS
    /// answers one.
    // @port HTTPMitmConnection.destinationDeniedResponse(host: String, port: Int, reason: String) h=7a8983d9fb65d598 @d721d562
    static func destinationDeniedResponse(host: String, port: Int, reason: String) -> Data {
        Data(ProxyPolicy.destinationDenied(host: host, port: port, reason: reason).utf8)
    }
}
