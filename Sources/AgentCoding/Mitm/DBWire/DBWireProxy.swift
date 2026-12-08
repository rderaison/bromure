import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto   // swift-crypto: the same API off Apple platforms
#endif
import SandboxEngine

/// What the proxy needs from the rest of Bromure — the MITM engine in the
/// app, stubs in tests.
struct WireProxyContext: @unchecked Sendable {
    var profileID: UUID
    /// The real password behind a route's fake, nil when unavailable (an
    /// unresolved 1Password reference, a credential removed meanwhile).
    var realSecret: (WireDatabaseRoute) -> String?
    /// Credential approval ("ask before use"). Called only when the route asks for it.
    var approveCredential: (WireDatabaseRoute) async -> Bool
    /// Prompt-before-write: may this write run?
    var approveWrite: (WireDatabaseRoute, String, SQLClassifier.Verdict) async -> Bool
    /// Open a TCP connection to the route's host (resolved and checked host-side).
    var dialUpstream: (WireDatabaseRoute) throws -> Int32
    /// The certificate the proxy presents to the guest for `host`.
    var guestTLSIdentity: (String) throws -> WireTLSIdentity
    /// User-pinned upstream certificate fingerprints for `host`.
    var pinnedFingerprints: (String) -> Set<String> = { _ in [] }
    /// A statement went through the proxy (or was refused).
    var recordStatement: (WireDatabaseRoute, String, SQLClassifier.Verdict, String?) -> Void = { _, _, _, _ in }
    /// A Security Timeline event.
    var emit: (String, [String: AnyJSON]) -> Void = { _, _ in }
    /// Track the open session so a firewall change can cut it. Returns the
    /// unregister call.
    /// The Bool: the session signed in to the route's default database (the
    /// guest named none), so a changed default makes it stale.
    var register: (WireDatabaseRoute, Bool, @escaping @Sendable () -> Void) -> () -> Void = { _, _, _ in {} }
}

/// Host-side man-in-the-middle for the Postgres and MySQL wire protocols.
///
/// The guest connects to the real server's name and port; the switch diverts
/// the flow here. The proxy terminates the guest's authentication — the guest
/// proves it holds the workspace's *fake* password — then signs in to the
/// real server with the real password (SCRAM-SHA-256, md5 or cleartext for
/// Postgres; caching_sha2 / native / sha256 for MySQL), over TLS by default,
/// and relays the session. The real password never enters the VM, and a guest
/// that bypasses the proxy only has a password the server rejects.
///
/// While relaying it reads the statements the guest sends, records them in
/// the workspace's trace, and enforces the credential's Guardrails mode. A
/// refused statement is replaced by one that raises the refusal on the server
/// itself, so the protocol state — the transaction, the extended protocol's
/// skip-to-Sync, pipelined commands — stays exactly what the client expects.
/// In Read-only mode the server also enforces it: the session starts
/// read-only, and statements that would switch that off are refused.
@available(macOS, deprecated: 10.15)
final class DBWireProxy: @unchecked Sendable {
    let ctx: WireProxyContext
    let routes: [WireDatabaseRoute]
    /// How long a handshake step (guest sign-in, upstream sign-in) may take.
    nonisolated(unsafe) static var handshakeDeadline: Double = 30
    /// Largest statement the proxy holds to inspect.
    static let maxInspected = 128 * 1024 * 1024

    init(context: WireProxyContext, routes: [WireDatabaseRoute]) {
        precondition(!routes.isEmpty)
        self.ctx = context
        self.routes = routes
    }

    /// Serve one guest connection. Takes ownership of `appFD`.
    func run(appFD: Int32) async {
        let fdBox = FDBox(appFD)
        defer { fdBox.disarm(); fdBox.close() }
        fdBox.arm()
        switch routes[0].engine {
        case .postgres: await runPostgres(fdBox)
        case .mysql:    await runMySQL(fdBox)
        }
    }

