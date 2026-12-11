import Foundation
#if canImport(Darwin)
import Darwin
#endif
import Testing
import SandboxEngine
#if canImport(ACLinux)
@testable import ACLinux
private typealias WorkspaceProfile = ACLinux.Profile
#else
@testable import bromure_ac
private typealias WorkspaceProfile = bromure_ac.Profile
#endif

/// Finding CWE-362: "A second Bromure process clears a valid until-stop
/// grant for the next boot". An until-stop rule given while the workspace
/// was stopped is for its next boot, but only the giving process's memory
/// knew: the other Bromure process (the app and the login agent share the
/// profiles) launching first saw an until-stop rule on, no lease, and
/// switched it off as a crash's leftover. Now the grant is on disk in the
/// workspace's directory, read and written under a shared lock.
@Suite("Firewall: a grant for the next boot is the workspace's, not one process's", .serialized)
struct NextBootGrantsTests {
    static let given = "allow tcp api.example.com:443 #@until=stop"
    static let leftover = "allow tcp leftover.example.com:443 #@until=stop"

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("nbg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func onUntilStop(_ text: String) -> Set<String> { UntilStopRules.untilStopRules(text) }

    @Test("given in one process while stopped: the other's launch keeps it, and still ends a leftover")
    func otherProcessLaunchKeeps() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Process A: the workspace stopped, a crash's leftover on; the user gives a rule.
        let previous = Self.leftover
        let rules = Self.leftover + "\n" + Self.given
        try NextBootGrants.locked(dir) {
            let kept = UntilStopRules.keptForNextBoot(NextBootGrants.read(dir), previous: previous, new: rules, idle: true)
            NextBootGrants.write(kept, dir)
        }
        // Process B launches (no memory of A's grant): only what's on disk.
        let swept = try #require(UntilStopRules.atLaunch(rules, heldElsewhere: false, keep: NextBootGrants.read(dir)))
        #expect(onUntilStop(swept) == ["allow tcp api.example.com:443"])
        // Before the fix B's launch had no grant to go by: the given rule ended too.
        #expect(onUntilStop(UntilStopRules.atLaunch(rules, heldElsewhere: false)!).isEmpty)
        // The boot (either process) keeps it, and takes the grant.
        #expect(UntilStopRules.atBoot(swept, keep: NextBootGrants.read(dir)) == nil)
    }

    @Test("the launch sweep reads the rules as saved now: a grant saved since it loaded isn't written over")
    func savedRules() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        var p = WorkspaceProfile(name: "w", tool: .claude, authMode: .token)
        p.egressRules = Self.leftover + "\n" + Self.given
        try enc.encode(p).write(to: dir.appendingPathComponent("profile.json"))
        #expect(UntilStopRules.savedRules(dir) == p.egressRules)
        p.egressRules = "allow tcp a.com:443"
        try enc.encode(p).write(to: dir.appendingPathComponent("profile.json"))
        #expect(UntilStopRules.savedRules(dir) == nil)   // no until-stop rule: nothing to sweep
        #expect((try src("Sources/AgentCoding/FirewallRuleActions.swift") + src("Sources/AgentCoding/FirewallRuleActions+App.swift"))
            .contains("if let fresh = UntilStopRules.savedRules(dir), fresh != rules,"))
    }

    @Test("grants: written, read back, gone when none")
    func roundTrip() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        #expect(NextBootGrants.read(dir).isEmpty)
        #expect(NextBootGrants.write(["allow tcp a.com:443", "allow tcp b.com:443"], dir))
        #expect(NextBootGrants.read(dir) == ["allow tcp a.com:443", "allow tcp b.com:443"])
        #expect(NextBootGrants.write([], dir))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(NextBootGrants.fileName).path))
        // A damaged file is no grant (the boot then ends what's on, as before).
        try Data("{nope".utf8).write(to: dir.appendingPathComponent(NextBootGrants.fileName))
        #expect(NextBootGrants.read(dir).isEmpty)
    }

    @Test("the lock is re-entrant in a process and waits for another process",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/lockf")))
    func lock() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Re-entrant: a commit inside the launch sweep's lock doesn't deadlock.
        #expect(try NextBootGrants.locked(dir) { try NextBootGrants.locked(dir) { 7 } } == 7)
        // Another process holding it: this one waits.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        p.arguments = ["-k", dir.appendingPathComponent(NextBootGrants.lockName).path, "/bin/sleep", "1"]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        usleep(300_000)
        let t = Date()
        try NextBootGrants.locked(dir) {}
        #expect(Date().timeIntervalSince(t) > 0.3, "didn't wait for the other process's lock")
        p.waitUntilExit()
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the commit records the grant on disk before the rules; launch, boot and stop go by it")
    func wired() throws {
        let fw = (try src("Sources/AgentCoding/FirewallRuleActions.swift") + src("Sources/AgentCoding/FirewallRuleActions+App.swift"))
        #expect(!fw.contains("untilStopForNextBoot"), "a grant kept in one process's memory")
        let commit = try #require(fw.range(of: "func commitFirewallRulesResult"))
        let tail = fw[commit.lowerBound...]
        let grant = try #require(tail.range(of: "guard NextBootGrants.record(kept, was: before, dir) else {"))
        let save = try #require(tail.range(of: "try store.update(p)"))
        #expect(grant.lowerBound < save.lowerBound, "the rules are saved before their grant")
        for f in ["func endPreviousRunUntilStopRules", "func endStaleUntilStopRules", "func endUntilStopFirewallRules"] {
            let r = try #require(fw.range(of: f))
            let body = fw[r.lowerBound...].prefix(1200)
            #expect(body.contains("try NextBootGrants.locked(dir)"), "\(f)")
        }
    }
}
