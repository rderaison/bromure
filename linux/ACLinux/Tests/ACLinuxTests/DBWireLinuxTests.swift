import Foundation
import Glibc
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux
import SandboxEngine

/// The database proxy on the Linux host: the switch diverts a workspace's
/// brokered database ports to the MiTM, which hands a flow meant for the
/// configured server to DBWireProxy (MitmProxy+DBWire.swift). The protocol
/// itself is DBWireProxyTests' and DBWireLiveTests' (shared).
@Suite("Database proxy on the Linux host", .serialized)
struct DBWireLinuxTests {
    @Test("the switch diverts a workspace's database ports, for that workspace only, until cleared")
    func switchDivertsDatabasePorts() throws {
        let rig = FirewallRig()
        let rec = RecordingInterceptor()
        rig.fw.setInterception(.init(interceptor: rec, ports: [80, 443]))
        try rig.govern(nil)
        let db = TestFrames.ip("198.51.100.20")
        let syn = TestFrames.tcp(to: db, port: 5432, flags: 0x02)
        #expect(rig.fw.handle(syn, from: rig.a) == .pass, "no database credential: the native path")
        rig.fw.setProfileInterceptPorts([5432], for: UUID())
        #expect(rig.fw.handle(syn, from: rig.a) == .pass, "another workspace's ports aren't this one's")
        rig.fw.setProfileInterceptPorts([5432], for: rig.pid)
        #expect(rig.fw.handle(syn, from: rig.a) == .consumed)
        #expect(rec.diverted.withLockedValue { $0.count } == 1)
        // An opted-out VM keeps the native path (no interceptor for it).
        try rig.govern(nil, interceptDisabled: true)
        #expect(rig.fw.handle(syn, from: rig.a) == .pass)
        try rig.govern(nil)
        rig.fw.setProfileInterceptPorts([], for: rig.pid)
        #expect(rig.fw.handle(syn, from: rig.a) == .pass, "cleared")
    }

