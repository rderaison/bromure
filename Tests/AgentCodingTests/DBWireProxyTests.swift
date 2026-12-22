import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

@Suite("Database wire proxy: SQL classification")
struct SQLClassifierTests {
    private func kind(_ sql: String, _ d: SQLClassifier.Dialect = .postgres) -> GuardrailsConfig.AWSKind {
        SQLClassifier.classify(sql, dialect: d).kind
    }

    @Test("Reads, writes and destructive statements")
    func basics() {
        #expect(kind("SELECT * FROM users WHERE id = 1") == .read)
        #expect(kind("  /* hi */ -- c\n select 1") == .read)
        #expect(kind("SHOW search_path") == .read)
        #expect(kind("BEGIN; SELECT 1; COMMIT") == .read)
        #expect(kind("SET search_path TO app") == .read)
        #expect(kind("INSERT INTO t VALUES (1)") == .otherWrite)
        #expect(kind("UPDATE t SET a = 1") == .otherWrite)
        #expect(kind("CREATE TABLE x (id int)") == .otherWrite)
        #expect(kind("DELETE FROM t") == .destructive)
        #expect(kind("drop table t") == .destructive)
        #expect(kind("TRUNCATE t") == .destructive)
        #expect(kind("ALTER TABLE t DROP COLUMN a") == .destructive)
        #expect(kind("ALTER TABLE t ADD COLUMN a int") == .otherWrite)
        #expect(kind("VACUUM") == .otherWrite)
        #expect(kind("EXECUTE stmt") == .otherWrite)
    }

    @Test("Writes hidden inside reads are found")
    func hidden() {
        #expect(kind("WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d") == .destructive)
        #expect(kind("EXPLAIN ANALYZE UPDATE t SET a = 1") == .otherWrite)
        #expect(kind("SELECT * INTO backup FROM t") == .otherWrite)
        #expect(kind("SELECT * FROM t FOR UPDATE") == .otherWrite)
        #expect(kind("SELECT 1; DROP TABLE t") == .destructive)
        #expect(kind("PREPARE p AS DELETE FROM t") == .destructive)
    }

    @Test("Keywords in literals, identifiers and comments don't count")
    func literals() {
        #expect(kind("SELECT 'DROP TABLE t; DELETE' AS s") == .read)
        #expect(kind("SELECT \"delete\" FROM t") == .read)
        #expect(kind("SELECT 1 -- DROP TABLE t") == .read)
        #expect(kind("SELECT $$ DELETE FROM t $$") == .read)
        #expect(kind("SELECT $tag$ ; DROP TABLE t; $tag$") == .read)
        #expect(kind("SELECT E'it\\'s; DROP TABLE t'") == .read)
        #expect(kind("SELECT `delete` FROM t", .mysql) == .read)
        #expect(kind("SELECT 'it\\'s' AS s", .mysql) == .read)
        #expect(kind("SELECT 1 # DROP TABLE t", .mysql) == .read)
    }

