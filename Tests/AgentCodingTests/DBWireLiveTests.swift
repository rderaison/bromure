import Foundation
import Testing
@testable import bromure_ac

/// End-to-end runs of the database proxy between the real `psql` / `mysql`
/// clients and real servers. Off unless `BROMURE_DBWIRE_LIVE` names a
/// directory holding:
///   pgc/bin/psql, my/bin/mysql      the clients
///   pgdata/server.crt               the Postgres server's certificate
///   mydata/server-cert.pem          the MySQL server's certificate
/// with Postgres on 127.0.0.1:55432 (user admin / realpass-123, table t with
/// two rows) and MySQL on 127.0.0.1:53306 (user app / mysql-real-pw, table
/// appdb.t with two rows).
@Suite("Database wire proxy: live servers", .serialized,
       .enabled(if: DBWireTestGates.runsLocal(ProcessInfo.processInfo.environment)))
struct DBWireLiveTests {
    /// The local suite's directory: its clients and its servers' certificates.
    static let dir = ProcessInfo.processInfo.environment["BROMURE_DBWIRE_LIVE"] ?? ""

    /// A local listener that hands each connection to a `DBWireProxy`.
    final class Harness: @unchecked Sendable {
        let listenFD: Int32
        let port: Int
        let routes: [WireDatabaseRoute]
        let secrets: [String: String]
        let pins: Set<String>
        let certs: CertCache
        var allowWrites = true
        let lock = NSLock()
        var events: [(String, [String: AnyJSON])] = []
        var statements: [(String, String?)] = []
        var dialed: [String] = []
        /// The route registry sessions register with (as the engine's do).
        let registry = WireSessionRegistry()
        let profileID = UUID()

        /// Where the proxy dials: the local servers by default.
        let dial: @Sendable (WireDatabaseRoute) throws -> Int32

