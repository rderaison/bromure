import Foundation
import Testing
import SandboxEngine
@testable import bromure_ac

/// Builds a minimal TLS 1.2/1.3 ClientHello record carrying an optional SNI, so
/// the parser is exercised against real wire bytes (not a mock).
private func clientHello(sni: String?) -> [UInt8] {
    var ext = [UInt8]()
    if let sni, let name = sni.data(using: .utf8) {
        let n = Array(name)
        var serverNameList = [UInt8]()
        serverNameList.append(0)                                    // name_type = host_name
        serverNameList.append(UInt8(n.count >> 8)); serverNameList.append(UInt8(n.count & 0xFF))
        serverNameList.append(contentsOf: n)
        var snExt = [UInt8]()
        snExt.append(UInt8(serverNameList.count >> 8)); snExt.append(UInt8(serverNameList.count & 0xFF))
        snExt.append(contentsOf: serverNameList)
        ext.append(0x00); ext.append(0x00)                          // ext type server_name
        ext.append(UInt8(snExt.count >> 8)); ext.append(UInt8(snExt.count & 0xFF))
        ext.append(contentsOf: snExt)
    }

    var body = [UInt8]()
    body.append(0x03); body.append(0x03)                           // client_version TLS1.2
    body.append(contentsOf: [UInt8](repeating: 0x11, count: 32))   // random
    body.append(0x00)                                              // session_id length 0
    body.append(0x00); body.append(0x02); body.append(0x13); body.append(0x01)  // cipher_suites (1)
    body.append(0x01); body.append(0x00)                          // compression_methods: 1 × null
    body.append(UInt8(ext.count >> 8)); body.append(UInt8(ext.count & 0xFF))    // extensions length
    body.append(contentsOf: ext)

    var hs = [UInt8]()
    hs.append(0x01)                                               // handshake type ClientHello
    hs.append(UInt8((body.count >> 16) & 0xFF))
    hs.append(UInt8((body.count >> 8) & 0xFF))
    hs.append(UInt8(body.count & 0xFF))
    hs.append(contentsOf: body)

    var rec = [UInt8]()
    rec.append(0x16); rec.append(0x03); rec.append(0x01)          // handshake record, TLS1.0 rec version
    rec.append(UInt8(hs.count >> 8)); rec.append(UInt8(hs.count & 0xFF))
    rec.append(contentsOf: hs)
    return rec
}

@Suite("TLS ClientHello SNI parser")
struct TLSClientHelloTests {
    @Test("Extracts the SNI host, lowercased")
    func extractsSNI() {
        #expect(TLSClientHello.parseSNI(clientHello(sni: "API.Example.COM")) == .sni("api.example.com"))
    }

    @Test("No server_name extension → noSNI")
    func noSNI() {
        #expect(TLSClientHello.parseSNI(clientHello(sni: nil)) == .noSNI)
    }

    @Test("Non-handshake first byte → notTLS")
    func notTLS() {
        #expect(TLSClientHello.parseSNI([0x47, 0x45, 0x54, 0x20]) == .notTLS)  // "GET "
    }

    @Test("Truncated record → needMoreData (peek loop continues)")
    func truncated() {
        let full = clientHello(sni: "example.com")
        #expect(TLSClientHello.parseSNI(Array(full.prefix(10))) == .needMoreData)
    }

    @Test("Complete record but oversized handshake length → noSNI, never hangs")
    func completeRecordTerminates() {
        var b = clientHello(sni: "example.com")
        b[6] = 0xFF  // inflate handshake length past the record
        let r = TLSClientHello.parseSNI(b)
        #expect(r != .needMoreData)
    }
}

@Suite("Egress web-rule verb enforcement via GuardrailsConfig")
struct EgressWebMethodTests {
    func cfg(_ pf: String) throws -> GuardrailsConfig {
        GuardrailsConfig(kubernetes: .off, kubeHosts: [], egressPolicy: try EgressPolicy.parse(pf))
    }

    @Test("allow web read-only blocks writes, allows reads")
    func readOnly() throws {
        let c = try cfg("allow web api.acme.com read-only\ndefault allow")
        #expect(c.deny(host: "api.acme.com", method: "GET", path: "/x", amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.acme.com", method: "POST", path: "/x", amzTarget: nil, formAction: nil) != nil)
    }

    @Test("allow web with a bare method list is an allowlist; subdomain matches")
    func allowlist() throws {
        let c = try cfg("allow web acme.com GET,POST\ndefault allow")
        #expect(c.deny(host: "api.acme.com", method: "POST", path: "/x", amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.acme.com", method: "DELETE", path: "/x", amzTarget: nil, formAction: nil) != nil)
    }

    @Test("deny web with a method list is a blocklist — those verbs 403, rest pass")
    func denylist() throws {
        let c = try cfg("deny web api.acme.com PUT,DELETE\ndefault allow")
        #expect(c.deny(host: "api.acme.com", method: "GET", path: "/x", amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.acme.com", method: "POST", path: "/x", amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.acme.com", method: "PUT", path: "/x", amzTarget: nil, formAction: nil) != nil)
        #expect(c.deny(host: "api.acme.com", method: "DELETE", path: "/x", amzTarget: nil, formAction: nil) != nil)
    }