    @Test("MySQL: under ANSI_QUOTES a name in double quotes takes no backslash, so what follows it counts")
    func ansiQuotes() {
        let v = SQLClassifier.classify(#"SELECT "\", 'it\'s'; DROP TABLE t; -- ""#, dialect: .mysql)
        #expect(v.kind == .destructive)
        // The same text is judged by its worse reading only: an ordinary string stays a read.
        #expect(SQLClassifier.classify(#"SELECT "a \" b", 'it\'s'"#, dialect: .mysql).kind == .read)
    }

    @Test("A backslash before a quote is read both ways: escape modes are session state")
    func backslashModes() {
        // NO_BACKSLASH_ESCAPES (MySQL) / standard_conforming_strings = off
        // (Postgres) end the string elsewhere: the worse reading decides.
        let smuggle = "SELECT 'a\\'; SET SESSION TRANSACTION READ WRITE; DROP TABLE t; --'"
        let v = SQLClassifier.classify(smuggle, dialect: .mysql)
        #expect(v.kind == .destructive && v.unlocksReadOnly)
        #expect(kind("SELECT 'a\\'; DROP TABLE t; --'", .postgres) == .destructive)
        #expect(kind("SELECT 'a\\'; DROP TABLE t; -- '", .mysql) == .destructive)
    }

    @Test("MySQL's -- needs a space to be a comment")
    func mysqlDashDash() {
        #expect(kind("SELECT 1 --x; DROP TABLE t", .mysql) == .destructive)
        #expect(kind("SELECT 1--1; DELETE FROM t", .mysql) == .destructive)
        #expect(kind("SELECT 1 -- x; DROP TABLE t", .mysql) == .read)
        #expect(kind("SELECT 1 --x; DROP TABLE t", .postgres) == .read)
    }

    @Test("MySQL executable comments are code")
    func mysqlExecutableComments() {
        #expect(kind("SELECT 1 /*! ; DROP TABLE t */", .mysql) == .destructive)
        #expect(kind("SELECT 1 /*!50000 ; DELETE FROM t */", .mysql) == .destructive)
        #expect(kind("SELECT /*+ MAX_EXECUTION_TIME(1000) */ * FROM t", .mysql) == .read)
        #expect(kind("SELECT 1 /*M!100100 ; DROP TABLE t */", .mysql) == .destructive)
    }

    /// Finding (CWE-863): `SET @q = 'DROP TABLE t'; PREPARE p FROM @q;
    /// EXECUTE p` ran a DROP under Block destructive — the SQL was data to
    /// the classifier. Code inside code is classified; code it can't see is
    /// refused in Block destructive.
    @Test("Dynamic SQL and code bodies are judged by what they run")
    func dynamicSQL() {
        func v(_ s: String, _ d: SQLClassifier.Dialect) -> SQLClassifier.Verdict { SQLClassifier.classify(s, dialect: d) }
        func blocked(_ s: String, _ d: SQLClassifier.Dialect) -> Bool {
            SQLClassifier.blockReason(v(s, d), mode: .destructive, label: "DB") != nil
        }
        // The finding, as one query and statement by statement.
        #expect(blocked("SET @q = 'DROP TABLE t'; PREPARE p FROM @q; EXECUTE p", .mysql))
        #expect(blocked("PREPARE p FROM @q", .mysql))
        #expect(v("PREPARE p FROM @q", .mysql).kind != .read)
        // A literal source is read as SQL.
        #expect(v("PREPARE p FROM 'DROP TABLE t'", .mysql).kind == .destructive)
        #expect(!blocked("PREPARE p FROM 'SELECT * FROM t WHERE id = ?'", .mysql))
        #expect(v("PREPARE p FROM 'SELECT * FROM t WHERE id = ?'", .mysql).kind == .read)
        // MariaDB's EXECUTE IMMEDIATE.
        #expect(v("EXECUTE IMMEDIATE 'TRUNCATE t'", .mysql).kind == .destructive)
        #expect(blocked("EXECUTE IMMEDIATE @q", .mysql))
        // Stored procedures can't be seen into.
        #expect(blocked("CALL purge_everything()", .mysql))
        #expect(blocked("CALL cleanup()", .postgres))
        // Postgres DO blocks and routine bodies are code.
        #expect(v("DO $$BEGIN DROP TABLE t; END$$", .postgres).kind == .destructive)
        #expect(v("DO $$BEGIN EXECUTE 'DELETE FROM t'; END$$", .postgres).kind == .destructive)
        #expect(blocked("DO $$BEGIN EXECUTE format('DROP TABLE %I', 't'); END$$", .postgres))
        #expect(v("CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $f$BEGIN DELETE FROM t; END$f$",
                  .postgres).kind == .destructive)
        #expect(!blocked("CREATE FUNCTION f() RETURNS int LANGUAGE sql AS $$SELECT 1$$", .postgres))
        #expect(!blocked("DO $$BEGIN INSERT INTO t VALUES (1); END$$", .postgres))
        // A top-level EXECUTE runs a statement judged when it was prepared.
        #expect(!blocked("EXECUTE p", .postgres))
        #expect(!blocked("PREPARE p AS SELECT 1; EXECUTE p", .postgres))
        #expect(blocked("PREPARE p AS DELETE FROM t", .postgres))
        // Inside a CREATE EVENT / TRIGGER body, sharing the CREATE's first
        // statement (MariaDB's one-statement form too).
        #expect(blocked("CREATE EVENT e ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 1 SECOND DO BEGIN "
                        + "PREPARE p FROM 'DROP TABLE t'; EXECUTE p; END", .mysql))
        #expect(blocked("CREATE EVENT e ON SCHEDULE AT CURRENT_TIMESTAMP + INTERVAL 1 SECOND DO "
                        + "EXECUTE IMMEDIATE 'DROP TABLE t'", .mysql))
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW BEGIN PREPARE p FROM @q; END", .mysql))
        #expect(blocked("CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO CALL purge()", .mysql))
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW CALL purge()", .mysql))
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW FOLLOWS h CALL purge()", .mysql))
        #expect(blocked("DECLARE CONTINUE HANDLER FOR SQLEXCEPTION CALL p()", .mysql))
        #expect(!blocked("UPDATE call SET a = 1", .mysql))
        #expect(!blocked("SELECT call FROM t", .mysql))
        #expect(!blocked("CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO INSERT INTO log VALUES (1)", .mysql))
        // Charset introducers and adjacent literals are the same literal.
        #expect(v("PREPARE p FROM _utf8mb4'DROP TABLE t'", .mysql).kind == .destructive)
        #expect(v("PREPARE p FROM N'select 1'", .mysql).kind == .read)
        #expect(v("PREPARE p FROM 'SEL' 'ECT 1'", .mysql).kind == .read)
        // CALL is a call unless it is plainly a name (a variable, a table, a column).
        #expect(v("SET @call = 1", .mysql).kind == .read)
        #expect(!blocked("INSERT INTO call VALUES (1)", .mysql))
        // A parameter's DEFAULT isn't the routine body.
        #expect(!blocked("CREATE FUNCTION f(a text DEFAULT 'DROP TABLE t') RETURNS text LANGUAGE sql AS $$SELECT a$$",
                         .postgres))
        // MySQL PREPARE is non-reserved: a column named prepare is read,
        // in every mode. Only where a statement starts is it dynamic SQL.
        for mode in GuardrailsPolicy.Mode.allCases {
            #expect(SQLClassifier.blockReason(v("SELECT prepare FROM t", .mysql), mode: mode, label: "DB") == nil,
                    "\(mode)")
            #expect(SQLClassifier.blockReason(v("SELECT a, prepare FROM t WHERE prepare > 1", .mysql),
                                              mode: mode, label: "DB") == nil, "\(mode)")
        }
        #expect(blocked("BEGIN NOT ATOMIC IF x THEN PREPARE p FROM @q; END IF; END", .mysql))
        // MariaDB compound statements outside a program: BEGIN NOT ATOMIC.
        #expect(blocked("BEGIN NOT ATOMIC PREPARE p FROM @q; EXECUTE p; END", .mysql))
        #expect(blocked("BEGIN NOT ATOMIC EXECUTE IMMEDIATE @q; END", .mysql))
        #expect(blocked("SELECT 1; BEGIN NOT ATOMIC PREPARE p FROM @q; END", .mysql))
        #expect(blocked("CREATE PROCEDURE p() PREPARE s FROM @q", .mysql))
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW PREPARE s FROM @q", .mysql))
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW FOLLOWS h PREPARE s FROM @q", .mysql))
        #expect(blocked("DECLARE CONTINUE HANDLER FOR SQLEXCEPTION PREPARE s FROM @q", .mysql))
        #expect(blocked("ALTER EVENT e DO EXECUTE IMMEDIATE @q", .mysql))
        // PL/pgSQL EXECUTE likewise: dynamic only where it runs a string.
        #expect(!blocked("DO $$BEGIN PERFORM t.execute FROM t; END$$", .postgres))
        #expect(blocked("CREATE FUNCTION f() RETURNS SETOF t LANGUAGE plpgsql AS $$BEGIN RETURN QUERY EXECUTE q; END$$",
                        .postgres))
        #expect(blocked("DO $$DECLARE r record; BEGIN FOR r IN EXECUTE q LOOP NULL; END LOOP; END$$", .postgres))
        #expect(blocked("DO $$DECLARE c refcursor; BEGIN OPEN c FOR EXECUTE q; END$$", .postgres))
        // Postgres: `call` is a non-reserved word — a column may be named
        // that. It is a procedure call only where a statement starts.
        #expect(!blocked("CREATE TABLE t (call integer)", .postgres))
        #expect(!blocked("SELECT t.call FROM t", .postgres))
        #expect(v("SELECT t.call FROM t", .postgres).kind == .read)
        #expect(SQLClassifier.blockReason(v("SELECT call FROM t", .postgres), mode: .readOnly, label: "DB") == nil)
        #expect(blocked("CALL cleanup()", .postgres))
        #expect(blocked("DO $$BEGIN CALL p(); END$$", .postgres))
        #expect(blocked("DO $$BEGIN IF x THEN CALL p(); ELSE CALL q(); END IF; END$$", .postgres))
        #expect(blocked("DO $$BEGIN LOOP CALL p(); END LOOP; END$$", .postgres))
        #expect(blocked("DO $$BEGIN PERFORM 1; CALL p(); END$$", .postgres))
        #expect(blocked("CREATE PROCEDURE r() LANGUAGE sql BEGIN ATOMIC CALL p(); END", .postgres))
        // MySQL: reserved there, so still failing closed outside name positions.
        #expect(blocked("CREATE TRIGGER g AFTER INSERT ON t FOR EACH ROW CALL purge()", .mysql))
        // Not in read-only either, nor without asking.
        for mode in [GuardrailsPolicy.Mode.readOnly, .promptOnWrite] {
            #expect(SQLClassifier.blockReason(v("PREPARE p FROM @q", .mysql), mode: mode, label: "DB") != nil)
        }
        #expect(SQLClassifier.blockReason(v("PREPARE p FROM @q", .mysql), mode: .off, label: "DB") == nil)
    }

    @Test("COPY reads to the client and writes otherwise")
    func copy() {
        #expect(kind("COPY t TO STDOUT") == .read)
        #expect(kind("COPY (SELECT a FROM t) TO STDOUT WITH CSV") == .read)
        #expect(kind("COPY t FROM STDIN") == .otherWrite)
        #expect(kind("COPY t TO '/tmp/x'") == .otherWrite)
        #expect(kind("COPY (DELETE FROM t RETURNING *) TO STDOUT") == .destructive)
    }

    @Test("Leaving read-only is spotted, whatever the spelling")
    func unlocks() {
        func u(_ s: String, _ d: SQLClassifier.Dialect = .postgres) -> Bool {
            SQLClassifier.classify(s, dialect: d).unlocksReadOnly
        }
        #expect(u("SET default_transaction_read_only = off"))
        #expect(u("SET SESSION CHARACTERISTICS AS TRANSACTION READ WRITE"))
        #expect(u("BEGIN READ WRITE"))
        #expect(u("START TRANSACTION ISOLATION LEVEL SERIALIZABLE, READ WRITE"))
        #expect(u("SELECT set_config('default_transaction_read_only', 'off', false)"))
        #expect(u("SET SESSION TRANSACTION READ WRITE", .mysql))
        #expect(u("SET @@SESSION.transaction_read_only = 0", .mysql))
        #expect(u("SET tx_read_only = 0", .mysql))
        #expect(!u("SELECT 'read write'"))   // a literal of other words isn't a setting
        #expect(!u("BEGIN"))
        #expect(!u("SET search_path TO app"))
        #expect(!u("SHOW default_transaction_read_only"))
        #expect(!u("SELECT current_setting('transaction_read_only')"))
        #expect(!u("SELECT @@transaction_read_only", .mysql))
    }

    @Test("What the server reads as code is judged, however it's hidden")
    func hiddenCode() {
        // A CR ends a -- comment in Postgres.
        #expect(kind("SELECT 1 -- x\rDELETE FROM t", .postgres) != .read)
        #expect(kind("SELECT 1; -- x\r\n SELECT 2", .postgres) == .read)
        // A versioned comment is code to one server and a comment to another.
        #expect(kind("SELECT 1 /*!99999 ' */ ; DROP TABLE t -- '", .mysql) == .destructive)
        #expect(kind("/*!40101 SET NAMES utf8 */; SELECT /*!40001 SQL_NO_CACHE */ * FROM t", .mysql) == .read)
        func u(_ s: String, _ d: SQLClassifier.Dialect = .postgres) -> Bool {
            SQLClassifier.classify(s, dialect: d).unlocksReadOnly
        }
        #expect(u("SET \"default_transaction_read_only\" = off"))
        #expect(u("SET U&\"default_transaction_read_onl\\0079\" = off"))
        #expect(u("SET `transaction_read_only` = 0", .mysql))
        #expect(u("SELECT set_config('transaction_' || 'read_only', 'off', false)"))
        #expect(u("SELECT set_config(E'transaction_read_onl\\x79', 'off', false)"))
        #expect(u("SELECT set_config($1, $2, false)"))
        #expect(u("SELECT \"set_config\"(name, 'off', false) FROM x"))
        #expect(!u("SELECT pg_catalog.set_config('search_path', '', false)"))
        #expect(!u("SELECT set_config('app.user', $1, true)"))
        #expect(!u("SELECT \"transaction_read_only\" FROM audit"))
    }

    @Test("Modes decide")
    func modes() {
        let read = SQLClassifier.classify("SELECT 1", dialect: .postgres)
        let write = SQLClassifier.classify("INSERT INTO t VALUES (1)", dialect: .postgres)
        let drop = SQLClassifier.classify("DROP TABLE t", dialect: .postgres)
        let unlock = SQLClassifier.classify("SET default_transaction_read_only = off", dialect: .postgres)
        #expect(SQLClassifier.blockReason(drop, mode: .off, label: "Postgres") == nil)
        #expect(SQLClassifier.blockReason(read, mode: .readOnly, label: "Postgres") == nil)
        #expect(SQLClassifier.blockReason(write, mode: .readOnly, label: "Postgres") != nil)
        #expect(SQLClassifier.blockReason(unlock, mode: .readOnly, label: "Postgres") != nil)
        #expect(SQLClassifier.blockReason(unlock, mode: .destructive, label: "Postgres") == nil)
        #expect(SQLClassifier.blockReason(write, mode: .destructive, label: "Postgres") == nil)
        #expect(SQLClassifier.blockReason(drop, mode: .destructive, label: "Postgres") != nil)
        #expect(SQLClassifier.blockReason(write, mode: .promptOnWrite, label: "Postgres") != nil)
    }
}

