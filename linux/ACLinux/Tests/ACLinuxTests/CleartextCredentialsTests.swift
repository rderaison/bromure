import Foundation
import Testing
@testable import ACLinux

/// The guest picks its requests' scheme: on the Linux proxy as on the Mac
/// (30a39ab07), a plain-HTTP request carries only the credentials configured
/// for that http endpoint, and the brokered MCP bearer likewise.
@Suite("Credentials on plain HTTP, on the Linux proxy")
struct CleartextCredentialsTests {
    static func plan(_ proxy: MitmProxy, _ pid: UUID, _ req: String, host: String, port: Int,
                     tls: Bool) async -> String? {
        var trace: RequestReader.Trace?
        guard case .forward(let out, _, _, _, _, _, _, _, _, _, _, _, _, _) =
                await RequestReader.rewrite(Data(req.utf8), proxy: proxy, profileID: pid, host: host, port: port,
                                            tls: tls, session: proxy.strictSession(of: pid), trace: &trace)
        else { return nil }
        return String(decoding: out, as: UTF8.self)
    }

    static func proxy(_ dir: String, _ pid: UUID, _ entries: [TokenMap.Entry]) throws -> MitmProxy {
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        proxy.swapper.setMap(TokenMap(entries: entries), for: pid)
        return proxy
    }

    @Test func aBareHostsKeyStaysAFakeOnPlainHTTP() async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let pid = UUID()
        let proxy = try Self.proxy(dir, pid, [TokenMap.Entry(fake: "brm-fake-key", real: "sk-real-key", host: "api.openai.com")])
        let req = "GET /v1/models HTTP/1.1\r\nHost: api.openai.com\r\nAuthorization: Bearer brm-fake-key\r\n\r\n"
        let plain = try #require(await Self.plan(proxy, pid, req, host: "api.openai.com", port: 80, tls: false))
        #expect(plain.contains("Bearer brm-fake-key") && !plain.contains("sk-real-key"), "\(plain)")
        let overTLS = try #require(await Self.plan(proxy, pid, req, host: "api.openai.com", port: 443, tls: true))
        #expect(overTLS.contains("Bearer sk-real-key"), "\(overTLS)")
    }

    @Test func anHTTPEndpointKeepsItsKeyOnItsPortOnly() async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let pid = UUID()
        let proxy = try Self.proxy(dir, pid, [TokenMap.Entry(fake: "brm-fake-key", real: "sk-real-key", host: "http://gitea.lan:3000")])
        let req = "GET / HTTP/1.1\r\nHost: gitea.lan\r\nAuthorization: Bearer brm-fake-key\r\n\r\n"
        let onPort = try #require(await Self.plan(proxy, pid, req, host: "gitea.lan", port: 3000, tls: false))
        #expect(onPort.contains("Bearer sk-real-key"), "\(onPort)")
        let elsewhere = try #require(await Self.plan(proxy, pid, req, host: "gitea.lan", port: 8081, tls: false))
        #expect(!elsewhere.contains("sk-real-key"), "\(elsewhere)")
    }

    @Test func theMCPBearerFollowsTheServersScheme() async throws {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let pid = UUID()
        let host = "mcp.example.test"
        let req = "POST /mcp HTTP/1.1\r\nHost: \(host)\r\nContent-Length: 2\r\n\r\n{}"
        let https = try Self.proxy(dir, pid, [TokenMap.Entry(fake: "brm-mcp_0123456789abcdef", real: "the-real-bearer", host: host)])
        let plain = try #require(await Self.plan(https, pid, req, host: host, port: 80, tls: false))
        #expect(!plain.contains("the-real-bearer"), "\(plain)")

        let pid2 = UUID()
        let http = try Self.proxy(dir, pid2, [TokenMap.Entry(fake: "brm-mcp_0123456789abcdef", real: "the-real-bearer", host: host,
                                                            cleartext: .of(url: "http://\(host):9000/mcp"))])
        let onPort = try #require(await Self.plan(http, pid2, req, host: host, port: 9000, tls: false))
        #expect(onPort.contains("\r\nAuthorization: Bearer the-real-bearer\r\n"), "\(onPort)")
        let offPort = try #require(await Self.plan(http, pid2, req, host: host, port: 80, tls: false))
        #expect(!offPort.contains("the-real-bearer"), "\(offPort)")
    }
}
