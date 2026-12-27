import Foundation
import Crypto
import NIOCore
import NIOPosix
import NIOSSL
import SandboxEngine

// The database proxy (DBWireProxy, shared) on the Linux MiTM: a workspace's
// brokered Postgres / MySQL servers, the switch diverting their ports, and
// the proxy's view of this engine (macOS: MitmEngine+DBWire.swift and
// MitmEngine.setWireDatabases).

extension MitmProxy {
    /// Set the workspace's brokered database servers, and have the switch
    /// divert their ports to the proxy (empty clears). Open sessions whose
    /// credential changed or went are cut (`WireSessionRegistry.setRoutes`).
    // @port MitmEngine.setWireDatabases(_: [WireDatabaseRoute], for: UUID) h=3aa7ab977855cb88 @54d49a7bd
    func setWireDatabases(_ routes: [WireDatabaseRoute], for profileID: UUID) {
        wireRegistry.setRoutes(routes, for: profileID)
        let ports = Set(routes.map { UInt16(truncatingIfNeeded: $0.port) })
        onWireDatabasePorts.withLockedValue { $0 }?(profileID, ports)
    }

    // @port MitmEngine.wireDatabases(for: UUID) h=84480877e03102d0 @54d49a7bd
    func wireDatabases(for profileID: UUID) -> [WireDatabaseRoute] {
        wireRegistry.routes(for: profileID)
    }

    /// A transparently diverted flow to one of the workspace's database
    /// ports: the brokered server it's meant for gets the database proxy;
    /// another server on that port goes out untouched, as before the proxy
    /// existed. False when the port is no database's (the caller goes on).
    /// Decided before any peek or first-byte wait: a MySQL server speaks
    /// first, and both protocols would stall behind a TLS ClientHello peek.
    // @port-skip linux-only: the database branch of MitmEngine.acceptTransparentFlow (claimed there), out of the flow thread's body
    func acceptWireDatabaseFlow(appFD: Int32, profileID: UUID, destIP: String, destPort: Int,
                                identity: OpenShellPolicy.BinaryIdentity?) -> Bool {
        let routes = wireDatabases(for: profileID).filter { $0.port == destPort }
        guard !routes.isEmpty else { return false }
        let names = snoopedHostnames.withLockedValue { $0 }?(destIP) ?? []
        let matched = WireDatabaseRoute.matching(
            routes, destIP: destIP, destPort: destPort, snoopedNames: names,
            resolve: { host, port in Self.resolveAll(host, port: port).map { "\($0)" } })
        if matched.isEmpty {
            spliceRaw(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
            return true
        }
        let ctx = wireProxyContext(profileID: profileID, identity: identity)
        MitmTasks.spawn { await DBWireProxy(context: ctx, routes: matched).run(appFD: appFD) }
        return true
    }

    /// The host's own answer for `host` (the route matching's fallback when
    /// the guest's lookup wasn't seen).
    // @port-skip linux-only: UpstreamPinning.resolve's use in the database branch (ProxyDestination resolves asynchronously)
    static func resolveAll(_ host: String, port: Int) -> [OpenShellPolicy.IPAddress] {
        if let ip = OpenShellPolicy.IPAddress(host) { return [ip] }
        var hints = addrinfo()
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out: [OpenShellPolicy.IPAddress] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a.pointee.ai_addr, a.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0,
               let ip = OpenShellPolicy.IPAddress(String(cString: buf)), !out.contains(ip) {
                out.append(ip)
            }
            p = a.pointee.ai_next
        }
        return out
    }