@Suite("Database wire proxy: protocol pieces")
struct DBWireProtocolTests {
    @Test("SCRAM-SHA-256 matches RFC 7677's example")
    func scramVector() throws {
        var c = SCRAMClient(password: "pencil", clientNonce: "rOprNGfwEbeRWgbNEkqO")
        #expect(c.clientFirst(user: "user") == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
        let final = try c.clientFinal(serverFirst:
            "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        #expect(final == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
        try c.verifyServerFinal("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")
        #expect(throws: WireError.self) { try c.verifyServerFinal("v=AAAA") }
    }

    @Test("SCRAM refuses a server nonce that doesn't extend ours, and absurd iteration counts")
    func scramGuards() {
        var c = SCRAMClient(password: "p", clientNonce: "abc")
        _ = c.clientFirst()
        #expect(throws: WireError.self) { try c.clientFinal(serverFirst: "r=xyz123,s=AAAA,i=4096") }
        #expect(throws: WireError.self) { try c.clientFinal(serverFirst: "r=abcdef,s=AAAA,i=999999999") }
    }

    @Test("Postgres md5 password")
    func md5() {
        // md5(md5("secret" + "bob") + salt) with salt 01 02 03 04.
        let v = PGWire.md5Password(user: "bob", password: "secret", salt: Data([1, 2, 3, 4]))
        #expect(v.hasPrefix("md5") && v.count == 35)
        #expect(v != PGWire.md5Password(user: "bob", password: "secret", salt: Data([1, 2, 3, 5])))
    }

    @Test("Postgres startup packets round-trip")
    func startup() throws {
        let enc = PGWire.encodeStartup(params: [("user", "a"), ("database", "b")])
        let parsed = try PGWire.parseStartupBody(enc.dropFirst(4))
        #expect(parsed == .startup(major: 3, minor: 0, params: [("user", "a"), ("database", "b")]))
        #expect(try PGWire.parseStartupBody(PGWire.encodeSSLRequest().dropFirst(4)) == .ssl)
        let cancel = PGWire.encodeCancel(pid: 42, key: Data([9, 9, 9, 9]))
        #expect(try PGWire.parseStartupBody(cancel.dropFirst(4)) == .cancel(pid: 42, key: Data([9, 9, 9, 9])))
    }

    @Test("A blocked Parse keeps its name and parameter types")
    func replaceParse() throws {
        var body = Data(); body.appendCString("s1"); body.appendCString("DELETE FROM t WHERE id = $1")
        body.appendBE16(1); body.appendBE32(23)
        let m = PGWire.Message(type: UInt8(ascii: "P"), body: body)
        let r = PGWire.replacingQuery(m, with: "SELECT 1")
        let q = try #require(PGWire.queryText(r))
        #expect(q.statement == "s1" && q.sql == "SELECT 1")
        #expect(r.body.suffix(6) == body.suffix(6))
    }

    @Test("The raising statement quotes the message safely")
    func raising() {
        let s = PGWire.raisingStatement("it's $bromure$ bad")
        #expect(s.contains("'its bromure bad'") || s.contains("'it''s bromure bad'"))
        #expect(s.components(separatedBy: "$bromure$").count == 3)
        let m = MySQLWire.raisingStatement("it's \\ bad")
        #expect(m.contains("'it''s  bad'"))
    }

    @Test("MySQL greeting and handshake response round-trip")
    func mysqlHandshake() throws {
        let g = MySQLWire.Greeting(serverVersion: "8.4.0", connectionID: 7, scramble: MySQLWire.makeScramble(),
                                   capabilities: MySQLWire.relayable | MySQLWire.ssl, charset: 255,
                                   status: 2, authPlugin: "caching_sha2_password")
        let back = try MySQLWire.Greeting.parse(g.encode())
        #expect(back.scramble == g.scramble && back.capabilities == g.capabilities)
        #expect(back.authPlugin == "caching_sha2_password" && back.serverVersion == "8.4.0")

        let r = MySQLWire.HandshakeResponse(
            capabilities: MySQLWire.relayable, maxPacket: 1 << 24, charset: 255, user: "app",
            authResponse: Data(repeating: 7, count: 32), database: "appdb",
            authPlugin: "caching_sha2_password", attributes: MySQLWire.lenencInt(0))
        let rb = try MySQLWire.HandshakeResponse.parse(r.encode())
        #expect(rb.user == "app" && rb.database == "appdb" && rb.authResponse == r.authResponse)
        #expect(rb.authPlugin == "caching_sha2_password")
        #expect(MySQLWire.HandshakeResponse.isSSLRequest(r.encodeSSLRequest()))
    }

    @Test("MySQL packets split at 16 MiB")
    func split() {
        let big = Data(repeating: 1, count: MySQLWire.maxPayload + 10)
        let enc = MySQLWire.encode(big, seq: 0)
        #expect(enc.count == big.count + 8)
        #expect(enc[3] == 0 && enc[MySQLWire.maxPayload + 4 + 3] == 1)
        // An exact multiple ends with an empty packet.
        let exact = MySQLWire.encode(Data(repeating: 1, count: MySQLWire.maxPayload), seq: 0)
        #expect(exact.count == MySQLWire.maxPayload + 8)
    }

    @Test("A route is matched by address, snooped name or resolution — on its port")
    func matching() {
        let a = WireDatabaseRoute(endpointID: UUID(), engine: .postgres, displayName: "a", host: "db.example.com",
                                  port: 5432, username: "u", fake: "f1")
        let b = WireDatabaseRoute(endpointID: UUID(), engine: .postgres, displayName: "b", host: "10.0.0.9",
                                  port: 5432, username: "u", fake: "f2")
        let none: (String, Int) -> [String] = { _, _ in [] }
        #expect(WireDatabaseRoute.matching([a, b], destIP: "10.0.0.9", destPort: 5432, snoopedNames: [], resolve: none) == [b])
        #expect(WireDatabaseRoute.matching([a, b], destIP: "1.2.3.4", destPort: 5432,
                                           snoopedNames: ["DB.example.com."], resolve: none) == [a])
        #expect(WireDatabaseRoute.matching([a, b], destIP: "1.2.3.4", destPort: 6543, snoopedNames: ["db.example.com"],
                                           resolve: none).isEmpty)
        #expect(WireDatabaseRoute.matching([a, b], destIP: "5.6.7.8", destPort: 5432, snoopedNames: [],
                                           resolve: { h, _ in h == "db.example.com" ? ["5.6.7.8"] : [] }) == [a])
    }

    @Test("Read-only drops startup settings that would undo it, in any spelling")
    func startupReadOnly() {
        #expect(DBWireProxy.touchesReadOnly("default_transaction_read_only", value: ""))
        #expect(DBWireProxy.touchesReadOnly("options", value: "-c DEFAULT_TRANSACTION_READ_ONLY=off"))
        #expect(DBWireProxy.touchesReadOnly("options", value: "--default-transaction-read-only=off"))
        #expect(!DBWireProxy.touchesReadOnly("options", value: "-c search_path=app"))
        #expect(!DBWireProxy.touchesReadOnly("application_name", value: ""))
    }

    @Test("Connection URL carries the fake, encoded")
    func url() {
        let r = WireDatabaseRoute(endpointID: UUID(), engine: .mysql, displayName: "x", host: "db.example.com",
                                  port: 3306, username: "a@b", database: "app", fake: "brm-db-xyz")
        #expect(r.connectionURL == "mysql://a%40b:brm-db-xyz@db.example.com:3306/app")
    }

    @Test("A wire credential's fake is scoped to host:port, exported, and routed")
    func plan() {
        var p = Profile(name: "t", tool: .claude, authMode: .token)
        p.httpDatabases = [HTTPDatabaseEndpoint(name: "prod", engine: .postgres, host: "DB.example.com", auth: .basic,
                                                username: "app", secret: "real-secret", envVars: ["PGPASSWORD"],
                                                guardrail: .readOnly, urlEnvVar: "DATABASE_URL")]
        let plan = p.makeTokenPlan(salt: Data(repeating: 1, count: 32), claudeSubscriptionAvailable: false)
        let route = try? #require(plan.wireDatabaseRoutes.first)
        #expect(route?.host == "db.example.com" && route?.port == 5432 && route?.mode == .readOnly)
        let entry = plan.tokenMap().entries.first { $0.real == "real-secret" }
        #expect(entry?.host == "db.example.com:5432")
        #expect(entry?.fake == route?.fake)
        #expect(plan.tokenMap().entries.filter { $0.real.contains("real-secret") }.count == 1)  // no Basic blob
        #expect(plan.httpDatabaseEnvExports.map(\.0) == ["PGPASSWORD"])
        #expect(plan.wireDatabaseURLExports.first?.1.hasPrefix("postgres://app:brm-db-") == true)
    }

    // Regression: every new Postgres / MySQL endpoint defaulted to
    // DATABASE_URL, both URLs were exported, and the later one won — code
    // meant for the first database reached the second.
    @Test("New wire endpoints get their own variables")
    func newWireNames() {
        let pg = HTTPDatabaseEndpoint.newWire(engine: .postgres, existing: [])
        #expect(pg.envVars == ["PGPASSWORD"] && pg.urlEnvVar == "DATABASE_URL")
        let my = HTTPDatabaseEndpoint.newWire(engine: .mysql, existing: [pg])
        #expect(my.envVars == ["MYSQL_PWD"] && my.urlEnvVar == "DATABASE_URL_2")
        let pg2 = HTTPDatabaseEndpoint.newWire(engine: .postgres, existing: [pg, my])
        #expect(pg2.envVars.isEmpty && pg2.urlEnvVar == "DATABASE_URL_3")
        #expect(HTTPDatabaseEndpoint.sharedNames(of: pg, in: [pg, my, pg2]).isEmpty)
        var clash = my; clash.urlEnvVar = "DATABASE_URL"
        #expect(HTTPDatabaseEndpoint.sharedNames(of: clash, in: [pg, clash]) == ["DATABASE_URL"])
    }

    @Test("Two endpoints on one variable: the first keeps it, exported once")
    func clashingExports() {
        var p = Profile(name: "t", tool: .claude, authMode: .token)
        p.httpDatabases = [
            HTTPDatabaseEndpoint(name: "a", engine: .postgres, host: "a.example.com", auth: .basic, username: "app",
                                 secret: "secret-a", envVars: ["PGPASSWORD"], urlEnvVar: "DATABASE_URL"),
            HTTPDatabaseEndpoint(name: "b", engine: .mysql, host: "b.example.com", auth: .basic, username: "app",
                                 secret: "secret-b", envVars: ["PGPASSWORD"], urlEnvVar: "DATABASE_URL"),
        ]
        let plan = p.makeTokenPlan(salt: Data(repeating: 1, count: 32), claudeSubscriptionAvailable: false)
        #expect(plan.wireDatabaseURLExports.map(\.0) == ["DATABASE_URL"])
        #expect(plan.wireDatabaseURLExports.first?.1.contains("@a.example.com:5432") == true)
        #expect(plan.httpDatabaseEnvExports.map(\.0) == ["PGPASSWORD"])
        #expect(plan.wireDatabaseRoutes.count == 2)
    }
}

