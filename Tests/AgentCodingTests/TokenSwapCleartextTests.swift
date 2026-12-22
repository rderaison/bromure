import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// A guest chooses the scheme of its requests: `http://api.openai.com/` put
/// the real key on the wire in the clear.
@Suite("Token swap: credentials on plain HTTP")
struct TokenSwapCleartextTests {
    private func swapped(_ entry: TokenMap.Entry, host: String, port: Int, cleartext: Bool = true) async -> SwapResult {
        let swapper = TokenSwapper(consent: ConsentBroker())
        let id = UUID()
        swapper.setMap(TokenMap(entries: [entry]), for: id)
        let request = Data("GET / HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(entry.fake)\r\n\r\n".utf8)
        return await swapper.swap(rawRequest: request, host: host, port: port, profileID: id, cleartext: cleartext)
    }

    @Test("A bare host, or none, isn't leave to send it in the clear")
    func withheld() async {
        for scope in ["openai.com", "https://api.openai.com", "api.openai.com:443", "api.openai.com:6443", nil] as [String?] {
            let entry = TokenMap.Entry(fake: "brm-fake", real: "sk-real", host: scope)
            let port = scope?.hasSuffix(":6443") == true ? 6443 : scope?.hasSuffix(":443") == true ? 443 : 80
            let result = await swapped(entry, host: "api.openai.com", port: port)
            #expect(result.swaps.isEmpty && result.withheld == 1, "\(scope ?? "any host")")
            #expect(!String(decoding: result.modified, as: UTF8.self).contains("sk-real"))
        }
    }

    @Test("The same credentials still go out over TLS")
    func overTLS() async {
        for scope in ["openai.com", "https://api.openai.com", nil] as [String?] {
            let entry = TokenMap.Entry(fake: "brm-fake", real: "sk-real", host: scope)
            #expect(await swapped(entry, host: "api.openai.com", port: 443, cleartext: false).swaps.count == 1)
        }
    }

    @Test("An endpoint configured as http keeps working, on its port only")
    func scopedToHTTP() async {
        for (scope, port) in [("http://gitea.lan", 80), ("http://gitea.lan:3000", 3000), ("gitea.lan:3000", 3000)] {
            let entry = TokenMap.Entry(fake: "brm-fake", real: "sk-real", host: scope)
            #expect(await swapped(entry, host: "gitea.lan", port: port).swaps.count == 1, "\(scope)")
            #expect(await swapped(entry, host: "gitea.lan", port: 8081).swaps.isEmpty, "\(scope)")
        }
        let mcp = TokenMap.Entry(fake: "brm-fake", real: "sk-real", host: "mcp.lan", cleartext: .of(url: "http://mcp.lan:9000/sse"))
        #expect(await swapped(mcp, host: "mcp.lan", port: 9000).swaps.count == 1)
        #expect(await swapped(mcp, host: "mcp.lan", port: 80).swaps.isEmpty)
        #expect(await swapped(mcp.withReal("sk-new"), host: "mcp.lan", port: 9000).swaps.count == 1)
        let tls = TokenMap.Entry(fake: "brm-fake", real: "sk-real", host: "k8s.lan:8080", cleartext: .of(url: "https://k8s.lan:8080"))
        #expect(await swapped(tls, host: "k8s.lan", port: 8080).swaps.isEmpty)
    }

    @Test("A scope written as a URL is matched by its host")
    func urlScopes() {
        #expect(TokenSwapper.splitScope("http://gitea.lan:3000/x").host == "gitea.lan")
        #expect(TokenSwapper.splitScope("HTTPS://gitea.lan").host == "gitea.lan")
        #expect(TokenSwapper.splitScope("http://gitea.lan:3000").port == 3000)
        #expect(TokenSwapper.splitScope("gitea.lan").port == nil)
    }

    @Test("A swapped body's Content-Length is its length")
    func bodyLength() async {
        let swapper = TokenSwapper(consent: ConsentBroker())
        let id = UUID()
        swapper.setMap(TokenMap(entries: [TokenMap.Entry(fake: "brm-fake", real: "sk-real-longer", host: "a.com", body: true)]), for: id)
        let request = Data("POST / HTTP/1.1\r\nHost: a.com\r\nContent-Length: 10\r\n\r\nk=brm-fake".utf8)
        let out = String(decoding: await swapper.swap(rawRequest: request, host: "a.com", profileID: id).modified, as: UTF8.self)
        #expect(out.hasSuffix("Content-Length: 16\r\n\r\nk=sk-real-longer"))
    }
}