    @Test("The rule holds on its own port, and on a host a guardrail also covers")
    func portAndGuardrail() throws {
        let c = try cfg("allow web api.acme.com:8443 read-only\ndefault allow")
        #expect(c.deny(host: "api.acme.com", port: 8443, method: "POST", path: "/x", amzTarget: nil, formAction: nil) != nil)
        #expect(c.deny(host: "api.acme.com", port: 8443, method: "GET", path: "/x", amzTarget: nil, formAction: nil) == nil)
        #expect(c.deny(host: "api.acme.com", port: 443, method: "POST", path: "/x", amzTarget: nil, formAction: nil) == nil)
        let both = GuardrailsConfig(
            kubernetes: .off, kubeHosts: [], digitalOcean: .promptOnWrite,
            egressPolicy: try EgressPolicy.parse("allow web api.digitalocean.com read-only\ndefault allow"))
        let d = both.deny(host: "api.digitalocean.com", method: "POST", path: "/v2/droplets", amzTarget: nil, formAction: nil)
        #expect(d?.isFirewall == true)   // a hard 403: never the guardrail's prompt
        #expect(both.deny(host: "api.digitalocean.com", method: "GET", path: "/v2/droplets", amzTarget: nil, formAction: nil) == nil)
    }

    @Test("Host with no web rule allows every verb")
    func noRule() throws {
        let c = try cfg("allow tcp api.acme.com:443\ndefault allow")
        #expect(c.deny(host: "api.acme.com", method: "DELETE", path: "/x", amzTarget: nil, formAction: nil) == nil)
    }
}

@Suite("Database ports: servers no credential is for")
struct UnmatchedDatabaseTests {
    @Test("A server that isn't the brokered database still answers to the firewall")
    func unmatchedDatabase() throws {
        func refusal(_ pf: String?, strict: Bool = false, ip: String = "203.0.113.9", names: [String] = []) throws -> String? {
            MitmEngine.unmatchedDatabaseRefusal(policy: try pf.map { try EgressPolicy.parse($0) }, strict: strict,
                                                ip: EgressPolicy.parseIPv4Address(ip), names: names, port: 5432, identity: nil)
        }
        #expect(try refusal("allow tcp db.example.com:5432\ndefault deny") != nil)
        #expect(try refusal("allow tcp db.example.com:5432\ndefault deny", names: ["db.example.com"]) == nil)
        #expect(try refusal("deny tcp 203.0.113.0/24\ndefault allow") != nil)
        #expect(try refusal("default allow") == nil)
        #expect(try refusal(nil) == nil)
        #expect(try refusal(nil, strict: true) != nil)
    }
}

@Suite("Passthrough list")
struct PassthroughListTests {
    @Test("Built-in pinners always match, incl. subdomains")
    func builtins() {
        let list = PassthroughList(extra: [])
        #expect(list.matches("google.com"))
        #expect(list.matches("accounts.google.com"))
        #expect(!list.matches("notgoogle.com"))
    }

    @Test("Operator entries match host and subdomains")
    func operatorEntries() {
        let list = PassthroughList(extra: ["Bank.example"])
        #expect(list.matches("bank.example"))
        #expect(list.matches("login.bank.example"))
        #expect(!list.matches("example"))
    }
}

@Suite("Implicit local-inference egress allowance")
struct LocalMitmEgressTests {
    @Test("default deny still permits bromure.llm at both layers, every verb")
    func sentinelSurvivesDefaultDeny() {
        var p = Profile(name: "ws", tool: .claude, authMode: .token)
        p.egressRules = "allow tcp api.github.com:443\ndefault deny"
        let policy = p.resolvedEgressPolicy
        let host = [InferenceService.localMitmHost]
        #expect(policy.verdict(ip: nil, hostnames: host, proto: .tcp, port: 443) != .deny)
        #expect(policy.permitsMethod(hostnames: host, port: 443, method: "POST"))
        #expect(policy.permitsMethod(hostnames: host, port: 443, method: "?"))
        // The user's own rules still apply around it.
        #expect(policy.verdict(ip: nil, hostnames: ["evil.example"], proto: .tcp, port: 443) == .deny)
    }

    @Test("a deny-any rule cannot shadow the sentinel (first-match wins)")
    func sentinelBeatsDenyAny() {
        var p = Profile(name: "ws", tool: .claude, authMode: .token)
        p.egressRules = "deny any\ndefault deny"
        let policy = p.resolvedEgressPolicy
        let host = [InferenceService.localMitmHost]
        #expect(policy.verdict(ip: nil, hostnames: host, proto: .tcp, port: 443) != .deny)
        #expect(policy.permitsMethod(hostnames: host, port: 443, method: "DELETE"))
    }

    @Test("no rules configured stays allow-all with no synthetic rules")
    func emptyRulesStayAllowAll() {
        let p = Profile(name: "ws", tool: .claude, authMode: .token)
        #expect(p.resolvedEgressPolicy == .allowAll)
    }
}
