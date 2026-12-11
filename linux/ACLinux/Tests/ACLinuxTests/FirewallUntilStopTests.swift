import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A workspace's temporary firewall rules on the daemon (macOS:
    /// FirewallRuleActions+App.swift): "until the workspace stops" rules end
    /// with the workspace, at launch for one that isn't running, and at a
    /// boot but for those given for it.
    @Suite("Firewall until-stop rules", .serialized)
    struct FirewallUntilStopTests {
        @Test func aStopAndTheLaunchSweepEndUntilStopRules() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = ProfileStore.defaultRootDir
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            defer { ProfileStore.defaultRootDir = prior }
            var p = Profile(name: "fw", tool: .claude, authMode: .local)
            p.egressRules = "allow tcp temp.example #@until=stop\nallow tcp kept.example\ndefault deny"
            p = try ProfileStore().save(p)
            let id = p.id
            func rules() -> String { ProfileStore().loadAll().first { $0.id == id }?.egressRules ?? "" }

            await d.endUntilStopFirewallRules(for: id)
            #expect(rules().contains("#@off allow tcp temp.example"), "switched off: \(rules())")
            #expect(rules().contains("allow tcp kept.example") && !rules().contains("#@off allow tcp kept.example"), "the others stay")
            #expect(!rules().contains("until=stop"))

            // At launch, a workspace not running: its until-stop rules end; a
            // later sweep leaves them.
            p.egressRules = "allow tcp temp.example #@until=stop\ndefault deny"
            _ = try ProfileStore().update(p)
            await d.sweepFirewallRules()
            #expect(rules().contains("#@until=stop"), "not at a later sweep")
            await d.endPreviousRunUntilStopRules()
            #expect(rules().contains("#@off allow tcp temp.example"))

            // A boot: an until-stop rule a gone VM left on ends (Finding
            // CWE-693, the crash that skipped the stop)…
            p.egressRules = "allow tcp temp.example #@until=stop\ndefault deny"
            _ = try ProfileStore().update(p)
            try await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")
            // …but one given while it wasn't running is for this boot: kept.
            await d.commitFirewallRules("allow tcp temp.example #@until=stop\ndefault deny", profileID: id)
            try await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("allow tcp temp.example #@until=stop") && !rules().contains("#@off"), "\(rules())")
            // Only for that boot: the next ends it.
            try await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")

            // An expired timed rule is switched off at any sweep.
            let past = Int(Date().timeIntervalSince1970) - 60
            p.egressRules = "allow tcp temp.example #@until=\(past)\ndefault deny"
            _ = try ProfileStore().update(p)
            await d.sweepFirewallRules()
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")
        }

        /// A grant given while it's stopped is on disk (macOS: NextBootGrants,
        /// Finding CWE-362): a daemon restarted before the boot keeps it at
        /// launch and the boot honors it, once. No lock on the grants: no
        /// edit, and no boot.
        @Test func nextBootGrantsLiveOnDiskAndFailClosedWithoutTheirLock() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = ProfileStore.defaultRootDir
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            defer { ProfileStore.defaultRootDir = prior }
            var p = Profile(name: "fw-grant", tool: .claude, authMode: .local)
            p.egressRules = "default deny"
            p = try ProfileStore().save(p)
            let id = p.id
            let pdir = ProfileStore().profileDirectory(for: p)
            func rules() -> String { ProfileStore().loadAll().first { $0.id == id }?.egressRules ?? "" }
            let given = "allow tcp temp.example #@until=stop\ndefault deny"

            #expect(await d.commitFirewallRules(given, profileID: id))
            #expect(NextBootGrants.read(pdir).count == 1, "recorded on disk: \(NextBootGrants.read(pdir))")
            // A restart's launch sweep (nothing in memory): the grant is kept.
            await d.endPreviousRunUntilStopRules()
            #expect(rules() == given, "\(rules())")
            // The boot takes it: kept for this boot, gone from disk.
            try await d.endStaleUntilStopRules(booting: id)
            #expect(rules() == given && NextBootGrants.read(pdir).isEmpty, "\(rules())")
            // A stop drops any grant along with the rule.
            #expect(await d.commitFirewallRules("allow tcp other.example #@until=stop\n" + given, profileID: id))
            #expect(!NextBootGrants.read(pdir).isEmpty)
            await d.endUntilStopFirewallRules(for: id)
            #expect(NextBootGrants.read(pdir).isEmpty && !rules().contains("until=stop"), "\(rules())")

            // The lock file can't be opened (a directory in its place): the
            // edit isn't saved, and the boot is refused with the rules as they were.
            let lock = pdir.appendingPathComponent(NextBootGrants.lockName)
            try FileManager.default.removeItem(at: lock)
            try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
            let before = rules()
            let r = await d.commitFirewallRulesResult(given, profileID: id)
            #expect(r == .failed("couldn't lock the workspace's firewall rules"), "\(r)")
            #expect(rules() == before)
            await #expect(throws: NextBootGrants.LockFailed.self) { try await d.endStaleUntilStopRules(booting: id) }
            #expect(rules() == before)
            try FileManager.default.removeItem(at: lock)
            await d.shutdown()
        }

        /// The grants' lock is the other process's too (flock(1) holding it):
        /// this one waits for it (macOS's test uses lockf(1), BSD only).
        @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/flock")))
        func theGrantsLockWaitsForAnotherProcess() throws {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("nbg-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/flock")
            p.arguments = [dir.appendingPathComponent(NextBootGrants.lockName).path, "/bin/sleep", "1"]
            try p.run()
            defer { if p.isRunning { p.terminate() } }
            usleep(300_000)
            let t = Date()
            try NextBootGrants.locked(dir) {}
            #expect(Date().timeIntervalSince(t) > 0.3, "didn't wait for the other process's lock")
            p.waitUntilExit()
        }

        /// A timed rule is switched off and saved at its expiry, not up to a
        /// sweep later (macOS: scheduleNextFirewallExpiry's one-shot timer).
        @Test func aTimedRuleIsSwitchedOffAtItsExpiry() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = ProfileStore.defaultRootDir
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            defer { ProfileStore.defaultRootDir = prior }
            let soon = Int(Date().timeIntervalSince1970) + 2
            var p = Profile(name: "fw-timed", tool: .claude, authMode: .local)
            p.egressRules = "allow tcp temp.example #@until=\(soon)\ndefault deny"
            p = try ProfileStore().save(p)
            let id = p.id
            func rules() -> String { ProfileStore().loadAll().first { $0.id == id }?.egressRules ?? "" }
            await d.scheduleNextFirewallExpiry()
            #expect(rules().contains("#@until="), "not before it expires")
            var off = false
            for _ in 0..<60 where !off {
                try await Task.sleep(for: .milliseconds(100))
                off = rules().contains("#@off allow tcp temp.example")
            }
            #expect(off, "switched off within a second of its expiry, no sweep asked: \(rules())")
            await d.shutdown()
        }
    }
}