    @Test("the proxy's database routes follow the plan, reach the switch, and go with the workspace")
    func routesReachTheSwitchAndGo() async throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        let told = NIOLockedValueBox<[(UUID, Set<UInt16>)]>([])
        proxy.onWireDatabasePorts.withLockedValue { $0 = { pid, ports in told.withLockedValue { $0.append((pid, ports)) } } }
        var p = Profile(name: "db", tool: .claude, authMode: .token)
        p.httpDatabases = [HTTPDatabaseEndpoint(name: "prod", engine: .postgres, host: "DB.Example.test",
                                                username: "admin", secret: "the-real-one", port: 55432,
                                                database: "postgres", urlEnvVar: "DATABASE_URL")]
        let plan = Daemon.makeSessionTokenPlan(for: p, mitm: proxy)
        let route = try #require(plan.wireDatabaseRoutes.first)
        #expect(route.host == "db.example.test" && route.port == 55432 && route.fake.hasPrefix("brm-db-"))
        #expect(plan.wireDatabaseURLExports.first?.1.contains(route.fake) == true)
        #expect(plan.wireDatabaseURLExports.first?.1.contains("the-real-one") == false)
        _ = await Daemon.kubeconfig(for: p, plan: plan, live: false, mitm: proxy)
        #expect(proxy.wireDatabases(for: p.id).map(\.fake) == [route.fake])
        #expect(told.withLockedValue { $0.last.map { $0.0 == p.id && $0.1 == [55432] } } == true)
        // The real password is the swapper's, behind the fake (never in the plan's routes).
        #expect(proxy.swapper.entries(for: p.id).first { $0.fake == route.fake }?.real == "the-real-one")
        // Another port isn't the database proxy's: the flow goes on as before.
        let (guest, app) = try GuestEnd.pair()
        defer { close(guest); close(app) }
        #expect(!proxy.acceptWireDatabaseFlow(appFD: app, profileID: p.id, destIP: "192.0.2.10", destPort: 5433, identity: nil))
        proxy.clearWorkspacePolicies(p.id)
        #expect(proxy.wireDatabases(for: p.id).isEmpty)
        #expect(told.withLockedValue { $0.last.map { $0.0 == p.id && $0.1.isEmpty } } == true)
    }

    /// main's 84d1164db / e5b142a3b / 6d217bae1 on the Linux MiTM: a session
    /// registers with the proxy's route registry, and a profile edit that
    /// changes its credential (not a rename) cuts it.
    @Test("an edit that changes a database credential cuts the sessions open under it; a rename doesn't")
    func editCutsOpenSessions() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        let pid = UUID()
        defer { proxy.clearWorkspacePolicies(pid) }
        let route = WireDatabaseRoute(endpointID: UUID(), engine: .postgres, displayName: "prod",
                                      host: "db.example.test", port: 5432, username: "u",
                                      database: "app", fake: "brm-db-x")
        proxy.setWireDatabases([route], for: pid)
        let ctx = proxy.wireProxyContext(profileID: pid, identity: nil)
        let cuts = NIOLockedValueBox(0)
        let unregister = ctx.register(route, true) { cuts.withLockedValue { $0 += 1 } }
        #expect(proxy.wireRegistry.openSessions(for: pid) == 1)
        var renamed = route; renamed.displayName = "renamed"
        proxy.setWireDatabases([renamed], for: pid)
        #expect(cuts.withLockedValue { $0 } == 0, "a rename isn't a new credential")
        var tightened = renamed; tightened.mode = .readOnly
        proxy.setWireDatabases([tightened], for: pid)
        #expect(cuts.withLockedValue { $0 } == 1)
        #expect(proxy.wireRegistry.openSessions(for: pid) == 0)
        unregister()
        // A login on the default database that lands after the default moved
        // is cut at once.
        var moved = tightened; moved.database = "other"
        proxy.setWireDatabases([moved], for: pid)
        _ = ctx.register(tightened, true) { cuts.withLockedValue { $0 += 1 } }
        #expect(cuts.withLockedValue { $0 } == 2)
        #expect(proxy.wireRegistry.openSessions(for: pid) == 0)
    }

    @Test("an e2e proxy dials only its test upstream for a database, and refuses without one")
    func e2eNeverDialsARealDatabase() throws {
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        proxy.refusesRealUpstreams = true
        let route = WireDatabaseRoute(endpointID: UUID(), engine: .postgres, displayName: "x",
                                      host: "db.example.test", port: 5432, username: "u", fake: "brm-db-x")
        #expect(throws: WireError.self) { try proxy.dialWireUpstream(route, profileID: UUID(), identity: nil) }
    }

    /// A guest's psql, through the Linux MiTM's database branch, to the live
    /// Postgres of DBWireLiveTests: the route matched by the name the
    /// guest's DNS gave the address, the real password from the swapper,
    /// TLS both ways (the guest's to a Bromure-CA leaf; the upstream's
    /// pinned), the statement in the workspace's trace.
    @Test("a guest's psql reaches the configured server through the MiTM's database branch",
          .enabled(if: ProcessInfo.processInfo.environment["BROMURE_DBWIRE_LIVE"] != nil))
    func psqlThroughTheMitm() async throws {
        let live = DBWireLiveTests.dir
        let dir = try shortTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        // The test server stands in for the configured host (an e2e proxy's
        // route): nothing real is dialed.
        proxy.routeAllTo = ("127.0.0.1", 55432)
        let guestIP = "192.0.2.10"
        proxy.snoopedHostnames.withLockedValue { $0 = { ip in ip == guestIP ? ["db.example.test"] : [] } }
        var p = Profile(name: "db", tool: .claude, authMode: .token)
        p.httpDatabases = [HTTPDatabaseEndpoint(name: "prod", engine: .postgres, host: "db.example.test",
                                                username: "admin", secret: "realpass-123", guardrail: .destructive,
                                                port: 55432, database: "postgres")]
        let plan = Daemon.makeSessionTokenPlan(for: p, mitm: proxy)
        let fake = try #require(plan.wireDatabaseRoutes.first?.fake)
        _ = await Daemon.kubeconfig(for: p, plan: plan, live: false, mitm: proxy)
        var g = GuardrailsConfig(kubernetes: .off, kubeHosts: [])
        g.pinnedCertificates = ["db.example.test": [try DBWireLiveTests.fingerprint(live + "/pgdata/server.crt")]]
        proxy.setGuardrailsConfig(g, for: p.id)
        defer { proxy.clearWorkspacePolicies(p.id) }

        // The guest's connection, as the switch hands it over.
        let lfd = tcpSocket()
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(lfd, 4)
        var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(lfd, $0, &len) } }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        defer { fdShutdownBoth(lfd); fdClose(lfd) }
        let pid = p.id
        Thread.detachNewThread {
            while true {
                let fd = accept(lfd, nil, nil)
                if fd < 0 { return }
                _ = proxy.acceptWireDatabaseFlow(appFD: fd, profileID: pid, destIP: guestIP, destPort: 55432, identity: nil)
            }
        }
        func psql(_ sql: String) throws -> (Int32, String) {
            try DBWireLiveTests.run(live + "/pgc/bin/psql",
                ["host=127.0.0.1 port=\(port) user=whoever dbname=postgres sslmode=require",
                 "-X", "-A", "-t", "-c", sql],
                env: ["PGPASSWORD": fake, "PGCONNECT_TIMEOUT": "10"])
        }
        var (rc, out) = try psql("select count(*) from t")
        #expect(rc == 0, "\(out)")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "2", "\(out)")
        (_, out) = try psql("select ssl from pg_stat_ssl where pid = pg_backend_pid()")
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "t", "upstream TLS: \(out)")
        (_, out) = try psql("delete from t")
        #expect(out.contains("DELETE blocked by Bromure Guardrails"), "\(out)")
        (rc, out) = try DBWireLiveTests.run(live + "/pgc/bin/psql",
            ["host=127.0.0.1 port=\(port) user=whoever dbname=postgres sslmode=require", "-X", "-A", "-t", "-c", "select 1"],
            env: ["PGPASSWORD": "realpass-123", "PGCONNECT_TIMEOUT": "10"])
        #expect(rc != 0, "the real password isn't the guest's to use: \(out)")
    }
}
