import Foundation
import SandboxEngine

// A workspace's temporary firewall rules on a Linux server (macOS:
// FirewallRuleActions+App.swift): a rule switched off when its time is up,
// or when the workspace stops ("until the workspace stops"), saved, and
// applied at once to a running workspace's proxy and switch port.
extension Daemon {
    /// Save `text` as the workspace's rules and, while it runs, apply them
    /// now (proxy and switch). True when they changed.
    // @port ACAppDelegate.commitFirewallRules(_: String, profileID: UUID) h=e66f4af84d83bb53 @f127f8ab
    @discardableResult
    func commitFirewallRules(_ text: String, profileID: UUID) -> Bool {
        commitFirewallRulesResult(text, profileID: profileID) == .changed
    }

    /// The same, saying how it went: changed, already so, or why it failed.
    // partial: no open editor to tell (no windows on a server)
    // @port ACAppDelegate.commitFirewallRulesResult(_: String, profileID: UUID) h=7d66d599fba49f49 @70394ddf0
    // partial: inline mitm.applyWorkspacePolicies + sw.egress.update when the VM is live
    // @port ACAppDelegate.applyLiveFirewall(for: Profile, sandbox: UbuntuSandboxVM?) h=74be56fc525a94b7 @f127f8ab
    @discardableResult
    func commitFirewallRulesResult(_ text: String, profileID: UUID) -> FirewallCommitResult {
        let store = ProfileStore()
        guard let dir = Self.firewallDirectory(profileID, store) else { return .failed("unknown workspace") }
        var changed = false, name = "", grantUnsaved = false
        let saved: Profile?
        // No lock, no edit: the grants and the rules are read, decided and
        // written together (`NextBootGrants.locked`).
        do { saved = try NextBootGrants.locked(dir) { () throws -> Profile? in
            // Given while it doesn't run: an until-stop rule is for the next
            // boot. On disk BEFORE the rules: a restart before that boot
            // finds the grant (`NextBootGrants`).
            let idle = !isRunning(profileID)
            let before = NextBootGrants.read(dir)
            var kept = before
            do {
                return try ProfileWrites.edit(profileID, store: store) { p in
                    name = p.name
                    guard p.egressRules != text else { return false }
                    kept = UntilStopRules.keptForNextBoot(before, previous: p.egressRules, new: text, idle: idle)
                    // A grant this edit gives is on disk before its rule, or
                    // the rule isn't saved (`NextBootGrants.record`).
                    guard NextBootGrants.record(kept, was: before, dir) else { grantUnsaved = true; return false }
                    p.egressRules = text
                    changed = true
                    return true
                }
            } catch {
                if kept != before, !NextBootGrants.write(before, dir) {
                    FileHandle.standardError.write(Data("bromure-ac daemon: firewall: couldn't restore \(name)'s next-boot grants\n".utf8))
                }
                throw error
            }
        } } catch let e as NextBootGrants.LockFailed {
            FileHandle.standardError.write(Data("bromure-ac daemon: firewall: rules for \(name) not saved: \(e)\n".utf8))
            return .failed("couldn't lock the workspace's firewall rules")
        } catch {
            FileHandle.standardError.write(Data("bromure-ac daemon: firewall: couldn't save rules for \(name): \(error)\n".utf8))
            return .failed("couldn't save the workspace's firewall rules")
        }
        if grantUnsaved {
            FileHandle.standardError.write(Data("bromure-ac daemon: firewall: rules for \(name) not saved: couldn't record their next-boot grant\n".utf8))
            return .failed("couldn't save the workspace's firewall rules")
        }
        guard let p = saved else { return .failed("unknown workspace") }
        guard changed else { return .unchanged }
        if isRunning(profileID) {
            mitm?.applyWorkspacePolicies(p)
            sw.egress.update(.init(p))
        }
        scheduleNextFirewallExpiry()
        return .changed
    }

    /// The workspace's directory, where its next-boot grants and their lock
    /// live (`NextBootGrants`); nil for an unknown workspace.
    // @port-skip linux-only: macOS has the profile at hand (store.profileDirectory(for:))
    static func firewallDirectory(_ profileID: UUID, _ store: ProfileStore = ProfileStore()) -> URL? {
        store.loadAll().first { $0.id == profileID }.map { store.profileDirectory(for: $0) }
    }