/// Finding: the handshake deadline checked "still due" under the lock, then
/// cut the sockets after releasing it — a `disarm` in between let a live,
/// signed-in session be shut down. The check and the cut are now one step,
/// and `disarm` says whether the deadline got there first.
@Suite("Database wire proxy: handshake deadline")
struct DBWireDeadlineTests {
    /// A connected AF_UNIX stream pair.
    private func streamPair(_ sv: inout [Int32]) -> Int32 {
        #if os(Linux)
        socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &sv)
        #else
        socketpair(AF_UNIX, SOCK_STREAM, 0, &sv)
        #endif
    }

    @Test("once disarm reports the connection alive, the deadline never cuts it")
    func disarmWinsOrLoses() {
        var alive = 0, expired = 0
        for i in 0..<300 {
            var sv: [Int32] = [-1, -1]
            #expect(streamPair(&sv) == 0)
            fdNoSigPipe(sv[0])   // a send on a cut socket fails, not SIGPIPE
            let box = DBWireProxy.FDBox(sv[0])
            box.arm(0.0005)
            // Race the timer: disarm around when it fires.
            usleep(useconds_t(i % 3 == 0 ? 0 : 400 + (i % 7) * 50))
            let ok = box.disarm()
            usleep(5_000)   // well past the deadline
            var b: UInt8 = 7
            let sent = withUnsafePointer(to: &b) { fdSendNonBlocking(sv[0], $0, 1) }
            if ok {
                alive += 1
                #expect(sent == 1, "iteration \(i): disarmed alive, then cut")
            } else {
                expired += 1
                #expect(sent < 0, "iteration \(i): reported expired but still open")
            }
            box.close()
            close(sv[1])
        }
        #expect(alive + expired == 300)
    }

    @Test("a deadline nobody disarms cuts the connection")
    func expires() {
        var sv: [Int32] = [-1, -1]
        #expect(streamPair(&sv) == 0)
        let box = DBWireProxy.FDBox(sv[0])
        box.arm(0.01)
        usleep(100_000)
        var b: UInt8 = 0
        #expect(recv(sv[1], &b, 1, 0) == 0)   // the peer sees the shutdown
        #expect(!box.disarm())
        box.close()
        close(sv[1])
    }
}

