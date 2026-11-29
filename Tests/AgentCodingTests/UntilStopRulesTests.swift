import Foundation
import Testing
import SandboxEngine
@testable import bromure_ac

/// Finding CWE-693: "Until-stop allow rules survive a rapid restart or
/// crash". A crash or forced quit skips the stop that ends an "until the
/// workspace stops" rule; the relaunch's first sweep came 15 s later and
/// spared a workspace already running again, so the rule lasted the whole
/// next session. Now the rules end at launch, synchronously, and at every
/// boot -- neither asks whether the workspace is running.
@Suite("Firewall: until-stop rules end with the VM they were given on")
struct UntilStopRulesTests {
    static let rules = """
        allow tcp api.example.com:443 #@until=stop
        allow tcp always.example.com:443
        """

    private func untilStopOn(_ text: String) throws -> Bool {
        try EgressPolicy.parse(text).rules.contains { $0.untilStop && $0.enabled }
    }

    @Test("at launch, the last run's until-stop rules end -- not a workspace the other live process has open")
    func atLaunch() throws {
        let ended = try #require(UntilStopRules.atLaunch(Self.rules, heldElsewhere: false))
        #expect(try !untilStopOn(ended))
        // The permanent rule stays.
        #expect(try EgressPolicy.parse(ended).rules.contains { $0.enabled && $0.text.contains("always.example.com") })
        #expect(UntilStopRules.atLaunch(Self.rules, heldElsewhere: true) == nil)
        #expect(UntilStopRules.atLaunch("allow tcp a.com:443", heldElsewhere: false) == nil)
    }

    @Test("at a boot, an until-stop rule still on ends, unless it was given for this boot")
    func atBoot() throws {
        let ended = try #require(UntilStopRules.atBoot(Self.rules, grantedForThisBoot: false))
        #expect(try !untilStopOn(ended))
        #expect(UntilStopRules.atBoot(Self.rules, grantedForThisBoot: true) == nil)
    }

    @Test("an until-stop rule is noticed only when on")
    func grants() {
        #expect(UntilStopRules.grantsUntilStop(Self.rules))
        #expect(!UntilStopRules.grantsUntilStop("allow tcp always.example.com:443"))
        #expect(!UntilStopRules.grantsUntilStop("not a rule #@until=stop ((("))
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the app ends them at launch before anything boots, and at every boot and reboot")
    func wired() throws {
        let app = try src("Sources/AgentCoding/BromureAC.swift")
        // Right after the profiles load: before the control socket, the
        // restore, an automation -- anything that can boot.
        let load = try #require(app.range(of: "        profiles = store.loadAll()\n        // \"Until the workspace stops\""))
        let launchEnd = try #require(app.range(of: "endPreviousRunUntilStopRules()"))
        let socket = try #require(app.range(of: "        startControlSocket()"))
        #expect(load.upperBound < launchEnd.lowerBound && launchEnd.upperBound < socket.lowerBound)
        // A boot, once it holds the lease.
        #expect(app.contains("""
                leasePins.clear(profile.id)   // a reboot's pin: this boot holds it now
                // No VM of it runs anywhere now: an until-stop rule still on was
                // left by one that's gone (Finding CWE-693).
                endStaleUntilStopRules(booting: &profile)
        """))
        // A reboot: after the old VM's stop, in the copy the new one boots from.
        #expect(app.contains("""
                unregisterSession(profile.id)
                // The old VM stopped, and its "until the workspace stops" rules with
                // it: not in the copy the fresh VM boots from either, taken before
                // (Finding CWE-693).
                endStaleUntilStopRules(booting: &profile)
        """))
        // The periodic sweep no longer decides from what runs now.
        let fw = try src("Sources/AgentCoding/FirewallRuleActions.swift")
        #expect(!fw.contains("didLaunchSweep"))
        #expect(!fw.contains("runningSessions[p.id] == nil"))
    }
}
