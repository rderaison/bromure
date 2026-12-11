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

    @Test("at a boot, an until-stop rule still on ends, but one given for this boot")
    func atBoot() throws {
        let ended = try #require(UntilStopRules.atBoot(Self.rules, keep: []))
        #expect(try !untilStopOn(ended))
        #expect(UntilStopRules.atBoot(Self.rules, keep: ["allow tcp api.example.com:443"]) == nil)
        // Only the rule given is kept: a leftover beside it ends.
        let two = Self.rules + "\nallow tcp leftover.example.com:443 #@until=stop"
        let kept = try #require(UntilStopRules.atBoot(two, keep: ["allow tcp api.example.com:443"]))
        #expect(UntilStopRules.untilStopRules(kept) == ["allow tcp api.example.com:443"])
    }

    @Test("the next boot keeps only rules a commit turned on while no VM of the workspace ran anywhere")
    func keptForNextBoot() {
        let leftover = "allow tcp leftover.example.com:443 #@until=stop"
        let given = leftover + "\nallow tcp new.example.com:443 #@until=stop"
        // Given while idle: kept; the leftover already on before isn't.
        #expect(UntilStopRules.keptForNextBoot([], previous: leftover, new: given, idle: true)
            == ["allow tcp new.example.com:443"])
        // While the other process has it open (or it runs here): nothing kept.
        #expect(UntilStopRules.keptForNextBoot([], previous: leftover, new: given, idle: false).isEmpty)
        // A sweep's rewrite that keeps the leftover on gives nothing.
        #expect(UntilStopRules.keptForNextBoot([], previous: leftover, new: leftover + "\n", idle: true).isEmpty)
        // A kept rule switched off (or removed) since isn't kept.
        #expect(UntilStopRules.keptForNextBoot(["allow tcp new.example.com:443"], previous: given,
                                               new: leftover, idle: true).isEmpty)
        // An earlier grant stays through a later commit that keeps it on.
        #expect(UntilStopRules.keptForNextBoot(["allow tcp new.example.com:443"], previous: given,
                                               new: given, idle: false) == ["allow tcp new.example.com:443"])
    }

    @Test("an until-stop rule is noticed only when on")
    func untilStopRules() {
        #expect(UntilStopRules.untilStopRules(Self.rules) == ["allow tcp api.example.com:443"])
        #expect(UntilStopRules.untilStopRules("allow tcp always.example.com:443").isEmpty)
        #expect(UntilStopRules.untilStopRules("not a rule #@until=stop (((").isEmpty)
        #expect(UntilStopRules.untilStopRules("allow tcp api.example.com:443 #@UNTIL=STOP")
            == UntilStopRules.untilStopRules(Self.rules))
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
                // left by one that's gone (Finding CWE-693). Its grants' lock out of
                // reach: no boot, rather than one with rules nobody could check
                // (Finding CWE-362, "Next-boot grant updates run without a lock when
                // lock acquisition fails").
                do { try endStaleUntilStopRules(booting: &profile) } catch {
        """))
        // A reboot: after the old VM's stop, in the copy the new one boots from.
        #expect(app.contains("""
                unregisterSession(profile.id)
                // The old VM stopped, and its "until the workspace stops" rules with
                // it: not in the copy the fresh VM boots from either, taken before
                // (Finding CWE-693). No lock on its grants: no fresh VM (below).
                var firewallUnlocked: Error?
                do { try endStaleUntilStopRules(booting: &profile) } catch { firewallUnlocked = error }
        """))
        // The periodic sweep no longer decides from what runs now.
        // (The app's side of FirewallRuleActions lives in its +App file on
        // linux-port, so the Linux daemon shares the rest.)
        let fw = try src("Sources/AgentCoding/FirewallRuleActions.swift")
            + src("Sources/AgentCoding/FirewallRuleActions+App.swift")
        #expect(!fw.contains("didLaunchSweep"))
        #expect(!fw.contains("runningSessions[p.id] == nil"))
        // A grant counts for the next boot only when the other process
        // doesn't have the workspace open.
        #expect(fw.contains("&& !WorkspaceLease.heldElsewhere(profileID, dir: dir)"))
    }
}