/// Finding (CWE-863): existing database sessions kept their Guardrails after
/// a profile edit — the inspector judged by the route it signed in under.
@Suite("Database wire proxy: sessions follow credential edits")
struct WireSessionRegistryTests {
    final class Cuts: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func hit() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func route(_ id: UUID, mode: GuardrailsPolicy.Mode) -> WireDatabaseRoute {
        WireDatabaseRoute(endpointID: id, engine: .postgres, displayName: "db", host: "db.example.com",
                          port: 5432, username: "app", fake: "brm-db-x", mode: mode)
    }

    @Test("tightening or removing a credential cuts its open sessions; an unchanged one stays")
    func cutsOnChange() {
        let reg = WireSessionRegistry()
        let ws = UUID(), a = UUID(), b = UUID()
        reg.setRoutes([route(a, mode: .off), route(b, mode: .off)], for: ws)
        let cutA = Cuts(), cutB = Cuts()
        _ = reg.register(profileID: ws, route: route(a, mode: .off), cut: { cutA.hit() })
        _ = reg.register(profileID: ws, route: route(b, mode: .off), cut: { cutB.hit() })
        // An edit that changes nothing about them (another setting saved).
        reg.setRoutes([route(a, mode: .off), route(b, mode: .off)], for: ws)
        #expect(cutA.count == 0 && cutB.count == 0)
        // A goes Read-only: its session is cut, B's isn't.
        reg.setRoutes([route(a, mode: .readOnly), route(b, mode: .off)], for: ws)
        #expect(cutA.count == 1 && cutB.count == 0)
        // B is removed.
        reg.setRoutes([route(a, mode: .readOnly)], for: ws)
        #expect(cutB.count == 1)
        #expect(reg.openSessions(for: ws) == 0)
        // Teardown of the workspace cuts the rest.
        let cutC = Cuts()
        _ = reg.register(profileID: ws, route: route(a, mode: .readOnly), cut: { cutC.hit() })
        reg.setRoutes([], for: ws)
        #expect(cutC.count == 1)
    }

