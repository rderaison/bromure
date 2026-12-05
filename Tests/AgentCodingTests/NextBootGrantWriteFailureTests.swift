import Foundation
import Darwin
import Testing
@testable import bromure_ac

/// Finding CWE-703: "Failed grant write still saves an until-stop allow for
/// the next boot". The commit ignored `NextBootGrants.write`'s result and
/// saved the rule anyway: with no grant on disk, the next launch or boot
/// took the user's new until-stop allow for a crash's leftover and switched
/// it off. And a boot that couldn't remove the grants it took left them for
/// a later launch to honor again -- after a crash, a stale allow. Now a
/// grant the edit needs is written first or the edit fails, and a boot that
/// can't consume its grants is refused.
@Suite("Firewall: a next-boot grant that can't be written stops the edit or the boot", .serialized)
struct NextBootGrantWriteFailureTests {
    static let a = "allow tcp a.example.com:443"
    static let b = "allow tcp b.example.com:443"

    /// A workspace directory nothing can be written to or removed from.
    private func readOnly(with grants: Set<String>) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("nbgw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        if !grants.isEmpty { #expect(NextBootGrants.write(grants, d)) }
        #expect(chmod(d.path, 0o555) == 0)
        return d
    }

    private func cleanup(_ d: URL) {
        chmod(d.path, 0o755)
        try? FileManager.default.removeItem(at: d)
    }

    @Test("a grant the edit gives that can't be written: the rules aren't saved")
    func giveFails() throws {
        let dir = try readOnly(with: [Self.a]); defer { cleanup(dir) }
        #expect(!NextBootGrants.record([Self.a, Self.b], was: [Self.a], dir))
        #expect(!NextBootGrants.record([Self.b], was: [Self.a], dir))   // swaps one: still gives one
        #expect(NextBootGrants.read(dir) == [Self.a])
        // Unchanged grants need no write.
        #expect(NextBootGrants.record([Self.a], was: [Self.a], dir))
    }

    @Test("a grant the edit only drops that can't go: the rules are still saved (the safe direction)")
    func dropFails() throws {
        let dir = try readOnly(with: [Self.a, Self.b]); defer { cleanup(dir) }
        #expect(NextBootGrants.record([Self.a], was: [Self.a, Self.b], dir))
        #expect(NextBootGrants.record([], was: [Self.a, Self.b], dir))
    }

    @Test("grants written fine: recorded, and the edit goes on")
    func writes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nbgw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { cleanup(dir) }
        #expect(NextBootGrants.record([Self.a], was: [], dir))
        #expect(NextBootGrants.read(dir) == [Self.a])
        try NextBootGrants.consume(dir)
        #expect(NextBootGrants.read(dir).isEmpty)
    }

    @Test("a boot that can't consume its grants throws, and they stay as they were")
    func consumeFails() throws {
        let dir = try readOnly(with: [Self.a]); defer { cleanup(dir) }
        #expect(throws: NextBootGrants.ConsumeFailed.self) { try NextBootGrants.consume(dir) }
        #expect(NextBootGrants.read(dir) == [Self.a])
        // No grants and no file: nothing to consume, no failure.
        let empty = try readOnly(with: []); defer { cleanup(empty) }
        try NextBootGrants.consume(empty)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the commit records before it saves; the boot consumes before it commits, and is refused if it can't")
    func wired() throws {
        let fw = (try src("Sources/AgentCoding/FirewallRuleActions.swift") + src("Sources/AgentCoding/FirewallRuleActions+App.swift"))
        let commit = try #require(fw.range(of: "func commitFirewallRulesResult"))
        let tail = fw[commit.lowerBound...]
        let record = try #require(tail.range(of: "guard NextBootGrants.record(kept, was: before, dir) else {"))
        let save = try #require(tail.range(of: "try store.update(p)"))
        #expect(record.lowerBound < save.lowerBound)
        #expect(!fw.contains("if kept != before { NextBootGrants.write(kept, dir) }"))
        let boot = try #require(fw.range(of: "func endStaleUntilStopRules(booting profile: inout Profile) throws {"))
        let body = fw[boot.lowerBound...]
        let consume = try #require(body.range(of: "try NextBootGrants.consume(dir)"))
        let recommit = try #require(body.range(of: "commitFirewallRules(text, profileID: id)"))
        #expect(consume.lowerBound < recommit.lowerBound, "the boot commits before it took the grants")
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        #expect(app.contains("do { try endStaleUntilStopRules(booting: &profile) } catch {\n            releaseLeaseIfIdle(profile.id)"))
        #expect(app.contains("do { try endStaleUntilStopRules(booting: &profile) } catch { firewallUnlocked = error }"))
    }
}