    /// The database proxy's view of this engine for one workspace's flow.
    // partial: the destination check is the Linux proxy's (checkDestination: the host's own addresses refused, OpenShell pinning), dialed blocking; an e2e run dials only its test upstream
    // @port MitmEngine.wireProxyContext(profileID: UUID, identity: OpenShellPolicy.BinaryIdentity?) h=e8d88d577d8420ad @54d49a7bd
    func wireProxyContext(profileID: UUID, identity: OpenShellPolicy.BinaryIdentity?) -> WireProxyContext {
        let swapper = self.swapper
        let consent = self.consent
        let guardrailsBroker = self.guardrailsBroker
        return WireProxyContext(
            profileID: profileID,
            realSecret: { route in
                // The live swap entry: a 1Password reference is resolved (and
                // kept fresh) there; an unresolved one is no password.
                guard let e = swapper.entries(for: profileID).first(where: { $0.fake == route.fake }),
                      !e.isPlaceholder else { return nil }
                return e.real
            },
            approveCredential: { route in
                await consent.consent(profileID: profileID,
                                      credentialID: ConsentCredentialID.httpDatabase(route.endpointID),
                                      credentialDisplayName: route.displayName,
                                      scopeHint: "\(route.host):\(route.port)")
            },
            approveWrite: { route, sql, verdict in
                // The grant covers exactly this statement.
                let digest = SHA256.hash(data: Data(sql.utf8)).map { String(format: "%02x", $0) }.joined()
                let shown = sql.count > 120 ? String(sql.prefix(120)) + "…" : sql
                return await guardrailsBroker.consent(
                    profileID: profileID,
                    scope: "dbwire:\(route.endpointID.uuidString):\(digest)",
                    scopeDisplayName: "\(route.label) \(route.host): \(shown)",
                    operation: sql)
            },
            dialUpstream: { [weak self] route in
                guard let self else { throw WireError.upstream("the proxy is stopping") }
                return try self.dialWireUpstream(route, profileID: profileID, identity: identity)
            },
            guestTLSIdentity: { [weak self] host in
                guard let self else { throw WireError.upstream("the proxy is stopping") }
                return try self.serverContext(host: host, alpn: [])
            },
            pinnedFingerprints: { [weak self] host in
                self?.guardrailsConfig(for: profileID)?.pinnedFingerprints(for: host) ?? []
            },
            recordStatement: { [weak self] route, sql, verdict, refusal in
                guard let self, let store = self.traces.withLockedValue({ $0 }),
                      let trace = self.sessionTrace(for: profileID), trace.level.recordsActivity else { return }
                let oneLine = sql.split(whereSeparator: \.isNewline).joined(separator: " ")
                let body = trace.level == .all ? Data(sql.utf8) : nil
                let rec = TraceRecord(
                    sessionID: trace.sessionID, profileID: profileID,
                    host: route.host, port: route.port,
                    method: verdict.operation.uppercased(),
                    path: String(oneLine.prefix(500)),
                    statusCode: refusal == nil ? 200 : 403,
                    requestBytes: sql.utf8.count, responseBytes: 0, latencyMs: 0,
                    swaps: [], leaks: [], bodyStored: body != nil, wire: route.engine.rawValue)
                store.record(rec, requestBody: body, responseBody: nil)
            },
            emit: { type, data in
                BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: type, eventData: data)
            },
            register: { [weak self] route, usesDefaultDatabase, cut in
                // The firewall cuts it when a rule denies its server; the
                // route registry when its credential changes or goes.
                let token = EgressConnectionRegistry.shared.register(
                    profileID: profileID, host: route.host, port: route.port, route: "transparent",
                    rule: nil, identity: identity, cut: cut)
                let unregisterRoute = self?.wireRegistry.register(
                    profileID: profileID, route: route, usesDefaultDatabase: usesDefaultDatabase, cut: cut) ?? {}
                return {
                    EgressConnectionRegistry.shared.unregister(token)
                    unregisterRoute()
                }
            })
    }

    /// A TCP connection to the route's configured host (never the address
    /// the guest dialed), its addresses checked as every upstream's are.
    // @port-skip linux-only: the dialUpstream closure of MitmEngine.wireProxyContext over the Linux destination check
    func dialWireUpstream(_ route: WireDatabaseRoute, profileID: UUID,
                          identity: OpenShellPolicy.BinaryIdentity?) throws -> Int32 {
        let policy = guardrailsConfig(for: profileID)?.egressPolicy
        let p16 = UInt16(truncatingIfNeeded: route.port)
        // The switch judged the address the guest dialed; the proxy dials
        // the configured name, so the firewall judges that too.
        if let policy, policy.verdict(ip: nil, hostnames: [route.host], proto: .tcp, port: p16,
                                      identity: identity) == .deny {
            throw WireError.upstream("the firewall denies \(route.host):\(route.port)")
        }
        // An e2e run: its test upstream, or nothing.
        if let r = routeAllTo {
            guard let ip = Self.resolveAll(r.host, port: r.port).first else {
                throw WireError.upstream("e2e mode: the test upstream isn't usable")
            }
            return try Self.connectBlocking([ip], port: r.port)
        }
        if refusesRealUpstreams {
            throw WireError.upstream("e2e mode with no test upstream: no real host is dialed")
        }
        let loop = group.next()
        let addrs: [IPAddress]
        do {
            addrs = try checkDestination(host: route.host, port: route.port, profileID: profileID,
                                         identity: identity, on: loop).wait()
        } catch let d as ProxyDestinationDenied {
            throw WireError.upstream(d.reason)
        } catch {
            throw WireError.upstream("\(route.host) doesn't resolve")
        }
        guard !addrs.isEmpty else { throw WireError.upstream("\(route.host) doesn't resolve") }
        return try Self.connectBlocking(addrs, port: route.port)
    }

    /// The first of `addresses` that accepts, all dialed at once (10 s): a
    /// connected, blocking socket.
    // partial: the blocking dial, for the database proxy (the HTTP proxy's is UpstreamRace.connect); SIGPIPE ignored daemon-wide
    // @port UpstreamPinning.static connect(_: [IPAddress], port: Int) h=ab11c3acd71559c0 @578d196d
    static func connectBlocking(_ addresses: [OpenShellPolicy.IPAddress], port: Int) throws -> Int32 {
        var dialing: [(fd: Int32, address: String)] = []
        var failures: [String] = []            // "address: why", for the error
        defer { for d in dialing { fdClose(d.fd) } }
        // The winner is no longer one of `dialing`: blocking again, the caller's.
        func won(_ fd: Int32) -> Int32 {
            dialing.removeAll { $0.fd == fd }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            return fd
        }
        for ip in addresses {
            guard let sa = try? SocketAddress(ipAddress: "\(ip)", port: port) else { continue }
            let family: Int32 = { if case .v6 = ip { return AF_INET6 }; return AF_INET }()
            let fd = socket(family, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
            guard fd >= 0 else { failures.append("\(ip): \(String(cString: strerror(errno)))"); continue }
            fdSetNonBlocking(fd)
            let rc = sa.withSockAddr { p, len in connect(fd, p, socklen_t(len)) }
            let e = errno
            if rc == 0 {
                return won(fd)
            } else if e == EINPROGRESS {
                dialing.append((fd, "\(ip)"))
            } else {
                failures.append("\(ip): \(String(cString: strerror(e)))")
                fdClose(fd)
            }
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(UpstreamRace.timeoutSeconds)
        while !dialing.isEmpty, clock.now < deadline {
            var pfds = dialing.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
            let n = poll(&pfds, nfds_t(pfds.count), 1000)
            if n < 0 { if errno == EINTR { continue }; break }
            for p in pfds where p.revents != 0 {
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(p.fd, SOL_SOCKET, SO_ERROR, &err, &len)
                if err == 0, p.revents & Int16(POLLOUT) != 0 { return won(p.fd) }
                let address = dialing.first { $0.fd == p.fd }?.address ?? "?"
                failures.append("\(address): \(String(cString: strerror(err == 0 ? EIO : err)))")
                dialing.removeAll { $0.fd == p.fd }
                fdClose(p.fd)
            }
        }
        for d in dialing { failures.append("\(d.address): timed out after \(UpstreamRace.timeoutSeconds) s") }
        throw WireError.upstream(failures.isEmpty ? "no validated address to connect to on port \(port)"
            : "could not connect on port \(port): " + failures.joined(separator: "; "))
    }
}