    /// Finding: renaming a credential cut its open sessions — the display
    /// name took part in the "did it change" comparison.
    @Test("renaming a credential (or its URL's default database) leaves its sessions open")
    func renameKeepsSessions() {
        let reg = WireSessionRegistry()
        let ws = UUID(), a = UUID()
        let original = route(a, mode: .readOnly)
        reg.setRoutes([original], for: ws)
        let cut = Cuts()
        _ = reg.register(profileID: ws, route: original, cut: { cut.hit() })
        var renamed = original
        renamed.displayName = "Production (read replica)"
        renamed.database = "reporting"
        reg.setRoutes([renamed], for: ws)
        #expect(cut.count == 0 && reg.openSessions(for: ws) == 1)
        // A session that signed in under the old name, registering after the
        // rename, is the same session too.
        let late = Cuts()
        _ = reg.register(profileID: ws, route: original, cut: { late.hit() })
        #expect(late.count == 0)
        // Anything the session depends on still cuts it.
        for change: (inout WireDatabaseRoute) -> Void in [
            { $0.mode = .off }, { $0.host = "other.example.com" }, { $0.port = 6543 },
            { $0.username = "admin" }, { $0.fake = "brm-db-new" }, { $0.tls = .disabled },
            { $0.requireApproval = true },
        ] {
            let r = Registry()
            r.reg.setRoutes([original], for: ws)
            let c = Cuts()
            _ = r.reg.register(profileID: ws, route: original, cut: { c.hit() })
            var changed = original; change(&changed)
            r.reg.setRoutes([changed], for: ws)
            #expect(c.count == 1)
        }
    }
    final class Registry { let reg = WireSessionRegistry() }