    /// A quick edit (a drawer's Allow, Disable, Enable, Remove) applied to
    /// the workspace's rules as they are now, and saved. A failure says why:
    /// a fat client's drawer must not show an Allow that installed nothing.
    // @port ACAppDelegate.applyFirewallEditResult(_: FirewallRuleActions.Edit, profileID: UUID) h=137b3f8d4496cc84 @f127f8ab
    // partial: the Bool wrapper isn't separate; callers read .succeeded
    // @port ACAppDelegate.applyFirewallEdit(_: FirewallRuleActions.Edit, profileID: UUID) h=148f35f2b54c1266 @f127f8ab
    func applyFirewallEditResult(_ edit: FirewallRuleActions.Edit, profileID: UUID) -> FirewallCommitResult {
        // The read the edit applies to and its save, as one write.
        ProfileWrites.locked {
            guard let p = ProfileStore().loadAll().first(where: { $0.id == profileID }) else { return .failed("unknown workspace") }
            switch FirewallRuleActions.outcome(edit, to: p.egressRules) {
            case .changed(let text): return commitFirewallRulesResult(text, profileID: profileID)
            case .unchanged:         return .unchanged
            case .failed(let why):   return .failed(why)
            }
        }
    }

    /// A commit's reply: 200 with whether it changed, else 409 with why.
    // @port ACAutomationServer.static firewallResponse(_: FirewallCommitResult) h=4d01159725fd4e78 @f127f8ab
    static func firewallResponse(_ result: FirewallCommitResult) -> ControlResponse {
        switch result {
        case .changed:          return ControlResponse(200, ["ok": true, "changed": true])
        case .unchanged:        return ControlResponse(200, ["ok": true, "changed": false])
        case .failed(let why):  return ControlResponse(409, ["ok": false, "error": .string(why)])
        }
    }

    /// `POST /profiles/<id>/firewall {rules}`: the whole ruleset, committed
    /// (400 when it doesn't parse or the workspace is unknown).
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onCommitFirewall h=1d888c747e515708 @a6207770d
    func firewallRoute(_ key: String, _ body: JSONValue) -> ControlResponse {
        guard let rules = body["rules"]?.stringValue else { return .error(400, "rules required") }
        guard let p = Self.workspace(key), (try? EgressPolicy.parse(rules, strict: true)) != nil else {
            return ControlResponse(400, ["ok": false, "error": "unknown workspace or invalid rules"])
        }
        return Self.firewallResponse(commitFirewallRulesResult(rules, profileID: p.id))
    }

    /// `POST /profiles/<id>/firewall-edit {op, rule | ruleText, duration}`:
    /// one quick edit, applied to the rules as they are now (concurrent edits
    /// each land, in the order they arrive: the daemon is one actor).
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onFirewallEdit h=7abba4c76d944e14 @d3ebbda2
    func firewallEditRoute(_ key: String, _ body: JSONValue) -> ControlResponse {
        guard let doc = body.foundationObject as? [String: Any], let edit = FirewallRuleActions.Edit(wire: doc) else {
            return .error(400, "a valid edit (op insert|disable|enable|remove) required")
        }
        guard let p = Self.workspace(key) else { return ControlResponse(404, ["ok": false, "error": "unknown workspace"]) }
        return Self.firewallResponse(applyFirewallEditResult(edit, profileID: p.id))
    }

    /// Whether a VM of the workspace runs on this server.
    // @port-skip linux-only: the daemon's live table (macOS: runningSessions, diskInUse, the lease)
    func isRunning(_ profileID: UUID) -> Bool {
        live.keys.contains(where: { UUID(uuidString: $0) == profileID })
    }

    /// At launch, before anything boots: the "until the workspace stops"
    /// rules the last run left on (a crash, a kill) end -- but a running
    /// workspace's this daemon took back (its VM's rule; its stop ends it).
    // partial: a VM this daemon took back stands in for one the other process holds
    // @port ACAppDelegate.endPreviousRunUntilStopRules() h=c20420e920fd5918 @70394ddf0
    /// A rule given while the workspace was stopped, for its next boot,
    /// stays: the grant is on disk (`NextBootGrants`).
    func endPreviousRunUntilStopRules() {
        let store = ProfileStore()
        for p in store.loadAll() {
            let dir = store.profileDirectory(for: p)
            // No lock: this workspace's sweep waits for its boot, which
            // ends what's left on regardless (`endStaleUntilStopRules`).
            do { try NextBootGrants.locked(dir) {
                // The rules as saved now, under the lock.
                ProfileWrites.locked {
                    guard let rules = store.loadAll().first(where: { $0.id == p.id })?.egressRules,
                          UntilStopRules.mayHaveUntilStop(rules),
                          let text = UntilStopRules.atLaunch(rules, heldElsewhere: isRunning(p.id),
                                                             keep: NextBootGrants.read(dir))
                    else { return }
                    commitFirewallRules(text, profileID: p.id)
                }
            } } catch {
                FileHandle.standardError.write(Data("bromure-ac daemon: firewall: launch sweep of \(p.name) deferred to its boot: \(error)\n".utf8))
            }
        }
    }