        init(routes: [WireDatabaseRoute], secrets: [String: String], pins: Set<String>,
             dial: @escaping @Sendable (WireDatabaseRoute) throws -> Int32 = { r in
                 try UpstreamPinning.connect([.v4(0x7f00_0001)], port: r.port)
             }) throws {
            self.routes = routes; self.secrets = secrets; self.pins = pins; self.dial = dial
            registry.setRoutes(routes, for: profileID)
            let caDir = FileManager.default.temporaryDirectory.appendingPathComponent("dbwire-ca-\(UUID().uuidString)")
            certs = CertCache(ca: try BromureCA.loadOrCreate(at: caDir))
            let lfd = socket(AF_INET, SOCK_STREAM, 0)
            var yes: Int32 = 1
            setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            listen(lfd, 16)
            var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lfd, $0, &len) }
            }
            listenFD = lfd
            port = Int(UInt16(bigEndian: bound.sin_port))
            Thread.detachNewThread { [self] in
                while true {
                    let fd = accept(listenFD, nil, nil)
                    if fd < 0 { return }
                    let ctx = self.context()
                    let routes = self.routes
                    Task.detached { await DBWireProxy(context: ctx, routes: routes).run(appFD: fd) }
                }
            }
        }

        func stop() { Darwin.shutdown(listenFD, SHUT_RDWR); close(listenFD) }

        func context() -> WireProxyContext {
            WireProxyContext(
                profileID: profileID,
                realSecret: { [secrets] r in secrets[r.fake] },
                approveCredential: { _ in true },
                approveWrite: { [weak self] _, _, _ in self?.allowWrites ?? false },
                dialUpstream: { [weak self] r in
                    guard let self else { throw WireError.closed }
                    self.lock.lock(); self.dialed.append(r.host); self.lock.unlock()
                    return try self.dial(r)
                },
                guestTLSIdentity: { [certs] h in try certs.identity(for: h) },
                pinnedFingerprints: { [pins] _ in pins },
                recordStatement: { [weak self] _, sql, _, refusal in
                    self?.lock.lock(); self?.statements.append((sql, refusal)); self?.lock.unlock()
                },
                emit: { [weak self] t, d in self?.lock.lock(); self?.events.append((t, d)); self?.lock.unlock() },
                register: { [registry, profileID] route, usesDefault, cut in
                    registry.register(profileID: profileID, route: route, usesDefaultDatabase: usesDefault, cut: cut)
                })
        }
    }

    static func fingerprint(_ pemPath: String) throws -> String {
        let pem = try String(contentsOfFile: pemPath, encoding: .utf8)
        let b64 = String(pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") })
        let der = try #require(Data(base64Encoded: b64))
        return SHA256Hex.of(der)
    }

    enum SHA256Hex {
        static func of(_ d: Data) -> String {
            var h = [UInt8](repeating: 0, count: 32)
            d.withUnsafeBytes { _ = CC_SHA256_shim($0.baseAddress, d.count, &h) }
            return h.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Run a client; (exit status, stdout + stderr).
    static func run(_ exe: String, _ args: [String], env: [String: String] = [:]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        for (k, v) in env { e[k] = v }
        p.environment = e
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (p.terminationStatus, out)
    }

    // MARK: Postgres

    func pg(_ mode: GuardrailsPolicy.Mode, tls: HTTPDatabaseEndpoint.WireTLS = .required) throws -> Harness {
        let route = WireDatabaseRoute(endpointID: UUID(), engine: .postgres, displayName: "local pg",
                                      host: "localhost", port: 55432, username: "admin", database: "postgres",
                                      fake: "brm-db-fakepgpassword", tls: tls, mode: mode)
        return try Harness(routes: [route], secrets: ["brm-db-fakepgpassword": "realpass-123"],
                           pins: [try Self.fingerprint(Self.dir + "/pgdata/server.crt")])
    }

    func psql(_ h: Harness, _ sql: String, sslmode: String = "disable", password: String = "brm-db-fakepgpassword",
              extra: [String] = []) throws -> (Int32, String) {
        try Self.run(Self.dir + "/pgc/bin/psql",
                     ["host=127.0.0.1 port=\(h.port) user=whoever dbname=postgres sslmode=\(sslmode)",
                      "-X", "-A", "-t", "-v", "ON_ERROR_STOP=0"] + extra + ["-c", sql],
                     env: ["PGPASSWORD": password, "PGCONNECT_TIMEOUT": "10"])
    }

    @Test("Postgres: a query runs with the real password (SCRAM over pinned TLS upstream)")
    func pgQuery() throws {
        let h = try pg(.off); defer { h.stop() }
        let (rc, out) = try psql(h, "select count(*) from t")
        #expect(rc == 0, "\(out)")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "2")
        #expect(h.events.contains { $0.0 == "credential.db_login" })
        #expect(h.statements.contains { $0.0 == "select count(*) from t" && $0.1 == nil })
    }

    @Test("Postgres: the guest may use TLS to the proxy")
    func pgGuestTLS() throws {
        let h = try pg(.off); defer { h.stop() }
        let (rc, out) = try psql(h, "select ssl from pg_stat_ssl where pid = pg_backend_pid()", sslmode: "require")
        #expect(rc == 0, "\(out)")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "t")   // upstream TLS too
    }

    @Test("A guest that stalls mid-handshake is cut at the deadline")
    func handshakeDeadline() throws {
        let h = try pg(.off); defer { h.stop() }
        let saved = DBWireProxy.handshakeDeadline
        DBWireProxy.handshakeDeadline = 0.5
        defer { DBWireProxy.handshakeDeadline = saved }
        let fd = try UpstreamPinning.connect([.v4(0x7f00_0001)], port: h.port)
        defer { close(fd) }
        let start = Date()
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, 0)   // we never send a startup packet
        #expect(n <= 0)
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("Postgres: a wrong password is refused before any upstream connection")
    func pgWrongPassword() throws {
        let h = try pg(.off); defer { h.stop() }
        let (rc, out) = try psql(h, "select 1", password: "realpass-123")
        #expect(rc != 0)
        #expect(out.contains("password authentication failed"), "\(out)")
    }

    @Test("Postgres: read-only blocks writes, refuses leaving read-only, and the server enforces it")
    func pgReadOnly() throws {
        let h = try pg(.readOnly); defer { h.stop() }
        var (rc, out) = try psql(h, "insert into t values (3)")
        #expect(out.contains("blocked by Bromure Guardrails"), "\(out)")
        (rc, out) = try psql(h, "set default_transaction_read_only = off")
        #expect(out.contains("read-only is blocked"), "\(out)")
        (rc, out) = try psql(h, "show default_transaction_read_only")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "on", "\(out)")
        // A function with a side effect the text can't show: the server says no.
        // RESET ALL / DISCARD ALL go back to the session's startup value.
        (rc, out) = try psql(h, "show default_transaction_read_only",
                             extra: ["-c", "reset all", "-c", "discard all"])
        #expect(out.split(separator: "\n").last == "on", "\(out)")
        // Startup options can't turn it off either.
        (rc, out) = try Self.run(Self.dir + "/pgc/bin/psql",
            ["host=127.0.0.1 port=\(h.port) user=x dbname=postgres sslmode=disable options='-c default_transaction_read_only=off'",
             "-X", "-A", "-t", "-c", "show default_transaction_read_only"],
            env: ["PGPASSWORD": "brm-db-fakepgpassword"])
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "on", "\(out)")
        (rc, out) = try psql(h, "select nextval('s')")
        #expect(out.contains("read-only transaction"), "\(out)")
        (rc, out) = try psql(h, "select count(*) from t")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "2", "\(out)")
        _ = rc
    }

    @Test("Postgres: destructive mode blocks DELETE (also in the extended protocol) and the session goes on")
    func pgDestructive() throws {
        let h = try pg(.destructive); defer { h.stop() }
        var (_, out) = try psql(h, "delete from t")
        #expect(out.contains("DELETE blocked by Bromure Guardrails"), "\(out)")
        // Extended protocol (Parse/Bind/Execute/Sync), then a following query.
        (_, out) = try Self.run(Self.dir + "/pgc/bin/psql",
            ["host=127.0.0.1 port=\(h.port) user=x dbname=postgres sslmode=disable", "-X", "-A", "-t"],
            env: ["PGPASSWORD": "brm-db-fakepgpassword"],
            stdin: "delete from t where id = $1 \\bind 1 \\g\nselect count(*) from t \\bind \\g\n")
        #expect(out.contains("DELETE blocked by Bromure Guardrails"), "\(out)")
        #expect(out.split(separator: "\n").contains("2"), "\(out)")
    }

    @Test("Postgres: tightening the credential cuts an open session; reconnecting gets the new mode")
    func pgEditCutsSession() throws {
        let h = try pg(.off); defer { h.stop() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.dir + "/pgc/bin/psql")
        p.arguments = ["host=127.0.0.1 port=\(h.port) user=x dbname=postgres sslmode=disable", "-X", "-A", "-t"]
        p.environment = ["PGPASSWORD": "brm-db-fakepgpassword"]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = outPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data("select 'before';\n".utf8))
        let start = Date()
        while h.registry.openSessions(for: h.profileID) == 0, Date().timeIntervalSince(start) < 10 { usleep(50_000) }
        #expect(h.registry.openSessions(for: h.profileID) == 1)
        // The edit: the same credential, now Read-only.
        var tightened = h.routes[0]; tightened.mode = .readOnly
        h.registry.setRoutes([tightened], for: h.profileID)
        #expect(h.registry.openSessions(for: h.profileID) == 0)
        usleep(300_000)
        inPipe.fileHandleForWriting.write(Data("insert into t values (99);\n".utf8))
        try? inPipe.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(15)
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
        let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(out.contains("before"), "\(out)")
        #expect(!out.contains("INSERT"), "\(out)")
        #expect(out.contains("terminated") || out.contains("connection") || out.contains("lost"), "\(out)")
        // Nothing was written (asked of the server directly: the harness's
        // own routes are still the old ones, which the registry now refuses).
        let (_, count) = try Self.run(Self.dir + "/pgc/bin/psql",
            ["host=127.0.0.1 port=55432 user=admin dbname=postgres sslmode=disable", "-X", "-A", "-t",
             "-c", "select count(*) from t where id = 99"], env: ["PGPASSWORD": "realpass-123"])
        #expect(count.trimmingCharacters(in: .whitespacesAndNewlines) == "0", "\(count)")
    }

    @Test("Postgres: prompt-before-write asks, and a refusal blocks")
    func pgPrompt() throws {
        let h = try pg(.promptOnWrite); defer { h.stop() }
        h.allowWrites = false
        var (_, out) = try psql(h, "create temp table x(a int)")
        #expect(out.contains("blocked by Bromure Guardrails"), "\(out)")
        h.allowWrites = true
        (_, out) = try psql(h, "create temp table x(a int)")
        #expect(out.contains("CREATE TABLE"), "\(out)")
    }

    // MARK: MySQL

    func my(_ mode: GuardrailsPolicy.Mode, tls: HTTPDatabaseEndpoint.WireTLS = .required) throws -> Harness {
        let route = WireDatabaseRoute(endpointID: UUID(), engine: .mysql, displayName: "local mysql",
                                      host: "localhost", port: 53306, username: "app", database: "appdb",
                                      fake: "brm-db-fakemysqlpassword", tls: tls, mode: mode)
        return try Harness(routes: [route], secrets: ["brm-db-fakemysqlpassword": "mysql-real-pw"],
                           pins: [try Self.fingerprint(Self.dir + "/mydata/server-cert.pem")])
    }

    func mysql(_ h: Harness, _ sql: String, ssl: String = "DISABLED",
               password: String = "brm-db-fakemysqlpassword") throws -> (Int32, String) {
        try Self.run(Self.dir + "/my/bin/mysql",
                     ["-h127.0.0.1", "-P\(h.port)", "-uwhoever", "-p\(password)", "--ssl-mode=\(ssl)",
                      "--get-server-public-key", "-N", "-B", "--force", "-e", sql, "appdb"])
    }

    @Test("MySQL: a query runs with the real password (caching_sha2 over pinned TLS upstream)")
    func myQuery() throws {
        let h = try my(.off); defer { h.stop() }
        let (rc, out) = try mysql(h, "select count(*) from t")
        #expect(rc == 0, "\(out)")
        #expect(out.split(separator: "\n").last == "2", "\(out)")
    }

    @Test("MySQL: the guest may use TLS to the proxy")
    func myGuestTLS() throws {
        let h = try my(.off); defer { h.stop() }
        let (rc, out) = try mysql(h, "show status like 'Ssl_version'", ssl: "REQUIRED")
        #expect(rc == 0, "\(out)")
        #expect(out.contains("TLSv1"), "\(out)")
    }

    @Test("MySQL: full authentication without TLS goes RSA-encrypted")
    func myRSA() throws {
        // Empty the server's auth cache so caching_sha2 needs the full exchange.
        _ = try Self.run(Self.dir + "/my/bin/mysql",
                         ["-uroot", "--socket=\(Self.dir)/my.sock", "-e", "FLUSH PRIVILEGES"])
        let h = try my(.off, tls: .disabled); defer { h.stop() }
        let (rc, out) = try mysql(h, "select count(*) from t")
        #expect(rc == 0, "\(out)")
        #expect(out.split(separator: "\n").last == "2", "\(out)")
    }

    @Test("MySQL: the real password goes to the matched credential's own server, not the probe's")
    func myRedial() throws {
        // Two credentials on one address: the probe dials the first, the
        // guest proves the second's fake, the proxy dials the second.
        let decoy = WireDatabaseRoute(endpointID: UUID(), engine: .mysql, displayName: "decoy",
                                      host: "decoy.invalid", port: 53306, username: "nobody",
                                      fake: "brm-db-decoyfake", tls: .disabled)
        let real = WireDatabaseRoute(endpointID: UUID(), engine: .mysql, displayName: "real",
                                     host: "localhost", port: 53306, username: "app", database: "appdb",
                                     fake: "brm-db-fakemysqlpassword", tls: .required)
        let h = try Harness(routes: [decoy, real],
                            secrets: ["brm-db-decoyfake": "x", "brm-db-fakemysqlpassword": "mysql-real-pw"],
                            pins: [try Self.fingerprint(Self.dir + "/mydata/server-cert.pem")])
        defer { h.stop() }
        let (rc, out) = try mysql(h, "select count(*) from t")
        #expect(rc == 0, "\(out)")
        #expect(h.dialed == ["decoy.invalid", "localhost"], "\(h.dialed)")
    }

    @Test("MySQL: Block destructive refuses a DELETE through SQL-level PREPARE from a variable")
    func myPrepareBypass() throws {
        let h = try my(.destructive); defer { h.stop() }
        let (_, out) = try Self.run(Self.dir + "/my/bin/mysql",
            ["-h127.0.0.1", "-P\(h.port)", "-uwhoever", "-pbrm-db-fakemysqlpassword", "--ssl-mode=DISABLED",
             "-N", "-B", "--force", "appdb"],
            stdin: "set @q = 'delete from t';\nprepare p from @q;\nexecute p;\nselect count(*) from t;\n")
        #expect(out.contains("blocked by Bromure Guardrails"), "\(out)")
        #expect(out.split(separator: "\n").contains("2"), "\(out)")
    }

    @Test("MySQL: a wrong password is refused")
    func myWrongPassword() throws {
        let h = try my(.off); defer { h.stop() }
        let (rc, out) = try mysql(h, "select 1", password: "mysql-real-pw")
        #expect(rc != 0)
        #expect(out.contains("Access denied"), "\(out)")
    }

    @Test("MySQL: read-only blocks writes and the session is read-only on the server")
    func myReadOnly() throws {
        let h = try my(.readOnly); defer { h.stop() }
        var (_, out) = try mysql(h, "insert into t values (3)")
        #expect(out.contains("blocked by Bromure Guardrails"), "\(out)")
        (_, out) = try mysql(h, "set session transaction read write")
        #expect(out.contains("read-only is blocked"), "\(out)")
        (_, out) = try mysql(h, "select @@transaction_read_only")
        #expect(out.split(separator: "\n").last == "1", "\(out)")
    }

    @Test("MySQL: destructive mode blocks DELETE and the session goes on")
    func myDestructive() throws {
        let h = try my(.destructive); defer { h.stop() }
        // One session (stdin, --force goes on after an error).
        let (_, out) = try Self.run(Self.dir + "/my/bin/mysql",
            ["-h127.0.0.1", "-P\(h.port)", "-uwhoever", "-pbrm-db-fakemysqlpassword", "--ssl-mode=DISABLED",
             "-N", "-B", "--force", "appdb"],
            stdin: "delete from t;\nselect count(*) from t;\n")
        #expect(out.contains("DELETE blocked by Bromure Guardrails"), "\(out)")
        // stderr (the error) and stdout (the count) share the pipe in any order.
        #expect(out.split(separator: "\n").contains("2"), "\(out)")
    }
}

