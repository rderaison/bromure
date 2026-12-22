import Foundation
import Testing
@testable import ACLinux

/// What went by the supply-chain checks unseen (macOS 2ae353910): a download
/// no check can put a name and version on, and a package GET with a body
/// large enough to be streamed.
@Suite("Supply chain: unreadable downloads and bodied fetches")
struct SupplyChainGapsTests {
    static func plan(_ req: String, host: String, spooled: Bool = false,
                     policy: SupplyChainPolicy?) async throws -> RequestReader.Plan {
        let dir = try shortTempDir(); defer { try? FileManager.default.removeItem(atPath: dir) }
        let proxy = try MitmProxy(caDirectory: URL(fileURLWithPath: dir + "/mitm", isDirectory: true))
        let pid = UUID()
        if let policy { proxy.setSupplyChainPolicy(policy, for: pid) }
        defer { proxy.clearSupplyChainPolicy(for: pid) }
        var trace: RequestReader.Trace?
        return await RequestReader.rewrite(Data(req.utf8), proxy: proxy, profileID: pid, host: host, port: 443,
                                           tls: true, session: proxy.strictSession(of: pid), trace: &trace,
                                           spooled: spooled)
    }

    static func status(_ plan: RequestReader.Plan) -> String? {
        guard case .answer(let a) = plan else { return nil }
        return String(decoding: a.prefix(12), as: UTF8.self)
    }

    @Test func aDownloadWithNoNameAndVersionIsRefusedWhileACheckIsOn() async throws {
        let req = "GET //gems/evil-1.0.0.gem HTTP/1.1\r\nHost: rubygems.org\r\n\r\n"
        let on = try await Self.plan(req, host: "rubygems.org", policy: SupplyChainPolicy(ageGateEnabled: true))
        #expect(Self.status(on) == "HTTP/1.1 451")
        let off = try await Self.plan(req, host: "rubygems.org", policy: nil)
        #expect(Self.status(off) == nil, "no check on: it goes")
    }

    @Test func aStreamedPackageGETIsRefused() async throws {
        let head = "GET /left-pad HTTP/1.1\r\nHost: registry.npmjs.org\r\nContent-Length: \(16 << 20)\r\n\r\n"
        let plan = try await Self.plan(head, host: "registry.npmjs.org", spooled: true, policy: nil)
        #expect(Self.status(plan) == "HTTP/1.1 400")
        let put = "PUT /left-pad HTTP/1.1\r\nHost: registry.npmjs.org\r\nContent-Length: \(16 << 20)\r\n\r\n"
        #expect(Self.status(try await Self.plan(put, host: "registry.npmjs.org", spooled: true, policy: nil)) == nil)
    }
}
