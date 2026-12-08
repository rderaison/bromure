import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The database proxy against a matrix of real servers (versions, auth
/// plugins, TLS on/off). Off unless `BROMURE_DBWIRE_TARGETS` names a JSON
/// file listing them and `BROMURE_DBWIRE_CLIENTS` names the directory with
/// the `psql` / `mysql` clients (`pgc/bin`, `my/bin`). It doesn't need the
/// local servers: without `BROMURE_DBWIRE_LIVE`, `DBWireLiveTests` stays off
/// (`BROMURE_DBWIRE_LIVE` alone also locates the clients). Each target:
///   {"name", "engine": "postgres"|"mysql", "host", "port", "user", "password",
///    "tls": "required"|"preferred"|"disabled", "pin": "<sha256 hex, colons ok>",
///    "flushAs": "root:<password>" (optional: FLUSH PRIVILEGES first, forcing
///    caching_sha2's full authentication)}
/// and holds database `appdb` with a two-row table `t` the user may write.
/// With `via`, warm the relays first: through a one-connection `nc` relay to
/// a k8s load balancer, the first TLS handshake after ~15 s idle is cut by
/// the path (the stock `mysql` client fails the same way).
@Suite("Database wire proxy: remote server matrix", .serialized,
       .enabled(if: DBWireTestGates.runsRemote(ProcessInfo.processInfo.environment)))
struct DBWireRemoteTests {
    struct Target: Codable, Sendable, CustomStringConvertible {
        var name: String, engine: String, host: String, port: Int, user: String, password: String
        var tls: String, pin: String
        var flushAs: String?
        /// Dial 127.0.0.1:<via> instead (a local forwarder: a test runner
        /// may lack macOS Local Network access the app has).
        var via: Int?
        var description: String { name }
    }

    static let targets: [Target] = {
        guard let path = ProcessInfo.processInfo.environment["BROMURE_DBWIRE_TARGETS"],
              let data = FileManager.default.contents(atPath: path) else { return [] }
        return (try? JSONDecoder().decode([Target].self, from: data)) ?? []
    }()
    static let dir = DBWireTestGates.clientDir(ProcessInfo.processInfo.environment)
    static let fake = "brm-db-remotematrixfakepassword"

    func harness(_ t: Target, mode: GuardrailsPolicy.Mode) throws -> DBWireLiveTests.Harness {
        let route = WireDatabaseRoute(
            endpointID: UUID(), engine: t.engine == "postgres" ? .postgres : .mysql, displayName: t.name,
            host: t.host, port: t.port, username: t.user, database: "appdb", fake: Self.fake,
            tls: HTTPDatabaseEndpoint.WireTLS(rawValue: t.tls) ?? .required, mode: mode)
        let pin = t.pin.replacingOccurrences(of: ":", with: "").lowercased()
        return try DBWireLiveTests.Harness(
            routes: [route], secrets: [Self.fake: t.password], pins: pin.isEmpty ? [] : [pin],
            dial: { [via = t.via] r in
                if let via { return try UpstreamPinning.connect([.v4(0x7f00_0001)], port: via) }
                guard let ip = UpstreamPinning.IPAddress(r.host) else { throw WireError.upstream("not an IP") }
                return try UpstreamPinning.connect([ip], port: r.port)
            })
    }

    /// Run `sql` through the proxy; stdout + stderr.
    func run(_ t: Target, _ h: DBWireLiveTests.Harness, _ sql: [String]) throws -> String {
        if t.engine == "postgres" {
            return try DBWireLiveTests.run(Self.dir + "/pgc/bin/psql",
                ["host=127.0.0.1 port=\(h.port) user=agent dbname=appdb sslmode=disable", "-X", "-A", "-t"]
                    + sql.flatMap { ["-c", $0] },
                env: ["PGPASSWORD": Self.fake, "PGCONNECT_TIMEOUT": "15"]).1
        }
        return try DBWireLiveTests.run(Self.dir + "/my/bin/mysql",
            ["-h127.0.0.1", "-P\(h.port)", "-uagent", "-p\(Self.fake)", "--ssl-mode=DISABLED", "-N", "-B",
             "--force", "appdb"],
            stdin: sql.map { $0 + ";\n" }.joined()).1
    }

    func lines(_ out: String) -> [String] {
        out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.contains("[Warning]") }
    }

    @Test("Signs in with the real password and relays queries", .serialized, arguments: Self.targets)
    func query(_ t: Target) throws {
        if let flush = t.flushAs, let colon = flush.firstIndex(of: ":") {
            let (rc, out) = try DBWireLiveTests.run(Self.dir + "/my/bin/mysql",
                ["-h\(t.via == nil ? t.host : "127.0.0.1")", "-P\(t.via ?? t.port)",
                 "-u\(flush[..<colon])", "-p\(flush[flush.index(after: colon)...])",
                 "--ssl-mode=REQUIRED", "-e", "FLUSH PRIVILEGES"])
            #expect(rc == 0, "\(t.name): FLUSH PRIVILEGES failed: \(out)")
        }
        let h = try harness(t, mode: .off); defer { h.stop() }
        let out = try run(t, h, ["select count(*) from t"])
        if t.engine == "mysql", t.flushAs != nil, t.tls == "disabled" {
            // Full authentication without TLS: the server's key would be
            // unauthenticated, so the proxy refuses.
            #expect(out.contains("only over TLS"), "\(t.name): \(out)")
            return
        }
        #expect(lines(out).last == "2", "\(t.name): \(out)")
        #expect(h.events.contains { $0.0 == "credential.db_login" }, "\(t.name): no login event")
    }

    @Test("Read-only: writes blocked, the server session is read-only", .serialized, arguments: Self.targets)
    func readOnly(_ t: Target) throws {
        let h = try harness(t, mode: .readOnly); defer { h.stop() }
        let check = t.engine == "postgres" ? "show default_transaction_read_only" : "select @@transaction_read_only"
        let out = try run(t, h, ["insert into t values (3)", check, "select count(*) from t"])
        #expect(out.contains("blocked by Bromure Guardrails"), "\(t.name): \(out)")
        let l = lines(out)
        #expect(l.contains(t.engine == "postgres" ? "on" : "1"), "\(t.name): \(out)")
        #expect(l.last == "2", "\(t.name): \(out)")
    }

    @Test("Block destructive: DELETE blocked, the session goes on", .serialized, arguments: Self.targets)
    func destructive(_ t: Target) throws {
        let h = try harness(t, mode: .destructive); defer { h.stop() }
        let out = try run(t, h, ["delete from t", "select count(*) from t"])
        #expect(out.contains("DELETE blocked by Bromure Guardrails"), "\(t.name): \(out)")
        #expect(lines(out).last == "2", "\(t.name): \(out)")
    }

    @Test("TLS required with the wrong pin refuses, sending no password", .serialized, arguments: Self.targets.filter { $0.tls == "required" })
    func wrongPin(_ t: Target) throws {
        var bad = t
        bad.pin = String(repeating: "00", count: 32)
        let h = try harness(bad, mode: .off); defer { h.stop() }
        let out = try run(bad, h, ["select 1"])
        #expect(out.contains("TLS to \(t.host) failed") || out.contains("certificate"), "\(t.name): \(out)")
    }
}
