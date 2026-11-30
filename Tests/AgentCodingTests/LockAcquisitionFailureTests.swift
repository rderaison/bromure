import Foundation
import Darwin
import Testing
@testable import bromure_ac

/// Finding CWE-362: "Next-boot grant updates run without a lock when lock
/// acquisition fails". `NextBootGrants.locked` ran its read-modify-write
/// even when the lock file couldn't be opened or flock failed, so the app
/// and the login agent could interleave on the grants and the rules. Now no
/// lock, no body: the failure is thrown, and each caller fails closed. The
/// same "proceed unlocked" fallback was in the login stores' locks and the
/// security timeline's journal recovery.
@Suite("Cross-process locks: no lock, no read-modify-write")
struct LockAcquisitionFailureTests {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("lockfail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A directory where the lock file goes: open(O_RDWR) fails (EISDIR).
    private func blockLock(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    @Test("next-boot grants: a lock that can't be taken throws, and the body never runs")
    func grants() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try blockLock(dir.appendingPathComponent(NextBootGrants.lockName))
        var ran = false
        #expect(throws: NextBootGrants.LockFailed.self) {
            try NextBootGrants.locked(dir) { ran = true; NextBootGrants.write(["allow tcp a.com:443"], dir) }
        }
        #expect(!ran)
        #expect(NextBootGrants.read(dir).isEmpty)
        // A lock that works still runs it.
        let ok = try tempDir(); defer { try? FileManager.default.removeItem(at: ok) }
        #expect(try NextBootGrants.locked(ok) { 7 } == 7)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("each caller fails closed: the edit fails, the launch sweep waits, a boot is refused")
    func callers() throws {
        let fw = (try src("Sources/AgentCoding/FirewallRuleActions.swift") + src("Sources/AgentCoding/FirewallRuleActions+App.swift"))
        #expect(!fw.contains("if fd >= 0 { while flock(fd, LOCK_EX)"), "the unlocked fallback is back")
        #expect(fw.contains("return .failed(\"couldn't lock the workspace's firewall rules\")"))
        // The boot's check throws, changing nothing (a fail-closed copy kept
        // only in the boot's `profile` was saved unlocked by the launch's
        // touch, and the live re-applies read the untouched `profiles`).
        #expect(fw.contains("@MainActor func endStaleUntilStopRules(booting profile: inout Profile) throws {"))
        #expect(fw.contains("let keep: Set<String> = try NextBootGrants.locked(dir) {"))
        // ...and both boots stop there: a launch, and a reboot's fresh VM.
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        let launch = try #require(app.range(of: "do { try endStaleUntilStopRules(booting: &profile) } catch {\n            releaseLeaseIfIdle(profile.id)"))
        let touch = try #require(app.range(of: "let written = try store.touch(profile)"))
        #expect(launch.lowerBound < touch.lowerBound)
        let reboot = try #require(app.range(of: "do { try endStaleUntilStopRules(booting: &profile) } catch { firewallUnlocked = error }"))
        let refuse = try #require(app.range(of: "if let firewallUnlocked {", range: reboot.upperBound..<app.endIndex))
        let build = try #require(app.range(of: "Task { @MainActor [self, profile] in", range: reboot.upperBound..<app.endIndex))
        #expect(refuse.lowerBound < build.lowerBound, "a reboot builds its VM before checking the lock")
    }

    @Test("login store: a write and a refresh with no lock throw before anything runs")
    func subscriptionStore() async throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = SubscriptionStoreFile<[String]>(fileURL: dir.appendingPathComponent("logins.bin"),
                                                    tag: "test", empty: { [] })
        try blockLock(dir.appendingPathComponent("logins.bin.lock"))
        var ran = false
        do {
            try store.mutate { _ in ran = true; return true }
            Issue.record("mutate ran with no lock")
        } catch SubscriptionStoreError.lockFailed {
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(!ran)
        try blockLock(store.refreshLockURL)
        do {
            let fd = try await SubscriptionRefreshLock.acquire(store.refreshLockURL, timeout: 1)
            SubscriptionRefreshLock.release(fd)
            Issue.record("refresh lock 'acquired' with no lock file")
        } catch SubscriptionStoreError.lockFailed {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("security timeline: with no lock the dead run's journal is left for the next launch")
    func journalRecovery() throws {
        let dir = try tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let dead = dir.appendingPathComponent(SecurityTimeline.journalPrefix + "99999")
        try Data("{}\n".utf8).write(to: dead)
        try blockLock(dir.appendingPathComponent("repeats.lock"))
        SecurityTimeline.recoverJournal(in: dir)
        #expect(FileManager.default.fileExists(atPath: dead.path))
    }
}