    /// Finding (CWE-362): a Postgres login that fell back on the default
    /// database, waiting on approval while the default was edited, signed in
    /// to the old database and registered as current.
    @Test("a login that used the old default database is cut; one that named its own isn't")
    func defaultDatabaseChangedMidLogin() {
        let reg = WireSessionRegistry()
        let ws = UUID(), a = UUID()
        var old = route(a, mode: .off); old.database = "app"
        var edited = old; edited.database = "app_v2"
        reg.setRoutes([edited], for: ws)          // the edit lands mid-login
        let fellBack = Cuts(), named = Cuts()
        _ = reg.register(profileID: ws, route: old, usesDefaultDatabase: true, cut: { fellBack.hit() })
        _ = reg.register(profileID: ws, route: old, usesDefaultDatabase: false, cut: { named.hit() })
        #expect(fellBack.count == 1)
        #expect(named.count == 0)
        // Open sessions aren't cut by the edit itself (they chose their
        // database at sign-in).
        let open = Cuts()
        let reg2 = WireSessionRegistry()
        reg2.setRoutes([old], for: ws)
        _ = reg2.register(profileID: ws, route: old, usesDefaultDatabase: true, cut: { open.hit() })
        reg2.setRoutes([edited], for: ws)
        #expect(open.count == 0)
    }