    /// Owns the connection's file descriptors; `close` is idempotent, and
    /// `shutdown` wakes any thread blocked on them (a firewall cut).
    final class FDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var fds: [Int32]
        init(_ fd: Int32) { fds = [fd] }
        var guest: Int32 { lock.lock(); defer { lock.unlock() }; return fds[0] }
        func add(_ fd: Int32) { lock.lock(); fds.append(fd); lock.unlock() }
        /// Close one of the upstream fds (a probe connection given up).
        func remove(_ fd: Int32) {
            lock.lock()
            let had = fds.dropFirst().contains(fd)
            fds = [fds[0]] + fds.dropFirst().filter { $0 != fd }
            lock.unlock()
            if had { fdClose(fd) }
        }
        private var generation = 0
        /// A deadline fired and cut the connection. Set under `lock`, with
        /// the shutdown itself: once it's set no `disarm` reports the
        /// connection alive, and once `disarm` has run no timer cuts it.
        private var expired = false
        /// Cut the connection unless `disarm` (or another `arm`) comes
        /// first: a guest or server that stalls mid-handshake can't hold a
        /// worker forever. (Socket timeouts would make SecureTransport spin
        /// on errSSLWouldBlock instead.)
        func arm(_ seconds: Double = DBWireProxy.handshakeDeadline) {
            lock.lock(); generation += 1; let g = generation; lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self else { return }
                // The check and the cut are one step: a `disarm` either comes
                // before it (the timer is stale) or after (and sees `expired`).
                self.lock.lock(); defer { self.lock.unlock() }
                guard self.generation == g, !self.expired else { return }
                self.expired = true
                self.shutdownLocked()
            }
        }
        /// Stop the pending deadline. False when it has already cut the
        /// connection: the caller must not go on with it.
        @discardableResult
        func disarm() -> Bool {
            lock.lock(); defer { lock.unlock() }
            generation += 1
            return !expired
        }
        func shutdownAll() {
            lock.lock(); defer { lock.unlock() }
            shutdownLocked()
        }
        /// Under `lock`: the fds can't be closed (and their numbers reused by
        /// another connection) between reading them and shutting them down.
        private func shutdownLocked() {
            for fd in fds where fd >= 0 { fdShutdownBoth(fd) }
        }
        func close() {
            lock.lock(); let all = fds; fds = fds.map { _ in -1 }; lock.unlock()
            for fd in all where fd >= 0 { fdClose(fd) }
        }
    }

    static func debug(_ msg: String) {
        BACDebug.log("[dbwire]", msg)
    }

    private func findRoute(fake: String) -> WireDatabaseRoute? {
        var found: WireDatabaseRoute?
        let presented = Data(fake.utf8)
        for r in routes where wireConstantTimeEqual(Data(r.fake.utf8), presented) { found = r }
        return found
    }

    private func loginEvent(_ route: WireDatabaseRoute, guestUser: String, database: String, tls: Bool) {
        ctx.emit("credential.db_login", [
            "engine": .string(route.label),
            "name": .string(route.displayName),
            "host": .string("\(route.host):\(route.port)"),
            "user": .string(route.username),
            "guest_user": .string(guestUser),
            "database": .string(database),
            "tls": .bool(tls),
            "mode": .string(route.mode.rawValue),
        ])
    }

    /// Decide a statement under the route's mode: nil = forward it, else the
    /// refusal to raise on the server.
    private func decide(_ route: WireDatabaseRoute, sql: String, dialect: SQLClassifier.Dialect) async -> String? {
        let verdict = SQLClassifier.classify(sql, dialect: dialect)
        var refusal = SQLClassifier.blockReason(verdict, mode: route.mode, label: route.label)
        if refusal != nil, route.mode == .promptOnWrite, !verdict.unlocksReadOnly {
            if await ctx.approveWrite(route, sql, verdict) { refusal = nil }
        }
        ctx.recordStatement(route, sql, verdict, refusal)
        if let refusal {
            ctx.emit("guardrails.block", [
                "host": .string("\(route.host):\(route.port)"),
                "method": .string(verdict.operation.uppercased()),
                "path": .string(""),
                "reason": .string(refusal),
                "engine": .string(route.label),
            ])
        }
        return refusal
    }

    // MARK: - Upstream TLS

    /// Wrap a connected upstream fd in TLS (or not), per the route.
    private func upstreamStream(fd: Int32, route: WireDatabaseRoute, tls: Bool) throws -> WireEnd {
        guard tls else { return WireEnd(client: PlaintextClientStream(fd: fd), fd: fd) }
        let s = try TLSClientStream(fd: fd, peerName: route.host,
                                    pinnedFingerprints: ctx.pinnedFingerprints(route.host))
        do { try s.handshake() } catch {
            throw WireError.upstream("TLS to \(route.host) failed — the server's certificate isn't trusted on this Mac (\(error))")
        }
        return WireEnd(client: s, fd: fd)
    }

    /// Whether the real password itself (in cleartext, or RSA-encrypted to
    /// a key the server sent) may go to `host` on this leg: over verified
    /// TLS, or to a server on this machine. On a plaintext leg to anything
    /// else, whoever is on the path can strip TLS (If available) and answer
    /// as the server, asking for the cleartext or handing over its own key.
    /// Challenge-response sign-ins (SCRAM, md5, MySQL's scrambles) don't
    /// reveal it and stay allowed.
    static func mayRevealPassword(host: String, tls: Bool) -> Bool {
        if tls { return true }
        var h = host.lowercased()
        if h.hasPrefix("["), h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h == "localhost" { return true }
        switch OpenShellPolicy.IPAddress(h) {
        case .v4(let v)?: return v >> 24 == 127
        case .v6(let b)?:
            if b == [UInt8](repeating: 0, count: 15) + [1] { return true }
            if let v4 = OpenShellPolicy.IPAddress.v6(b).mappedV4 { return v4 >> 24 == 127 }
            return false
        case nil: return false
        }
    }

    /// One raw byte from a not-yet-wrapped fd (the reply to an SSLRequest).
    private static func readByte(_ fd: Int32) throws -> UInt8 {
        var b: UInt8 = 0
        while true {
            let n = fdRead(fd, &b, 1)
            if n == 1 { return b }
            if n == 0 { throw WireError.closed }
            if errno == EINTR { continue }
            throw WireError.upstream("read failed (\(errno))")
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try PlaintextClientStream(fd: fd).write(data)
    }

    // MARK: - Postgres

    private func runPostgres(_ fds: FDBox) async {
        let guestFD = fds.guest
        var guestEnd = WireEnd(server: PlaintextServerStream(fd: guestFD))
        var reader = WireReader(guestEnd)
        var guestTLS = false
        var params: [(String, String)] = []
        var minor: UInt16 = 0
        do {
            startup: while true {
                switch try PGWire.readStartupPacket(reader) {
                case .ssl:
                    guard !guestTLS else { throw WireError.protocolViolation("second SSLRequest") }
                    // Bytes pipelined after the SSLRequest would be read as if
                    // they came over TLS (CVE-2021-23222's shape): refuse.
                    guard !reader.hasBuffered else { throw WireError.protocolViolation("data after SSLRequest") }
                    try guestEnd.write(Data([UInt8(ascii: "S")]))
                    let tls = try TLSServerStream(fd: guestFD, identity: ctx.guestTLSIdentity(routes[0].host))
                    try tls.handshake()
                    guestEnd = WireEnd(server: tls)
                    reader = WireReader(guestEnd)
                    guestTLS = true
                case .gssEnc:
                    guard !reader.hasBuffered else { throw WireError.protocolViolation("data after GSSENCRequest") }
                    try guestEnd.write(Data([UInt8(ascii: "N")]))
                case .cancel(let pid, let key):
                    try forwardPostgresCancel(pid: pid, key: key)
                    return
                case .startup(_, let mi, let p):
                    minor = mi
                    params = p
                    break startup
                }
            }
        } catch {
            return
        }

        let guestUser = params.first { $0.0 == "user" }?.1 ?? ""
        func fail(_ msg: String, code: String) {
            _ = try? guestEnd.write(PGWire.error(msg, code: code, severity: "FATAL").encoded)
        }

        // Protocol 3.x newer than 3.0, or `_pq_.` extensions: tell the client
        // what we speak (3.0, none of them), as a server would.
        let unrecognized = params.map(\.0).filter { $0.hasPrefix("_pq_.") }
        do {
            if minor > 0 || !unrecognized.isEmpty {
                try guestEnd.write(PGWire.negotiateProtocolVersion(unrecognized: unrecognized).encoded)
            }
            // The guest proves it holds the fake: cleartext over the VM's
            // private link (a fake is worthless anywhere else).
            try guestEnd.write(PGWire.authCleartext().encoded)
            let pw = try PGWire.readMessage(reader)
            guard pw.type == UInt8(ascii: "p") else { throw WireError.protocolViolation("expected password") }
            let presented = String(decoding: pw.body.prefix { $0 != 0 }, as: UTF8.self)
            guard let route = findRoute(fake: presented) else {
                fail("password authentication failed for user \"\(guestUser)\"", code: "28P01")
                return
            }
            if route.requireApproval {
                guard fds.disarm() else { return }
                guard await ctx.approveCredential(route) else {
                    fail("Bromure: use of this database credential was denied", code: "28000")
                    return
                }
                fds.arm()
            }
            guard let real = ctx.realSecret(route) else {
                fail("Bromure: the password for \(route.displayName) isn't available on this Mac", code: "28000")
                return
            }

            // Upstream.
            let upFD: Int32
            do { upFD = try ctx.dialUpstream(route) } catch {
                fail("Bromure could not connect to \(route.host):\(route.port): \(error)", code: "08001")
                return
            }
            fds.add(upFD)
            var upTLS = false
            if route.tls != .disabled {
                try Self.writeAll(upFD, PGWire.encodeSSLRequest())
                switch try Self.readByte(upFD) {
                case UInt8(ascii: "S"): upTLS = true
                case UInt8(ascii: "N"):
                    if route.tls == .required {
                        fail("Bromure: \(route.host) doesn't offer TLS, which this credential requires", code: "08001")
                        return
                    }
                default:
                    fail("Bromure: unexpected reply from \(route.host) to the TLS request", code: "08001")
                    return
                }
            }
            let up: WireEnd
            do { up = try upstreamStream(fd: upFD, route: route, tls: upTLS) } catch {
                fail("\(error)", code: "08001")
                return
            }
            let upReader = WireReader(up)

            // Startup: the configured user, the guest's other parameters —
            // minus the ones that would take the session out of the proxy's
            // control (a replication connection streams WAL, not SQL) or, in
            // Read-only mode, out of read-only.
            var upParams: [(String, String)] = [("user", route.username)]
            let guestDatabase = params.first { $0.0 == "database" }?.1
            let database = guestDatabase ?? (route.database.isEmpty ? route.username : route.database)
            upParams.append(("database", database))
            for (k, v) in params {
                let lk = k.lowercased()
                if ["user", "database", "replication"].contains(lk) || lk.hasPrefix("_pq_.") { continue }
                if route.mode == .readOnly, Self.touchesReadOnly(k, value: lk == "options" ? v : "") { continue }
                upParams.append((k, v))
            }
            if route.mode == .readOnly { upParams.append(("default_transaction_read_only", "on")) }
            try up.write(PGWire.encodeStartup(params: upParams))

            // Authenticate upstream.
            var scram: SCRAMClient?
            authLoop: while true {
                let m = try PGWire.readMessage(upReader)
                switch m.type {
                case UInt8(ascii: "R"):
                    guard m.body.count >= 4 else { throw WireError.protocolViolation("short auth") }
                    let code = m.body.be32(at: 0)
                    switch code {
                    case 0: break authLoop
                    case 3:
                        guard Self.mayRevealPassword(host: route.host, tls: upTLS) else {
                            fail("Bromure: \(route.host) asks for the password in cleartext, which Bromure sends only over TLS",
                                 code: "28000")
                            return
                        }
                        try up.write(Self.pgPassword(Data(real.utf8)))
                    case 5:
                        guard m.body.count >= 8 else { throw WireError.protocolViolation("short md5 salt") }
                        let salt = Data(m.body.dropFirst(4).prefix(4))
                        try up.write(Self.pgPassword(Data(PGWire.md5Password(user: route.username, password: real, salt: salt).utf8)))
                    case 10:
                        let mechs = m.body.dropFirst(4).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                        guard mechs.contains("SCRAM-SHA-256") else {
                            throw WireError.authFailed("server offers no supported SASL mechanism (\(mechs.joined(separator: ", ")))")
                        }
                        var s = SCRAMClient(password: real)
                        let first = Data(s.clientFirst().utf8)
                        var b = Data(); b.appendCString("SCRAM-SHA-256"); b.appendBE32(UInt32(first.count)); b.append(first)
                        try up.write(PGWire.Message(type: UInt8(ascii: "p"), body: b).encoded)
                        scram = s
                    case 11:
                        guard var s = scram else { throw WireError.protocolViolation("SASLContinue without SASL") }
                        let final = try s.clientFinal(serverFirst: String(decoding: m.body.dropFirst(4), as: UTF8.self))
                        scram = s
                        try up.write(PGWire.Message(type: UInt8(ascii: "p"), body: Data(final.utf8)).encoded)
                    case 12:
                        guard let s = scram else { throw WireError.protocolViolation("SASLFinal without SASL") }
                        try s.verifyServerFinal(String(decoding: m.body.dropFirst(4), as: UTF8.self))
                    default:
                        throw WireError.authFailed("unsupported authentication method \(code)")
                    }
                case UInt8(ascii: "E"):
                    let f = PGWire.errorFields(m.body)
                    fail("\(route.host): \(f["M"] ?? "authentication failed")", code: f["C"] ?? "28000")
                    return
                case UInt8(ascii: "v"), UInt8(ascii: "N"):
                    continue
                default:
                    throw WireError.protocolViolation("unexpected message during authentication")
                }
            }

            // AuthenticationOk to the guest, then the server's own startup
            // tail (ParameterStatus, BackendKeyData, ReadyForQuery).
            try guestEnd.write(PGWire.authOK().encoded)
            var cancelKey: String?
            // Forgotten however the session ends (an error in the startup
            // tail included).
            defer { if let k = cancelKey { Self.cancelKeys.forget(k) } }
            while true {
                let m = try PGWire.readMessage(upReader)
                if m.type == UInt8(ascii: "K"), m.body.count >= 8 {
                    // A CancelRequest arrives on a connection of its own;
                    // this is how it finds its server again.
                    let k = CancelKeys.key(profileID: ctx.profileID, pid: m.body.be32(at: 0),
                                           secret: Data(m.body.dropFirst(4)))
                    Self.cancelKeys.remember(k, route: route)
                    cancelKey = k
                }
                try guestEnd.write(m.encoded)
                if m.type == UInt8(ascii: "E") { return }
                if m.type == UInt8(ascii: "Z") { break }
            }
            loginEvent(route, guestUser: guestUser, database: database, tls: upTLS)
            // A login that fell back on the credential's default database
            // must still find that default current: an edit while it waited
            // on approval would otherwise leave it in the old database.
            let unregister = ctx.register(route, guestDatabase == nil) { fds.shutdownAll() }
            defer { unregister() }
            // A deadline that fired meanwhile has cut it: no relay.
            guard fds.disarm() else { return }

            await relay(guest: guestEnd, guestLeftover: reader.takeLeftover(),
                        upstream: up, upstreamLeftover: upReader.takeLeftover(),
                        inspector: PGInspector(proxy: self, route: route))
        } catch let e as WireError {
            Self.debug("postgres session ended: \(e)")
            fail("Bromure: \(e)", code: "08P01")
        } catch {
            fail("Bromure: \(error)", code: "08P01")
        }
    }

    /// Whether a startup parameter (or the `options` command line it
    /// carries — `-c name=value`, `--name=value`, dashes for underscores)
    /// names a read-only setting.
    static func touchesReadOnly(_ key: String, value: String) -> Bool {
        let norm = { (s: String) in s.lowercased().replacingOccurrences(of: "-", with: "_") }
        return norm(key).contains("read_only") || norm(value).contains("read_only")
    }

    private static func pgPassword(_ secret: Data) -> Data {
        var b = secret; b.append(0)
        return PGWire.Message(type: UInt8(ascii: "p"), body: b).encoded
    }

    /// A CancelRequest arrives on its own connection; pass it to the server
    /// (over TLS when the credential uses it — servers accept one there).
    private func forwardPostgresCancel(pid: UInt32, key: Data) throws {
        // Only to the server that issued this key: an unknown key goes
        // nowhere (it would hand one server's secret to another).
        guard let route = Self.cancelKeys.route(CancelKeys.key(profileID: ctx.profileID, pid: pid, secret: key)),
              routes.contains(where: { $0.endpointID == route.endpointID }) else { return }
        let fd = try ctx.dialUpstream(route)
        defer { fdClose(fd) }
        var end = WireEnd(client: PlaintextClientStream(fd: fd), fd: fd)
        var tlsStream: TLSClientStream?
        if route.tls != .disabled {
            try Self.writeAll(fd, PGWire.encodeSSLRequest())
            if try Self.readByte(fd) == UInt8(ascii: "S") {
                let s = try TLSClientStream(fd: fd, peerName: route.host,
                                            pinnedFingerprints: ctx.pinnedFingerprints(route.host))
                try s.handshake()
                tlsStream = s
                end = WireEnd(client: s, fd: fd)
            } else if route.tls == .required {
                return
            }
        }
        try end.write(PGWire.encodeCancel(pid: pid, key: key))
        _ = try? end.read(1)
        _ = tlsStream
    }

    /// BackendKeyData of the live sessions → the server that issued it.
    static let cancelKeys = CancelKeys()
    final class CancelKeys: @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: WireDatabaseRoute] = [:]
        static func key(profileID: UUID, pid: UInt32, secret: Data) -> String {
            "\(profileID.uuidString)|\(pid)|\(secret.base64EncodedString())"
        }
        func remember(_ k: String, route: WireDatabaseRoute) { lock.lock(); routes[k] = route; lock.unlock() }
        func forget(_ k: String) { lock.lock(); routes[k] = nil; lock.unlock() }
        func route(_ k: String) -> WireDatabaseRoute? { lock.lock(); defer { lock.unlock() }; return routes[k] }
    }

    /// Reads the guest's Postgres messages; holds back and judges the ones
    /// that carry SQL (Query, Parse) or call a function directly.
    final class PGInspector: RelayInspector {
        let proxy: DBWireProxy
        let route: WireDatabaseRoute
        private var buf = Data()
        private var passRemaining = 0
        private var terminated = false

        init(proxy: DBWireProxy, route: WireDatabaseRoute) { self.proxy = proxy; self.route = route }

        func feed(_ data: Data) async -> (forward: Data, stop: Bool) {
            buf.append(data)
            var out = Data()
            while !buf.isEmpty {
                if passRemaining > 0 {
                    let n = min(passRemaining, buf.count)
                    out.append(buf.prefix(n)); buf.removeFirst(n); passRemaining -= n
                    continue
                }
                guard buf.count >= 5 else { break }
                let type = buf[buf.startIndex]
                let len = Int(buf.be32(at: 1))
                guard len >= 4 else { return (out, true) }
                let inspected = type == UInt8(ascii: "Q") || type == UInt8(ascii: "P") || type == UInt8(ascii: "F")
                if !inspected || (route.mode == .off && len > DBWireProxy.maxInspected) {
                    if type == UInt8(ascii: "X") { terminated = true }
                    passRemaining = len + 1
                    continue
                }
                guard len <= DBWireProxy.maxInspected else { return (out, true) }
                guard buf.count >= len + 1 else { break }
                let m = PGWire.Message(type: type, body: Data(buf[(buf.startIndex + 5)..<(buf.startIndex + 1 + len)]))
                buf.removeFirst(len + 1)
                if type == UInt8(ascii: "F") {
                    // Fast-path function call: no SQL to judge. Refused
                    // outside Off mode (a Query that raises gets the same
                    // ErrorResponse + ReadyForQuery reply).
                    if route.mode != .off {
                        let reason = "\(route.label) function call blocked by Bromure Guardrails"
                        proxy.ctx.emit("guardrails.block", [
                            "host": .string("\(route.host):\(route.port)"), "method": .string("FUNCTION CALL"),
                            "path": .string(""), "reason": .string(reason), "engine": .string(route.label),
                        ])
                        var b = Data(); b.appendCString(PGWire.raisingStatement(reason))
                        out.append(PGWire.Message(type: UInt8(ascii: "Q"), body: b).encoded)
                    } else {
                        out.append(m.encoded)
                    }
                    continue
                }
                guard let (_, sql) = PGWire.queryText(m) else { out.append(m.encoded); continue }
                if let refusal = await proxy.decide(route, sql: sql, dialect: .postgres) {
                    let replacement = type == UInt8(ascii: "P")
                        ? PGWire.failingParseStatement(refusal) : PGWire.raisingStatement(refusal)
                    out.append(PGWire.replacingQuery(m, with: replacement).encoded)
                } else {
                    out.append(m.encoded)
                }
            }
            return (out, false)
        }

        var finished: Bool { terminated && passRemaining == 0 && buf.isEmpty }
    }

    // MARK: - MySQL

    private func runMySQL(_ fds: FDBox) async {
        let guestFD = fds.guest
        var guestEnd = WireEnd(server: PlaintextServerStream(fd: guestFD))
        var seq: UInt8 = 0
        func sendGuest(_ payload: Data) throws {
            try guestEnd.write(MySQLWire.encode(payload, seq: seq))
            seq &+= 1
        }
        func failGuest(_ msg: String, code: UInt16 = 1045, state: String = "28000") {
            _ = try? guestEnd.write(MySQLWire.encode(MySQLWire.err(code: code, state: state, message: msg), seq: seq))
        }
        // The guest's greeting needs a server's version and capabilities,
        // so a first upstream connection comes before the guest says which
        // credential it holds. It is only a probe: the real password goes
        // to the matched credential's own server (dialed afresh below when
        // that's another one).
        let first = routes[0]
        var upFD: Int32
        do { upFD = try ctx.dialUpstream(first) } catch {
            failGuest("Bromure could not connect to \(first.host):\(first.port): \(error)", code: 2003, state: "HY000")
            return
        }
        fds.add(upFD)
        do {
            var rawUp = WireEnd(client: PlaintextClientStream(fd: upFD), fd: upFD)
            var rawUpReader = WireReader(rawUp)
            var greetPacket = try MySQLWire.readPacket(rawUpReader)
            var server = try MySQLWire.Greeting.parse(greetPacket.payload)
            guard server.capabilities & MySQLWire.required == MySQLWire.required else {
                failGuest("Bromure: \(first.host) speaks a MySQL protocol the proxy doesn't support", code: 2027, state: "HY000")
                return
            }

            // Our greeting: the server's identity, our own scramble, TLS
            // always on offer (the guest trusts Bromure's CA).
            let scramble = MySQLWire.makeScramble()
            var ours = server
            ours.scramble = scramble
            ours.authPlugin = "caching_sha2_password"
            ours.capabilities = (server.capabilities & MySQLWire.relayable & ~MySQLWire.localFiles) | MySQLWire.ssl
            seq = 0
            try sendGuest(ours.encode())

            var reader = WireReader(guestEnd)
            var pkt = try MySQLWire.readPacket(reader)
            var guestTLS = false
            if MySQLWire.HandshakeResponse.isSSLRequest(pkt.payload) {
                guard !reader.hasBuffered else { throw WireError.protocolViolation("data after SSLRequest") }
                let tls = try TLSServerStream(fd: guestFD, identity: ctx.guestTLSIdentity(first.host))
                try tls.handshake()
                guestEnd = WireEnd(server: tls)
                reader = WireReader(guestEnd)
                guestTLS = true
                pkt = try MySQLWire.readPacket(reader)
            }
            _ = guestTLS
            seq = pkt.seq &+ 1
            let hello = try MySQLWire.HandshakeResponse.parse(pkt.payload)

            // Which fake did the guest prove? Each candidate route's fake is
            // checked against the scramble response (caching_sha2 or native).
            func match(_ plugin: String, _ response: Data) -> WireDatabaseRoute? {
                var found: WireDatabaseRoute?
                for r in routes {
                    guard let expected = MySQLWire.authResponse(plugin: plugin, password: r.fake,
                                                                scramble: scramble, secure: false),
                          plugin == "caching_sha2_password" || plugin == "mysql_native_password"
                    else { continue }
                    if !response.isEmpty, wireConstantTimeEqual(expected, response) { found = r }
                }
                return found
            }
            var route = match(hello.authPlugin ?? "mysql_native_password", hello.authResponse)
            var fastAuthAck = hello.authPlugin == "caching_sha2_password"
            if route == nil, hello.authPlugin != "caching_sha2_password", hello.authPlugin != "mysql_native_password" {
                // Another plugin (or none): switch the guest to caching_sha2.
                try sendGuest(MySQLWire.authSwitch(plugin: "caching_sha2_password", data: scramble))
                let resp = try MySQLWire.readPacket(reader)
                seq = resp.seq &+ 1
                route = match("caching_sha2_password", resp.payload)
                fastAuthAck = true
            }
            guard let route else {
                failGuest("Access denied for user '\(hello.user)'")
                return
            }
            var waited = false
            if route.requireApproval {
                guard fds.disarm() else { return }
                guard await ctx.approveCredential(route) else {
                    failGuest("Bromure: use of this database credential was denied")
                    return
                }
                fds.arm()
                waited = true
            }
            guard let real = ctx.realSecret(route) else {
                failGuest("Bromure: the password for \(route.displayName) isn't available on this Mac")
                return
            }
            // Another server than the probe's (or a probe that idled through
            // an approval prompt, which the server may have timed out): dial
            // the matched credential's own server. It must speak everything
            // the guest already agreed to.
            if route.host != first.host || route.port != first.port || waited {
                fds.remove(upFD)
                do { upFD = try ctx.dialUpstream(route) } catch {
                    failGuest("Bromure could not connect to \(route.host):\(route.port): \(error)", code: 2003, state: "HY000")
                    return
                }
                fds.add(upFD)
                rawUp = WireEnd(client: PlaintextClientStream(fd: upFD), fd: upFD)
                rawUpReader = WireReader(rawUp)
                greetPacket = try MySQLWire.readPacket(rawUpReader)
                server = try MySQLWire.Greeting.parse(greetPacket.payload)
                let agreed = hello.capabilities & ours.capabilities & ~MySQLWire.ssl
                guard server.capabilities & MySQLWire.required == MySQLWire.required,
                      agreed & ~server.capabilities == 0 else {
                    failGuest("Bromure: \(route.host) doesn't support the protocol options the client chose", code: 2027, state: "HY000")
                    return
                }
            }

            // Upstream authentication with the real password.
            var upSeq = greetPacket.seq &+ 1
            var up = rawUp
            var upTLS = false
            var caps = hello.capabilities & ours.capabilities & ~MySQLWire.ssl
            caps |= MySQLWire.protocol41 | MySQLWire.secureConnection | MySQLWire.pluginAuth
            caps &= server.capabilities | MySQLWire.ssl
            if route.tls != .disabled {
                if server.capabilities & MySQLWire.ssl != 0 {
                    var req = hello; req.capabilities = caps
                    try up.write(MySQLWire.encode(req.encodeSSLRequest(), seq: upSeq))
                    upSeq &+= 1
                    caps |= MySQLWire.ssl
                    up = try upstreamStream(fd: upFD, route: route, tls: true)
                    upTLS = true
                } else if route.tls == .required {
                    failGuest("Bromure: \(route.host) doesn't offer TLS, which this credential requires", code: 2026, state: "HY000")
                    return
                }
            }
            let upReader = upTLS ? WireReader(up) : rawUpReader
            var plugin = server.authPlugin
            var upScramble = server.scramble
            var resp = hello
            resp.capabilities = caps
            resp.user = route.username
            resp.authPlugin = plugin
            resp.authResponse = MySQLWire.authResponse(plugin: plugin, password: real, scramble: upScramble,
                                                       secure: upTLS) ?? Data()
            try up.write(MySQLWire.encode(resp.encode(), seq: upSeq))
            upSeq &+= 1
            var okPayload = Data()
            authLoop: while true {
                let p = try MySQLWire.readPacket(upReader)
                upSeq = p.seq &+ 1
                guard let tag = p.payload.first else { throw WireError.protocolViolation("empty auth packet") }
                switch tag {
                case 0x00:
                    okPayload = p.payload
                    break authLoop
                case 0xFF:
                    failGuest("\(route.host): \(MySQLWire.errMessage(p.payload))")
                    return
                case 0xFE:
                    // AuthSwitchRequest: another plugin, a fresh scramble.
                    let body = p.payload.dropFirst()
                    let z = body.firstIndex(of: 0) ?? body.endIndex
                    plugin = String(decoding: body[body.startIndex..<z], as: UTF8.self)
                    var data = z < body.endIndex ? Data(body[(z + 1)...]) : Data()
                    while data.last == 0 { data.removeLast() }
                    upScramble = data
                    guard let r = MySQLWire.authResponse(plugin: plugin, password: real, scramble: upScramble,
                                                         secure: upTLS) else {
                        throw WireError.authFailed("server asked for unsupported plugin \(plugin)")
                    }
                    try up.write(MySQLWire.encode(r, seq: upSeq)); upSeq &+= 1
                case 0x01:
                    let more = p.payload.dropFirst()
                    if plugin == "caching_sha2_password", more.count == 1, more.first == 3 {
                        continue   // fast auth succeeded; the OK follows
                    }
                    if plugin == "caching_sha2_password", more.count == 1, more.first == 4 {
                        // Full authentication: the password itself, over TLS
                        // in the clear, otherwise RSA-encrypted to the
                        // server's key (asked for here). That key comes
                        // unauthenticated, so only from a server on this
                        // machine.
                        guard Self.mayRevealPassword(host: route.host, tls: upTLS) else {
                            failGuest("Bromure: \(route.host) asks for the password itself (caching_sha2_password full authentication), which Bromure sends only over TLS",
                                      code: 2061, state: "HY000")
                            return
                        }
                        if upTLS {
                            try up.write(MySQLWire.encode(Data(real.utf8) + Data([0]), seq: upSeq))
                        } else {
                            try up.write(MySQLWire.encode(Data([2]), seq: upSeq))
                        }
                        upSeq &+= 1
                        continue
                    }
                    // A public key (caching_sha2 after our request, sha256_password).
                    let pem = String(decoding: more, as: UTF8.self)
                    guard pem.contains("BEGIN PUBLIC KEY") else {
                        throw WireError.protocolViolation("unexpected auth data")
                    }
                    guard Self.mayRevealPassword(host: route.host, tls: upTLS) else {
                        failGuest("Bromure: \(route.host) asks for the password encrypted to a key it sent over plaintext, which Bromure doesn't trust; use TLS",
                                  code: 2061, state: "HY000")
                        return
                    }
                    Self.debug("mysql \(route.host): full authentication, RSA-encrypted (\(plugin))")
                    let enc = try MySQLWire.rsaEncryptedPassword(real, scramble: upScramble, publicKeyPEM: pem)
                    try up.write(MySQLWire.encode(enc, seq: upSeq)); upSeq &+= 1
                default:
                    throw WireError.protocolViolation("unexpected auth packet 0x\(String(tag, radix: 16))")
                }
            }

            // Read-only mode: the server enforces it too.
            if route.mode == .readOnly {
                let q = Data([MySQLWire.comQuery]) + Data("SET SESSION TRANSACTION READ ONLY".utf8)
                try up.write(MySQLWire.encode(q, seq: 0))
                let r = try MySQLWire.readPacket(upReader)
                guard r.payload.first == 0x00 else {
                    failGuest("Bromure: \(route.host) refused to make the session read-only: \(MySQLWire.errMessage(r.payload))",
                              code: 1105, state: "HY000")
                    return
                }
            }

            if fastAuthAck { try sendGuest(Data([0x01, 0x03])) }
            try sendGuest(okPayload)
            loginEvent(route, guestUser: hello.user, database: hello.database ?? "", tls: upTLS)
            // MySQL signs in to the database the guest named, never the
            // route's default: that can't go stale.
            let unregister = ctx.register(route, false) { fds.shutdownAll() }
            defer { unregister() }
            // A deadline that fired meanwhile has cut it: no relay.
            guard fds.disarm() else { return }

            await relay(guest: guestEnd, guestLeftover: reader.takeLeftover(),
                        upstream: up, upstreamLeftover: upReader.takeLeftover(),
                        inspector: MySQLInspector(proxy: self, route: route))
        } catch {
            Self.debug("mysql session ended: \(error)")
            failGuest("Bromure: \(error)", code: 2013, state: "HY000")
        }
    }

    /// Reads the guest's MySQL commands; holds back and judges the ones that
    /// carry SQL (COM_QUERY, COM_STMT_PREPARE) and refuses the ones that
    /// would leave the proxy's control (re-authentication, replication).
    final class MySQLInspector: RelayInspector {
        let proxy: DBWireProxy
        let route: WireDatabaseRoute
        private var buf = Data()
        /// Bytes of the current physical packet still to pass through.
        private var passRemaining = 0
        /// The command being passed through continues in another packet.
        private var passContinues = false
        /// A held command's payload so far (multi-packet).
        private var held: Data?
        private var terminated = false

        init(proxy: DBWireProxy, route: WireDatabaseRoute) { self.proxy = proxy; self.route = route }

        func feed(_ data: Data) async -> (forward: Data, stop: Bool) {
            buf.append(data)
            var out = Data()
            while !buf.isEmpty {
                if passRemaining > 0 {
                    let n = min(passRemaining, buf.count)
                    out.append(buf.prefix(n)); buf.removeFirst(n); passRemaining -= n
                    continue
                }
                guard buf.count >= 4 else { break }
                let len = buf.le24(at: 0)
                let seq = buf[buf.startIndex + 3]
                if held == nil {
                    if passContinues {
                        // Next packet of a command passed through unread.
                        passContinues = len == MySQLWire.maxPayload
                        passRemaining = 4 + len
                        continue
                    }
                    // A new command: its first payload byte decides.
                    guard buf.count >= 5 || len == 0 else { break }
                    let cmd: UInt8 = len == 0 ? 0 : buf[buf.startIndex + 4]
                    _ = seq
                    if !Self.inspected(cmd) {
                        if cmd == MySQLWire.comQuit { terminated = true }
                        passContinues = len == MySQLWire.maxPayload
                        passRemaining = 4 + len
                        continue
                    }
                    held = Data()
                }
                // Holding: gather the whole command.
                guard buf.count >= 4 + len else { break }
                held!.append(buf[(buf.startIndex + 4)..<(buf.startIndex + 4 + len)])
                buf.removeFirst(4 + len)
                if held!.count > DBWireProxy.maxInspected { return (out, true) }
                if len == MySQLWire.maxPayload { continue }
                let payload = held!
                held = nil
                out.append(await judge(payload))
            }
            return (out, false)
        }

        private static func inspected(_ cmd: UInt8) -> Bool {
            [MySQLWire.comQuery, MySQLWire.comStmtPrepare, MySQLWire.comChangeUser, MySQLWire.comBinlogDump,
             MySQLWire.comBinlogDumpGTID, MySQLWire.comRegisterSlave, MySQLWire.comTableDump,
             MySQLWire.comResetConnection, MySQLWire.comClone].contains(cmd)
        }

        private func refuse(_ reason: String, operation: String) -> Data {
            proxy.ctx.emit("guardrails.block", [
                "host": .string("\(route.host):\(route.port)"), "method": .string(operation),
                "path": .string(""), "reason": .string(reason), "engine": .string(route.label),
            ])
            return MySQLWire.encode(Data([MySQLWire.comQuery]) + Data(MySQLWire.raisingStatement(reason).utf8), seq: 0)
        }

        private func judge(_ payload: Data) async -> Data {
            let cmd = payload.first ?? 0
            switch cmd {
            case MySQLWire.comQuery, MySQLWire.comStmtPrepare:
                let sql = String(decoding: payload.dropFirst(), as: UTF8.self)
                if let refusal = await proxy.decide(route, sql: sql, dialect: .mysql) {
                    return MySQLWire.encode(Data([MySQLWire.comQuery]) + Data(MySQLWire.raisingStatement(refusal).utf8), seq: 0)
                }
                return MySQLWire.encode(payload, seq: 0)
            case MySQLWire.comChangeUser:
                return refuse("Bromure: changing user on a brokered connection isn't allowed", operation: "CHANGE USER")
            case MySQLWire.comResetConnection:
                // A reset would also reset the read-only session.
                if route.mode == .readOnly {
                    return refuse("Bromure: resetting a read-only connection isn't allowed; reconnect instead",
                                  operation: "RESET CONNECTION")
                }
                return MySQLWire.encode(payload, seq: 0)
            default:
                // Replication (binlog dump, register replica, table dump)
                // and COM_CLONE (a copy of the whole instance).
                return refuse("Bromure: replication and clone commands aren't allowed on a brokered connection",
                              operation: "REPLICATION")
            }
        }

        var finished: Bool { terminated && passRemaining == 0 && buf.isEmpty }
    }

    // MARK: - Relay

    /// Pump both directions until either side closes. Guest → server bytes
    /// go through `inspector`; server → guest bytes pass untouched.
    private func relay(guest: WireEnd, guestLeftover: Data, upstream: WireEnd, upstreamLeftover: Data,
                       inspector: RelayInspector) async {
        guest.setNonBlocking()
        upstream.setNonBlocking()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await Self.pump(from: guest, to: upstream, initial: guestLeftover) { data in
                    await inspector.feed(data)
                }
            }
            group.addTask {
                await Self.pump(from: upstream, to: guest, initial: upstreamLeftover) { ($0, false) }
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// One direction: drain what's readable (SecureTransport can hold more
    /// than `poll` sees), transform, write with backpressure, wait.
    static func pump(from: WireEnd, to: WireEnd, initial: Data,
                     transform: (Data) async -> (forward: Data, stop: Bool)) async {
        var pending = Data()
        var first = initial
        while true {
            if Task.isCancelled { return }
            var eof = false
            var stop = false
            var chunk = Data()
            if !first.isEmpty { chunk = first; first = Data() }
            drain: while chunk.count < 1 << 20 {
                let outcome: StreamReadOutcome
                do { outcome = try from.readNB(64 * 1024) } catch { eof = true; break drain }
                switch outcome {
                case .bytes(let d): chunk.append(d)
                case .wouldBlock: break drain
                case .eof: eof = true; break drain
                }
            }
            if !chunk.isEmpty {
                let (fwd, s) = await transform(chunk)
                pending.append(fwd)
                stop = s
            }
            while !pending.isEmpty {
                let n: Int
                do { n = try to.writeNB(pending) } catch { return }
                if n > 0 { pending.removeFirst(n); continue }
                if Task.isCancelled { return }
                var pfd = pollfd(fd: to.fd, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, 250) < 0 && errno != EINTR { return }
            }
            if eof || stop { return }
            var pfd = pollfd(fd: from.fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 250) < 0 && errno != EINTR { return }
        }
    }
}

/// Judges the guest → server byte stream of one relayed session.
protocol RelayInspector: AnyObject, Sendable {
    func feed(_ data: Data) async -> (forward: Data, stop: Bool)
}

extension DBWireProxy.PGInspector: @unchecked Sendable {}
extension DBWireProxy.MySQLInspector: @unchecked Sendable {}