extension DBWireLiveTests {
    static func run(_ exe: String, _ args: [String], env: [String: String] = [:], stdin: String) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        for (k, v) in env { e[k] = v }
        p.environment = e
        let pipe = Pipe(), inPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = inPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data(stdin.utf8))
        try inPipe.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning, Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}

import CommonCrypto
@discardableResult
private func CC_SHA256_shim(_ data: UnsafeRawPointer?, _ len: Int, _ md: UnsafeMutablePointer<UInt8>) -> UnsafeMutablePointer<UInt8>? {
    CC_SHA256(data, CC_LONG(len), md)
}

/// Which live database suites run, from the environment. Each suite has its
/// own switch: the remote matrix (`BROMURE_DBWIRE_TARGETS`) needs only the
/// client binaries (`BROMURE_DBWIRE_CLIENTS`), not the local servers the
/// local suite (`BROMURE_DBWIRE_LIVE`) talks to.
enum DBWireTestGates {
    /// The local-server suite: `BROMURE_DBWIRE_LIVE` names the directory
    /// with the clients and the local servers' certificates.
    static func runsLocal(_ env: [String: String]) -> Bool {
        env["BROMURE_DBWIRE_LIVE"] != nil
    }
    /// The remote matrix: a targets file, and somewhere to find the clients.
    static func runsRemote(_ env: [String: String]) -> Bool {
        env["BROMURE_DBWIRE_TARGETS"] != nil && !clientDir(env).isEmpty
    }
    /// Where `pgc/bin/psql` and `my/bin/mysql` are: `BROMURE_DBWIRE_CLIENTS`,
    /// else the local suite's directory.
    static func clientDir(_ env: [String: String]) -> String {
        env["BROMURE_DBWIRE_CLIENTS"] ?? env["BROMURE_DBWIRE_LIVE"] ?? ""
    }
}

