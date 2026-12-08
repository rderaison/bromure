import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// The real password itself (cleartext, or RSA-encrypted to a key the server
/// sends) goes only over verified TLS or to a server on this machine. On a
/// plaintext leg elsewhere (TLS Off, or If available with TLS stripped on
/// the path) whoever answers can ask for it or hand over their own key.
/// Each test plays the server on a socket pair and records what reaches it.
@Suite("Database wire proxy: the password itself never goes to an unauthenticated server", .serialized)
struct DBWirePasswordRevealTests {
    static let fake = "brm-db-revealtestfakepassword"
    static let real = "the-real-password-123"
    /// A throwaway RSA key's public half (the server's, in MySQL's full auth).
    static let pem = """
        -----BEGIN PUBLIC KEY-----
        MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAwU3ncFjkisyvjMjf67V0
        c7RcIEGV1cVdfIIQdoFwusVV89HA7nxYC8jxp4d1nUl3bQ6knf7xgL19by+6gpt1
        ZfpqFzRcWCUWPBfTMIa0lcNGtTTtaP8PtM9sKc8EGqYRjRQXjUJX83OrdztRwciS
        gDo+I5wtvISHLx/X4la+ZSX0tGEnbz4aBIBI7R1ZT3FOsxLnC5SUOCJwR0/JjgWf
        9ngtpUoAy3Csr40f4YeKI9p4ll77T3Z8IjdrGBpOlRp7gwbmc75LL1sbjLHzKTj0
        kDvl+YnFBLSbHRfXE1aAa+NasIPiNNBEl8iFMcCtmBqgTym6alLsI9Gy82qfsAoq
        hQIDAQAB
        -----END PUBLIC KEY-----

        """