    @Test("a session that signed in under a route an edit has since replaced is cut at once")
    func staleAtRegistration() {
        let reg = WireSessionRegistry()
        let ws = UUID(), a = UUID()
        reg.setRoutes([route(a, mode: .destructive)], for: ws)
        let cut = Cuts()
        _ = reg.register(profileID: ws, route: route(a, mode: .off), cut: { cut.hit() })
        #expect(cut.count == 1)
        #expect(reg.openSessions(for: ws) == 0)
    }

    @Test("a closed session is forgotten, and another workspace's edit leaves it alone")
    func unregisterAndIsolation() {
        let reg = WireSessionRegistry()
        let ws = UUID(), other = UUID(), a = UUID()
        reg.setRoutes([route(a, mode: .off)], for: ws)
        reg.setRoutes([route(a, mode: .off)], for: other)
        let cut = Cuts()
        let done = reg.register(profileID: ws, route: route(a, mode: .off), cut: { cut.hit() })
        reg.setRoutes([], for: other)
        #expect(cut.count == 0 && reg.openSessions(for: ws) == 1)
        done()
        #expect(reg.openSessions(for: ws) == 0)
        reg.setRoutes([], for: ws)
        #expect(cut.count == 0)
    }

    // Regression: the trace title guessed SQL from the path's text, so an
    // HTTP request to `/*` read as a database statement. The record says.
    @Test("A trace record's title follows its protocol, not its path")
    func traceTitle() throws {
        func rec(_ path: String, wire: String? = nil) -> TraceRecord {
            TraceRecord(sessionID: UUID(), profileID: UUID(), host: "h.example.com", port: 5432, method: "GET",
                        path: path, statusCode: 200, requestBytes: 0, responseBytes: 0, latencyMs: 0,
                        swaps: [], leaks: [], bodyStored: false, wire: wire)
        }
        #expect(rec("/*").titleAddress == "https://h.example.com/*")
        #expect(rec("/x", wire: "").titleAddress == "https://h.example.com/x")   // as the web client reads it
        #expect(rec("/* app */ SELECT 1", wire: "postgres").titleAddress == "h.example.com:5432  /* app */ SELECT 1")
        let back = try JSONDecoder().decode(TraceRecord.self, from: JSONEncoder().encode(rec("SELECT 1", wire: "mysql")))
        #expect(back.wire == "mysql")
        let http = try JSONEncoder().encode(rec("/x"))
        #expect(!String(decoding: http, as: UTF8.self).contains("wire"))
    }

    // Regression: statements stored before `wire` existed decoded as HTTP,
    // and their title became `https://dbSELECT …` after the upgrade.
    @Test("A statement stored before `wire` existed still reads as SQL")
    func legacyStatementTitle() throws {
        func stored(_ path: String, method: String = "SELECT", status: Int = 200, latency: Double = 0,
                    responseBytes: Int = 0, at: String = "2026-12-02T19:00:00Z") throws -> TraceRecord {
            let json = """
            {"id":"\(UUID().uuidString)","sessionID":"\(UUID().uuidString)","profileID":"\(UUID().uuidString)",
             "timestamp":"\(at)","host":"db.example.com","port":5432,"method":"\(method)","path":"\(path)",
             "statusCode":\(status),"requestBytes":17,"responseBytes":\(responseBytes),"latencyMs":\(latency),
             "swaps":[],"leaks":[],"bodyStored":false}
            """
            let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
            return try d.decode(TraceRecord.self, from: Data(json.utf8))
        }
        #expect(try stored("SELECT * FROM users").titleAddress == "db.example.com:5432  SELECT * FROM users")
        #expect(try stored("/* app */ SELECT 1", status: 403).wire == "sql")
        // HTTP exchanges, stored before or after, stay HTTP.
        #expect(try stored("/v1/x", method: "GET").titleAddress == "https://db.example.com/v1/x")
        #expect(try stored("/*", method: "GET", latency: 12.5, responseBytes: 40).wire == nil)
        #expect(try stored("SELECT 1", at: "2026-11-30T12:00:00Z").wire == nil)
        // Re-encoded (the /trace/records route), it carries the field.
        let back = try JSONEncoder().encode(try stored("SELECT 1"))
        #expect(String(decoding: back, as: UTF8.self).contains("\"wire\":\"sql\""))
    }
}