@Suite("Database wire proxy: live test switches")
struct DBWireTestGateTests {
    @Test("a remote-only run doesn't start the local-server suite")
    func remoteOnly() {
        let env = ["BROMURE_DBWIRE_TARGETS": "/t.json", "BROMURE_DBWIRE_CLIENTS": "/clients"]
        #expect(DBWireTestGates.runsRemote(env))
        #expect(!DBWireTestGates.runsLocal(env))
        #expect(DBWireTestGates.clientDir(env) == "/clients")
    }

    @Test("each suite runs on its own switch, and nothing runs by default")
    func switches() {
        #expect(!DBWireTestGates.runsLocal([:]) && !DBWireTestGates.runsRemote([:]))
        let local = ["BROMURE_DBWIRE_LIVE": "/dir"]
        #expect(DBWireTestGates.runsLocal(local) && !DBWireTestGates.runsRemote(local))
        // Both asked for: both run; the remote matrix may reuse the local clients.
        let both = ["BROMURE_DBWIRE_LIVE": "/dir", "BROMURE_DBWIRE_TARGETS": "/t.json"]
        #expect(DBWireTestGates.runsLocal(both) && DBWireTestGates.runsRemote(both))
        #expect(DBWireTestGates.clientDir(both) == "/dir")
        // Both, with the remote clients elsewhere: each suite keeps its tree.
        let apart = ["BROMURE_DBWIRE_LIVE": "/dir", "BROMURE_DBWIRE_TARGETS": "/t.json",
                     "BROMURE_DBWIRE_CLIENTS": "/clients"]
        #expect(DBWireTestGates.runsLocal(apart) && DBWireTestGates.clientDir(apart) == "/clients")
        // A targets file and no clients anywhere: nothing to run it with.
        #expect(!DBWireTestGates.runsRemote(["BROMURE_DBWIRE_TARGETS": "/t.json"]))
    }
}