    /// A boot: an until-stop rule left on by a VM that's gone ends in the
    /// saved rules (what the boot then reads and applies) -- unless it was
    /// given for this boot.
    // partial: the boot reads the saved rules after this (no inout copy)
    // @port ACAppDelegate.endStaleUntilStopRules(booting: inoutProfile) h=0914a9c0630d905a @70394ddf0
    ///
    /// Throws, changing nothing, and the boot is refused: `LockFailed` when
    /// the grants' lock can't be taken (which rules this boot may keep can't
    /// be known then); `ConsumeFailed` when the grants can't be taken off
    /// disk (kept for this boot and left there, they'd be honored again by
    /// a launch or boot after a crash).
    func endStaleUntilStopRules(booting profileID: UUID) throws {
        let store = ProfileStore()
        guard let dir = Self.firewallDirectory(profileID, store) else { return }
        try NextBootGrants.locked(dir) {
            let keep = NextBootGrants.read(dir)
            // This boot takes them, first: one that can't, doesn't boot.
            try NextBootGrants.consume(dir)
            // (That commit gives nothing -- it turns no until-stop rule on.)
            ProfileWrites.locked {
                guard let p = store.loadAll().first(where: { $0.id == profileID }),
                      let text = UntilStopRules.atBoot(p.egressRules, keep: keep) else { return }
                FileHandle.standardError.write(Data("bromure-ac daemon: firewall: '\(p.name)' boots: until-stop rules a gone VM left on end\n".utf8))
                commitFirewallRules(text, profileID: profileID)
            }
        }
    }

    /// The workspace stopped: its "until the workspace stops" rules end.
    // @port ACAppDelegate.endUntilStopFirewallRules(for: UUID) h=471419ccc72e6c0e @70394ddf0
    func endUntilStopFirewallRules(for profileID: UUID) {
        let store = ProfileStore()
        guard let dir = Self.firewallDirectory(profileID, store) else { return }
        do { try NextBootGrants.locked(dir) {
            // Left on disk, they name rules this sweep ends; a boot that
            // can't consume them is refused (`endStaleUntilStopRules`).
            if !NextBootGrants.write([], dir) {
                FileHandle.standardError.write(Data("bromure-ac daemon: firewall: couldn't drop next-boot grants of \(profileID.uuidString.prefix(8)) at its stop\n".utf8))
            }
            ProfileWrites.locked {
                guard let p = store.loadAll().first(where: { $0.id == profileID }),
                      let text = EgressPolicy.sweeping(p.egressRules, now: Date(), workspaceStopped: true)
                else { return }
                commitFirewallRules(text, profileID: profileID)
            }
        } } catch {
            // Left on in the saved rules, but no VM runs them: its next boot
            // (or launch) ends them.
            FileHandle.standardError.write(Data("bromure-ac daemon: firewall: until-stop rules of \(profileID.uuidString.prefix(8)) end at its next boot: \(error)\n".utf8))
        }
    }

    /// Every workspace's temporary rules swept: expired ones switched off.
    /// (The previous run's "until the workspace stops" rules end at launch
    /// and at each boot: `UntilStopRules`.)
    // @port ACAppDelegate.sweepFirewallRules(now: Date) h=c1c9c05e8310395b @a6207770d
    func sweepFirewallRules(now: Date = Date()) {
        ProfileWrites.locked {
            for p in ProfileStore().loadAll() where p.egressRules.contains("#@") {
                if let text = EgressPolicy.sweeping(p.egressRules, now: now, workspaceStopped: false) {
                    commitFirewallRules(text, profileID: p.id)
                }
            }
        }
        // A timed rule saved another way (the profile route) arms its expiry here.
        scheduleNextFirewallExpiry(now: now)
    }

    /// (Re)arm the one-shot wake at the soonest timed-rule expiry across
    /// workspaces. The evaluators already ignore an expired rule on their
    /// own; this switches it off and saves it at that instant (which
    /// re-checks the connections it allowed), not up to a sweep later.
    // @port ACAppDelegate.scheduleNextFirewallExpiry(now: Date) h=f53a9fea59399798 @d48dfc6f
    func scheduleNextFirewallExpiry(now: Date = Date()) {
        firewallExpiryTask?.cancel()
        firewallExpiryTask = nil
        let next = ProfileStore().loadAll().lazy.filter { $0.egressRules.contains("#@until=") }
            .compactMap { (try? EgressPolicy.parse($0.egressRules))?.nextExpiry }
            .min()
        guard let next else { return }
        let delay = max(next.timeIntervalSince(now), 0) + 0.2
        firewallExpiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled else { return }
            await self?.sweepFirewallRules()
        }
    }

    /// The sweep, at launch and every 15 s (macOS: startFirewallExpirySweep's
    /// timer), besides the one-shot wake at the soonest expiry
    /// (scheduleNextFirewallExpiry). The evaluators already ignore an
    /// expired rule, and the connection registry cuts its connections at
    /// the instant: this saves it switched off.
    // @port ACAppDelegate.startFirewallExpirySweep() h=55632e1734dfb938 @d48dfc6f
    func startFirewallExpirySweep() {
        Task { [weak self] in
            await self?.endPreviousRunUntilStopRules()
            await self?.sweepFirewallRules()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                await self.sweepFirewallRules()
            }
        }
    }
}
