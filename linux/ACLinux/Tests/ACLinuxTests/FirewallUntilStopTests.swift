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
            await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")
            // …but one given while it wasn't running is for this boot: kept.
            await d.commitFirewallRules("allow tcp temp.example #@until=stop\ndefault deny", profileID: id)
            await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("allow tcp temp.example #@until=stop") && !rules().contains("#@off"), "\(rules())")
            // Only for that boot: the next ends it.
            await d.endStaleUntilStopRules(booting: id)
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")

            // An expired timed rule is switched off at any sweep.
            let past = Int(Date().timeIntervalSince1970) - 60
            p.egressRules = "allow tcp temp.example #@until=\(past)\ndefault deny"
            _ = try ProfileStore().update(p)
            await d.sweepFirewallRules()
            #expect(rules().contains("#@off allow tcp temp.example"), "\(rules())")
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