    /// What the fake server received after the client's handshake, in order;
    /// `closed` once the proxy hung up.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Data] = []
        private var done = false
        func add(_ d: Data) { lock.lock(); items.append(d); lock.unlock() }
        func close() { lock.lock(); done = true; lock.unlock() }
        var received: [Data] { lock.lock(); defer { lock.unlock() }; return items }
        func waitReceived() -> Bool {
            for _ in 0..<500 {
                if !received.isEmpty { return true }
                usleep(10_000)
            }
            return false
        }
        func waitClosed() -> Bool {
            for _ in 0..<500 {
                lock.lock(); let d = done; lock.unlock()
                if d { return true }
                usleep(10_000)
            }
            return false
        }
    }

    static func pair() -> (Int32, Int32) {
        var sv: [Int32] = [0, 0]
        #if os(Linux)
        _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &sv)
        #else
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
        #endif
        return (sv[0], sv[1])
    }

    static func end(_ fd: Int32) -> WireEnd { WireEnd(client: PlaintextClientStream(fd: fd), fd: fd) }

    /// A harness whose upstream is `server`, run on its own thread over a
    /// socket pair.
    static func harness(engine: WireDatabaseRoute.Engine, host: String, tls: HTTPDatabaseEndpoint.WireTLS,
                        server: @escaping @Sendable (Int32) -> Void) throws -> DBWireLiveTests.Harness {
        let route = WireDatabaseRoute(endpointID: UUID(), engine: engine, displayName: "test db",
                                      host: host, port: engine == .mysql ? 3306 : 5432, username: "app",
                                      database: "appdb", fake: fake, tls: tls, mode: .off)
        return try DBWireLiveTests.Harness(routes: [route], secrets: [fake: real], pins: [], dial: { _ in
            let (a, b) = pair()
            Thread.detachNewThread { server(b); fdClose(b) }
            return a
        })
    }

    static func connectGuest(_ h: DBWireLiveTests.Harness) throws -> Int32 {
        try UpstreamPinning.connect([.v4(0x7f00_0001)], port: h.port)
    }

    // MARK: MySQL

    enum FirstReply { case fullAuth, unsolicitedKey }

    /// A caching_sha2 server without TLS that asks for full authentication
    /// (or sends its key unasked), then OKs whatever comes.
    static func mysqlServer(_ log: Log, first: FirstReply) -> @Sendable (Int32) -> Void {
        { fd in
            defer { log.close() }
            let e = end(fd), r = WireReader(e)
            let greet = MySQLWire.Greeting(serverVersion: "8.4.0", connectionID: 7,
                                           scramble: Data((0..<20).map { UInt8(65 + $0) }),
                                           capabilities: MySQLWire.required | MySQLWire.pluginAuthLenenc,
                                           charset: 45, status: 2, authPlugin: "caching_sha2_password")
            do {
                try e.write(MySQLWire.encode(greet.encode(), seq: 0))
                var p = try MySQLWire.readPacket(r)   // the handshake response
                switch first {
                case .fullAuth: try e.write(MySQLWire.encode(Data([0x01, 0x04]), seq: p.seq &+ 1))
                case .unsolicitedKey: try e.write(MySQLWire.encode(Data([0x01]) + Data(pem.utf8), seq: p.seq &+ 1))
                }
                while true {
                    p = try MySQLWire.readPacket(r)
                    log.add(p.payload)
                    if p.payload == Data([0x02]) {
                        try e.write(MySQLWire.encode(Data([0x01]) + Data(pem.utf8), seq: p.seq &+ 1))
                    } else {
                        try e.write(MySQLWire.encode(MySQLWire.ok(), seq: p.seq &+ 1))
                    }
                }
            } catch {}
        }
    }

    /// Sign in as a MySQL guest holding the fake; the proxy's last reply.
    static func mysqlGuest(_ h: DBWireLiveTests.Harness) throws -> Data {
        let fd = try connectGuest(h)
        defer { fdClose(fd) }
        let e = end(fd), r = WireReader(e)
        let greet = try MySQLWire.Greeting.parse(MySQLWire.readPacket(r).payload)
        let hello = MySQLWire.HandshakeResponse(
            capabilities: MySQLWire.required | MySQLWire.pluginAuthLenenc, maxPacket: 1 << 24, charset: 45,
            user: "whoever", authResponse: MySQLWire.cachingSHA2(fake, scramble: greet.scramble),
            database: nil, authPlugin: "caching_sha2_password", attributes: nil)
        try e.write(MySQLWire.encode(hello.encode(), seq: 1))
        while true {
            let p = try MySQLWire.readPacket(r)
            if p.payload == Data([0x01, 0x03]) { continue }
            return p.payload
        }
    }

    @Test("MySQL full authentication over plaintext to a remote server: refused before any key is asked for",
          arguments: [HTTPDatabaseEndpoint.WireTLS.preferred, .disabled])
    func mysqlFullAuthRemote(tls: HTTPDatabaseEndpoint.WireTLS) throws {
        let log = Log()
        let h = try Self.harness(engine: .mysql, host: "db.example.com", tls: tls,
                                 server: Self.mysqlServer(log, first: .fullAuth))
        defer { h.stop() }
        let reply = try Self.mysqlGuest(h)
        #expect(reply.first == 0xFF)
        #expect(MySQLWire.errMessage(reply).contains("only over TLS"), "\(MySQLWire.errMessage(reply))")
        #expect(log.waitClosed())
        #expect(log.received.isEmpty, "the server got \(log.received)")
    }

    @Test("MySQL: a public key a remote server sends over plaintext unasked is not used")
    func mysqlUnsolicitedKey() throws {
        let log = Log()
        let h = try Self.harness(engine: .mysql, host: "10.1.2.3", tls: .preferred,
                                 server: Self.mysqlServer(log, first: .unsolicitedKey))
        defer { h.stop() }
        let reply = try Self.mysqlGuest(h)
        #expect(reply.first == 0xFF)
        #expect(log.waitClosed())
        #expect(log.received.isEmpty, "the server got \(log.received)")
    }

    @Test("MySQL full authentication to a server on this machine still goes RSA-encrypted")
    func mysqlFullAuthLoopback() throws {
        let log = Log()
        let h = try Self.harness(engine: .mysql, host: "127.0.0.1", tls: .disabled,
                                 server: Self.mysqlServer(log, first: .fullAuth))
        defer { h.stop() }
        let reply = try Self.mysqlGuest(h)
        #expect(reply.first == 0x00, "\(MySQLWire.errMessage(reply))")
        let got = log.received
        #expect(got.first == Data([0x02]))
        #expect(got.count == 2 && got.last?.count == 256)   // RSA-2048 ciphertext
        #expect(!got.contains { $0.range(of: Data(Self.real.utf8)) != nil })
    }

    // MARK: Postgres

    /// A Postgres server that declines TLS and asks for the cleartext password.
    static func pgServer(_ log: Log, tls: HTTPDatabaseEndpoint.WireTLS) -> @Sendable (Int32) -> Void {
        { fd in
            defer { log.close() }
            let e = end(fd), r = WireReader(e)
            do {
                if tls != .disabled {
                    _ = try r.exact(8)   // SSLRequest
                    try e.write(Data([UInt8(ascii: "N")]))
                }
                let len = Int(try r.exact(4).be32(at: 0))
                _ = try r.exact(len - 4)   // startup
                try e.write(PGWire.authCleartext().encoded)
                while true {
                    let m = try PGWire.readMessage(r)
                    log.add(Data([m.type]) + m.body)
                    try e.write(PGWire.authOK().encoded)
                }
            } catch {}
        }
    }

    /// Sign in as a Postgres guest holding the fake; the first reply after
    /// the password.
    static func pgGuest(_ h: DBWireLiveTests.Harness) throws -> PGWire.Message {
        let fd = try connectGuest(h)
        defer { fdClose(fd) }
        let e = end(fd), r = WireReader(e)
        try e.write(PGWire.encodeStartup(params: [("user", "whoever"), ("database", "appdb")]))
        let ask = try PGWire.readMessage(r)
        #expect(ask == PGWire.authCleartext())
        var body = Data(fake.utf8); body.append(0)
        try e.write(PGWire.Message(type: UInt8(ascii: "p"), body: body).encoded)
        return try PGWire.readMessage(r)
    }

    @Test("Postgres: a remote server asking for the cleartext password over plaintext gets nothing",
          arguments: [HTTPDatabaseEndpoint.WireTLS.preferred, .disabled])
    func pgCleartextRemote(tls: HTTPDatabaseEndpoint.WireTLS) throws {
        let log = Log()
        let h = try Self.harness(engine: .postgres, host: "db.example.com", tls: tls,
                                 server: Self.pgServer(log, tls: tls))
        defer { h.stop() }
        let reply = try Self.pgGuest(h)
        #expect(reply.type == UInt8(ascii: "E"))
        #expect(String(decoding: reply.body, as: UTF8.self).contains("only over TLS"))
        #expect(log.waitClosed())
        #expect(log.received.isEmpty, "the server got \(log.received)")
    }

    @Test("Postgres: a server on this machine may still ask for the cleartext password")
    func pgCleartextLoopback() throws {
        let log = Log()
        let h = try Self.harness(engine: .postgres, host: "localhost", tls: .disabled,
                                 server: Self.pgServer(log, tls: .disabled))
        defer { h.stop() }
        _ = try Self.pgGuest(h)
        #expect(log.waitReceived())
        var expected = Data([UInt8(ascii: "p")]) + Data(Self.real.utf8); expected.append(0)
        #expect(log.received.first == expected)
    }

    // MARK: The rule

    @Test("Which hosts may get the password itself without TLS")
    func rule() {
        for h in ["localhost", "LOCALHOST", "127.0.0.1", "127.9.8.7", "::1", "[::1]", "::ffff:127.0.0.1"] {
            #expect(DBWireProxy.mayRevealPassword(host: h, tls: false), "\(h)")
        }
        for h in ["db.example.com", "10.0.0.5", "128.0.0.1", "::2", "localhost.evil.com", "0.0.0.0", ""] {
            #expect(!DBWireProxy.mayRevealPassword(host: h, tls: false), "\(h)")
            #expect(DBWireProxy.mayRevealPassword(host: h, tls: true), "\(h)")
        }
    }
}
