import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

// The session store against the tab rosters it reconciles with. The shapes
// here are the ones that bit: a resume paints its tab bar from the suspend
// snapshot (labels only, every pill at index 0) before tmux has reported,
// and the store once adopted every one of those pills as a session at
// window 0 — six "Lux sensor" rows for one conversation.

@Suite("Agent session store")
@MainActor
struct AgentSessionStoreTests {
    private func tempStore() -> AgentSessionStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sessions-\(UUID().uuidString).json")
        return AgentSessionStore(fileURL: url)
    }

    private func entry(_ id: UUID, tabs: [(index: Int, label: String, cwd: String?)],
                       live: Bool) -> SessionListModel.VMEntry {
        let model = TabsModel()
        model.tabs = tabs.map { TabsModel.Tab(label: $0.label, index: $0.index, cwd: $0.cwd) }
        model.rosterLive = live
        return SessionListModel.VMEntry(id: id, name: "ws", accentHex: "#000000", model: model)
    }

    /// Finding (CWE-670): archive and delete ended a tab by its index only
    /// once the probe had seen the agent there — a tab bound moments ago (the
    /// probe is throttled) wasn't closed, the reaper could never prove it (no
    /// window id is stamped once it's put away) and let it go, and the agent
    /// still running was adopted back as a new session. A binding made from
    /// the live roster this run is closable now; one read from disk, or held
    /// while its machine was away, still waits for the probe's proof.
    @Test("a tab bound this run is closable on archive before the first probe; an inherited index isn't")
    func boundThisRunIsClosable() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sessions-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AgentSessionStore(fileURL: url)
        let engine = AgentSessionEngine(store: store, delegate: nil)
        let ws = UUID()
        let s = AgentSession(profileID: ws, tool: .claude, title: "t", cwd: "~", windowIndex: 3)
        store.upsert(s)
        var now = try! #require(store.session(s.id))
        #expect(now.agentAlive == nil && now.windowID == nil)
        #expect(engine.tabClosableNow(now))               // on screen, not probed yet

        // Stamped: the reaper can prove it — and the probe's verdict decides.
        store.checkWindow(s.id, windowID: "@7")
        now = try! #require(store.session(s.id))
        #expect(!store.boundThisRun(now))

        // Read back from disk unstamped: the guest may have rebooted since.
        var loose = AgentSession(profileID: ws, tool: .claude, title: "u", cwd: "~", windowIndex: 4)
        store.upsert(loose)
        let relaunched = AgentSessionStore(fileURL: url)
        loose = try! #require(relaunched.session(loose.id))
        #expect(!relaunched.boundThisRun(loose))
        #expect(!AgentSessionEngine(store: relaunched, delegate: nil).tabClosableNow(loose))
        // Bound again this run, elsewhere: closable.
        relaunched.mutate(loose.id) { $0.windowIndex = 5 }
        #expect(relaunched.boundThisRun(try! #require(relaunched.session(loose.id))))

        // Held while its machine was away: not closable on its return.
        relaunched.clearLiveness(outside: [])
        #expect(!relaunched.boundThisRun(try! #require(relaunched.session(loose.id))))
    }

    @Test("a rehydrated roster (labels only, all at index 0) adopts nothing")
    func rehydratedRosterIsIgnored() {
        let store = tempStore()
        let ws = UUID()
        // What rehydrateTabs produces: six saved pills, every index 0.
        let pills = (0..<6).map { _ in (index: 0, label: "Lux sensor low-end accuracy (claude)", cwd: String?.none) }
        store.reconcile(entries: [entry(ws, tabs: pills, live: false)])
        #expect(store.sessions.isEmpty)
        // The guest's own roster lands: one session per agent window.
        let real = [(index: 0, label: "Lux sensor low-end accuracy (claude)", cwd: String?("/home/ubuntu")),
                    (index: 1, label: "Heating model (claude)", cwd: "/home/ubuntu/heat")]
        store.reconcile(entries: [entry(ws, tabs: real, live: true)])
        #expect(store.sessions.count == 2)
        #expect(Set(store.sessions.compactMap(\.windowIndex)) == [0, 1])
    }

    @Test("a non-live roster neither ends nor re-adopts a bound session")
    func nonLiveRosterLeavesBindingsAlone() {
        let store = tempStore()
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Heating model",
                             cwd: "/home/ubuntu/heat", windowIndex: 3)
        s.launchDisplay = "Heating model"
        store.upsert(s)
        // A boot placeholder: one "shell" pill at 0. Window 3 isn't in it —
        // and must not count as missing.
        store.reconcile(entries: [entry(ws, tabs: [(0, "shell", nil)], live: false)],
                        now: Date().addingTimeInterval(60))
        #expect(store.session(s.id)?.windowIndex == 3)
        #expect(store.session(s.id)?.endedAt == nil)
    }

    /// Finding: stale window ids after a guest reboot kept a new session
    /// from binding. Mid-reboot the pane keeps the old tmux server's tabs;
    /// they're not a live roster, so a launch isn't bound to one of them —
    /// it binds the new server's tab once that server reports.
    @Test("a launch doesn't bind to the previous tmux server's frozen tabs")
    func launchIgnoresFrozenRoster() {
        let ws = UUID()
        let store = tempStore()
        let delta = launching(ws, "Delta", cwd: "~/delta", baseline: 0)
        store.upsert(delta)
        // The frozen roster: the old server's shell and an old agent.
        store.reconcile(entries: [entry(ws, tabs: [(0, "shell", nil), (5, "claude", nil)], live: false)])
        #expect(store.session(delta.id)?.windowIndex == nil)
        #expect(store.session(delta.id)?.launchingSince != nil)
        // The new server reports: its shell at 0, the launched tab at 1.
        store.reconcile(entries: [entry(ws, tabs: [(0, "shell", nil), (1, "claude", "~/delta")], live: true)])
        #expect(store.session(delta.id)?.windowIndex == 1)
    }

    #if os(macOS)
    @MainActor
    @Test("a pane mid-reboot isn't a live roster, and its tabs don't count toward a launch baseline")
    func rebootingPaneIsNotLive() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("pane-reboot-\(UUID().uuidString)", isDirectory: true)
        let delegate = ACAppDelegate(
            imageManager: UbuntuImageManager(storageDir: tmp, setupDir: tmp), headless: true)
        let pane = SessionPane(profile: Profile(name: "w", tool: .claude, authMode: .token), acDelegate: delegate)
        pane.model.tabs = [TabsModel.Tab(label: "claude", index: 4, windowID: "@30")]
        pane.model.rosterLive = true
        #expect(AgentSessionEngine.baselineTabs(pane).count == 1)
        pane.rebootRequested = true
        #expect(!pane.model.rosterLive)
        #expect(AgentSessionEngine.baselineTabs(pane).isEmpty)
        pane.rebootRequested = false
        #expect(AgentSessionEngine.baselineTabs(pane).count == 1)
    }
    #endif

    @Test("a model mid-reboot adds no tabs to a launch baseline")
    func rebootingModelAddsNoBaseline() {
        let model = TabsModel()
        model.tabs = [TabsModel.Tab(label: "claude", index: 4, windowID: "@30")]
        #expect(AgentSessionEngine.baselineTabs(model, rebooting: false).count == 1)
        #expect(AgentSessionEngine.baselineTabs(model, rebooting: true).isEmpty)
        #expect(AgentSessionEngine.baselineTabs(nil, rebooting: false).isEmpty)
    }

    @Test("twins on one window collapse to the richest, oldest one")
    func twinsCollapse() {
        let ws = UUID()
        let t0 = Date(timeIntervalSince1970: 1_000)
        func adoptee(_ dt: TimeInterval) -> AgentSession {
            AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~",
                         createdAt: t0.addingTimeInterval(dt), windowIndex: 0)
        }
        var launched = AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~/lux",
                                    openingMessage: "Look at the lux sensor",
                                    createdAt: t0.addingTimeInterval(30), windowIndex: 0)
        launched.launchDisplay = "Lux"
        let a = adoptee(0), b = adoptee(1), c = adoptee(2)
        let other = AgentSession(profileID: ws, tool: .omp, title: "Other", cwd: "~", windowIndex: 1)
        let (drop, unbind) = AgentSessionStore.twins(in: [a, b, launched, c, other])
        // The launch wins over every adoptee, even younger; adoptees are dropped.
        #expect(drop == [a.id, b.id, c.id])
        #expect(unbind.isEmpty)

        // Two launches on one window: the older stays bound, the other is
        // unbound (kept — it carries the user's words).
        var second = launched
        second.id = UUID()
        second.createdAt = t0.addingTimeInterval(40)
        let (drop2, unbind2) = AgentSessionStore.twins(in: [second, launched])
        #expect(drop2.isEmpty)
        #expect(unbind2 == [second.id])
    }

    @Test("twins already on disk are collapsed on load")
    func twinsCollapseOnLoad() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sessions-\(UUID().uuidString).json")
        let ws = UUID()
        let twins = (0..<6).map { i in
            AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~",
                         createdAt: Date(timeIntervalSince1970: 1_000 + Double(i)), windowIndex: 0)
        }
        struct Payload: Codable { var sessions: [AgentSession] }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try enc.encode(Payload(sessions: twins)).write(to: url)
        let store = AgentSessionStore(fileURL: url)
        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.id == twins[0].id)
    }

    @Test("a mirror drops the server's twins")
    func mirrorDropsTwins() {
        let store = AgentSessionStore(mirror: true)
        let ws = UUID()
        let twins = (0..<3).map { i in
            AgentSession(profileID: ws, tool: .omp, title: "Troubleshoot", cwd: "~",
                         createdAt: Date(timeIntervalSince1970: 1_000 + Double(i)), windowIndex: 0)
        }
        let other = AgentSession(profileID: ws, tool: .omp, title: "Deploy", cwd: "~/vis", windowIndex: 1)
        store.applyMirror(twins + [other])
        #expect(store.sessions.count == 2)
        #expect(store.sessions.contains { $0.id == twins[0].id })
        #expect(store.sessions.contains { $0.id == other.id })
    }

    @Test("an adopted tab takes the agent's title without its glyphs")
    func adoptionCleansTitle() {
        let store = tempStore()
        let ws = UUID()
        store.reconcile(entries: [entry(ws, tabs: [(4, "π > tmp (omp)", "/tmp")], live: true)])
        // "tmp" is the folder's own name, not a title: the plain default.
        #expect(store.sessions.first?.title == AgentSession.defaultTitle(tool: .omp, cwd: "/tmp"))
        store.reconcile(entries: [entry(ws, tabs: [(4, "π > Deploy the panel (omp)", "/tmp")], live: true)])
        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.title == "Deploy the panel")
    }

    @Test("a deleted session hides at once and is purged once its tab is gone")
    func deleteWaitsForTheTab() {
        let store = tempStore()
        let ws = UUID()
        let model = SessionListModel()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~/lux", windowIndex: 2)
        s.launchDisplay = "Lux"
        store.upsert(s)
        store.setDeleted(s.id)
        // Hidden from every list, still in the store while the tab is listed.
        #expect(SessionHome.orderedAll(store.sessions, in: model).isEmpty)
        #expect(SessionHome.archived(store.sessions).isEmpty)
        #expect(store.session(s.id)?.isDeleted == true)
        let t0 = Date()
        store.reconcile(entries: [entry(ws, tabs: [(2, "claude", "/home/ubuntu/lux")], live: true)], now: t0)
        #expect(store.session(s.id) != nil)
        // The tab is killed and drops out of the roster: the record goes with
        // it (after the missing grace), and nothing is adopted in its place.
        store.reconcile(entries: [entry(ws, tabs: [(0, "bash", "/home/ubuntu")], live: true)], now: t0)
        store.reconcile(entries: [entry(ws, tabs: [(0, "bash", "/home/ubuntu")], live: true)],
                        now: t0.addingTimeInterval(AgentSessionStore.missingGrace + 1))
        #expect(store.session(s.id) == nil)
        #expect(store.sessions.isEmpty)
    }

    @Test("archived sessions leave the list and come back on resume")
    func archiveFlag() {
        let store = tempStore()
        let ws = UUID()
        let model = SessionListModel()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~/lux")
        s.endedAt = Date()
        store.upsert(s)
        #expect(SessionHome.orderedAll(store.sessions, in: model).count == 1)
        store.setArchived(s.id, true)
        #expect(store.session(s.id)?.isArchived == true)
        #expect(SessionHome.orderedAll(store.sessions, in: model).isEmpty)
        #expect(SessionHome.archived(store.sessions).map(\.id) == [s.id])
        #expect(SessionHome.initialSession(in: store, model: model, remembered: s.id) == nil)
        #expect(SessionHome.statusLine(for: store.session(s.id)!, in: model) == "Archived")
        store.setArchived(s.id, false)
        #expect(SessionHome.orderedAll(store.sessions, in: model).count == 1)
    }

    // E2E 31.6: a tab closed as two launches went out freed a window index
    // the launches' own tabs then reused, at or below the index baseline:
    // the session never bound. tmux never reuses a window id.
    @Test("a launch binds its new tab by window id even when tmux reused a low index")
    func launchBindsReusedIndexByWindowID() {
        let store = tempStore()
        let ws = UUID()
        var gamma = launching(ws, "Gamma", cwd: "~/gamma", baseline: 3)
        gamma.launchBaselineWindowID = 5
        store.upsert(gamma)
        let tabs = [
            TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu", windowID: "@0"),
            TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/a", windowID: "@1"),
            // Index 2 was freed and reused: it's below the index baseline, but
            // its id is past the id baseline.
            TabsModel.Tab(label: "claude", index: 2, cwd: "/home/ubuntu/gamma",
                          display: "Gamma", windowID: "@6"),
        ]
        store.reconcile(entries: [roster(ws, tabs)])
        #expect(store.session(gamma.id)?.windowIndex == 2)
        #expect(store.session(gamma.id)?.launchingSince == nil)
        #expect(store.session(gamma.id)?.launchBaselineWindowID == nil)
    }

    @Test("by window id, a tab that predates the launch isn't its tab, whatever its index")
    func olderWindowIDIsNotTheLaunchTab() {
        let store = tempStore()
        let ws = UUID()
        var gamma = launching(ws, "Gamma", cwd: "~/gamma", baseline: 3)
        gamma.launchBaselineWindowID = 5
        store.upsert(gamma)
        // Past the index baseline and named for the launch, but opened before it.
        let old = TabsModel.Tab(label: "claude", index: 4, cwd: "/home/ubuntu/gamma",
                                display: "Gamma", windowID: "@4")
        #expect(!AgentSessionStore.mayBeLaunchTab(old, of: gamma))
        store.reconcile(entries: [roster(ws, [old])])
        #expect(store.session(gamma.id)?.windowIndex == nil)
        #expect(store.session(gamma.id)?.launchingSince != nil)
    }

    @Test("without window ids on either side, the index baseline still decides")
    func indexBaselineWithoutWindowIDs() {
        let ws = UUID()
        // An older guest: the roster has no ids.
        var gamma = launching(ws, "Gamma", cwd: "~/gamma", baseline: 3)
        gamma.launchBaselineWindowID = 5
        #expect(!AgentSessionStore.isPastBaseline(TabsModel.Tab(label: "claude", index: 3), of: gamma))
        #expect(AgentSessionStore.isPastBaseline(TabsModel.Tab(label: "claude", index: 4), of: gamma))
        // A launch that took no id baseline (the probe got none).
        let plain = launching(ws, "Gamma", cwd: "~/gamma", baseline: 3)
        #expect(!AgentSessionStore.isPastBaseline(TabsModel.Tab(label: "claude", index: 2, windowID: "@9"), of: plain))
        #expect(AgentSessionStore.isPastBaseline(TabsModel.Tab(label: "claude", index: 4, windowID: "@1"), of: plain))
        // No baseline yet: nothing is.
        var none = plain
        none.launchBaselineIndex = nil
        none.launchBaselineWindowID = nil
        #expect(!AgentSessionStore.isPastBaseline(TabsModel.Tab(label: "claude", index: 9, windowID: "@99"), of: none))
    }

    @Test("the launch baseline reads the highest index and window id")
    func parsesTabBaseline() {
        let b = AgentSessionEngine.parseTabBaseline("0 @0\n1 @7\n3 @2\n")
        #expect(b.index == 3 && b.windowID == 7)
        // An older tmux format, or junk: what's there.
        let old = AgentSessionEngine.parseTabBaseline("2\n5\nnope\n")
        #expect(old.index == 5 && old.windowID == nil)
        let empty = AgentSessionEngine.parseTabBaseline("")
        #expect(empty.index == nil && empty.windowID == nil)
        #expect(PaneTypeGuard.windowNumber("@12") == 12)
        for bad in [nil, "", "@", "12", "@1x", "@-1", "@\u{0661}"] as [String?] {
            #expect(PaneTypeGuard.windowNumber(bad) == nil)
        }
    }

    @Test("the guest roster's 11th column is the window id; older rosters have none")
    func rosterCarriesWindowID() {
        let line = ["2", "1", "claude", "", "/home/ubuntu/x", "", "", "", "X", "/home/ubuntu/x", "@14"]
        let tabs = UbuntuSandboxVM.parseRoster(line.joined(separator: "\t") + "\n"
            + ["0", "0", "bash"].joined(separator: "\t") + "\n"
            + ["1", "0", "bash", "", "", "", "", "", "", "", "garbage"].joined(separator: "\t"))
        #expect(tabs.map(\.index) == [0, 1, 2])
        #expect(tabs.map(\.windowID) == [nil, nil, "@14"])
    }

    private func roster(_ id: UUID, _ tabs: [TabsModel.Tab]) -> SessionListModel.VMEntry {
        let model = TabsModel()
        model.tabs = tabs
        model.rosterLive = true
        return SessionListModel.VMEntry(id: id, name: "ws", accentHex: "#000000", model: model)
    }

    private func launching(_ ws: UUID, _ title: String, cwd: String, baseline: Int) -> AgentSession {
        var s = AgentSession(profileID: ws, tool: .claude, title: title, cwd: cwd)
        s.launchingSince = Date()
        s.launchBaselineIndex = baseline
        s.launchDisplay = title
        return s
    }

    @Test("a session in a workspace with no window here binds and reads as live, not asleep")
    func headlessWorkspaceSessionIsLive() {
        let store = tempStore()
        let ws = UUID()
        let sb = launching(ws, "HVAC", cwd: "~/.bromure/rooms/hvac", baseline: 0)
        store.upsert(sb)
        let shell = TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu")
        let tab = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/.bromure/rooms/hvac",
                                display: "HVAC")
        let headless = roster(ws, [shell, tab])
        store.reconcile(entries: [headless])
        #expect(store.session(sb.id)?.windowIndex == 1)
        // No pane: the sidebar's entries don't carry it, the headless ones do.
        let model = SessionListModel()
        #expect(SessionHome.liveTab(for: store.session(sb.id)!, in: model) == nil)
        model.headlessEntries = [headless]
        model.profileRows = [SessionListModel.ProfileRow(id: ws, name: "Seclio", accentHex: "#000000",
                                                         state: .running, compromised: false)]
        #expect(SessionHome.rosterLive(for: ws, in: model))
        #expect(SessionHome.liveTab(for: store.session(sb.id)!, in: model)?.index == 1)
        // What woke a room's Switchboard into a second copy on every visit.
        #expect(SessionHome.bucket(for: store.session(sb.id)!, in: model) != .asleep)
    }

    @Test("two launches racing on one machine each bind their own tab",
          arguments: [false, true])
    func racingLaunchesDontSwapTabs(peerFirst: Bool) {
        let store = tempStore()
        let ws = UUID()
        // A notice resumes a sleeping peer while the user starts a new
        // session: both wait past the same baseline, and the new session's
        // tab is the one that shows up first. Whichever the store walks
        // first, neither may take the other's tab.
        let peer = launching(ws, "Wago", cwd: "~/wago", baseline: 0)
        let fresh = launching(ws, "hello", cwd: "~/hello-260924-1003", baseline: 0)
        for s in peerFirst ? [fresh, peer] : [peer, fresh] { store.upsert(s) }
        let shell = TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu")
        let helloTab = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/hello-260924-1003",
                                     display: "hello")
        store.reconcile(entries: [roster(ws, [shell, helloTab])])
        #expect(store.session(peer.id)?.windowIndex == nil)
        #expect(store.session(fresh.id)?.windowIndex == 1)
        let wagoTab = TabsModel.Tab(label: "claude", index: 2, cwd: "/home/ubuntu/wago", display: "Wago")
        store.reconcile(entries: [roster(ws, [shell, helloTab, wagoTab])])
        #expect(store.session(peer.id)?.windowIndex == 2)
        #expect(store.session(fresh.id)?.windowIndex == 1)
        #expect(store.sessions.count == 2)
    }

    @Test("a tab not named yet waits while another launch is pending, and isn't adopted")
    func unnamedTabWaitsForItsLaunch() {
        let store = tempStore()
        let ws = UUID()
        let a = launching(ws, "Wago", cwd: "~/wago", baseline: 0)
        let b = launching(ws, "hello", cwd: "~/hello", baseline: 0)
        store.upsert(a)
        store.upsert(b)
        let shell = TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu")
        // Caught between new-window and set-option: no @display yet.
        let early = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/hello")
        store.reconcile(entries: [roster(ws, [shell, early])])
        #expect(store.sessions.count == 2)
        #expect(store.sessions.allSatisfy { $0.windowIndex == nil })
        // Named on the next tick: it goes to its own launch.
        let named = TabsModel.Tab(label: "claude", index: 1, cwd: "/home/ubuntu/hello", display: "hello")
        store.reconcile(entries: [roster(ws, [shell, named])])
        #expect(store.session(b.id)?.windowIndex == 1)
        #expect(store.session(a.id)?.windowIndex == nil)

        // A lone launch still takes an unnamed agent tab (a guest that
        // never names it).
        let solo = tempStore()
        let s = launching(ws, "Lux", cwd: "~/lux", baseline: 0)
        solo.upsert(s)
        solo.reconcile(entries: [roster(ws, [shell, early])])
        #expect(solo.session(s.id)?.windowIndex == 1)
    }

    @Test("a binding from an earlier guest boot is dropped, not trusted")
    func staleBootUnbinds() {
        let store = tempStore()
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Wago", cwd: "~/wago", windowIndex: 2)
        s.launchDisplay = "Wago"
        store.upsert(s)
        // First probe: the binding takes this boot.
        #expect(store.checkBoot(s.id, bootID: "boot-a"))
        #expect(store.session(s.id)?.bootID == "boot-a")
        #expect(store.checkBoot(s.id, bootID: "boot-a"))
        #expect(store.session(s.id)?.windowIndex == 2)
        // The machine booted fresh: index 2 is whatever opened since.
        #expect(!store.checkBoot(s.id, bootID: "boot-b"))
        #expect(store.session(s.id)?.windowIndex == nil)
        #expect(store.session(s.id)?.endedAt != nil)
        // Rebound (a resume's tab): the stamp starts over.
        store.reconcile(entries: [roster(ws, [
            TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu"),
            TabsModel.Tab(label: "claude", index: 3, cwd: "/home/ubuntu/wago", display: "Wago")])])
        #expect(store.session(s.id)?.windowIndex == 3)
        #expect(store.session(s.id)?.bootID == nil)
    }

    @Test("a resume that boots the machine fresh unbinds the session but never calls it finished")
    func resumeFreshBootIsNotFinished() {
        let store = tempStore()
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Wago", cwd: "~/wago", windowIndex: 2)
        s.launchDisplay = "Wago"
        s.bootID = "boot-a"
        store.upsert(s)
        // The resume marks it under way before it wakes the machine…
        store.mutate(s.id) { $0.launchingSince = Date(); $0.launchBaselineIndex = nil }
        // …and the machine came back from a fresh boot.
        #expect(!store.checkBoot(s.id, bootID: "boot-b"))
        let after = store.session(s.id)!
        #expect(after.windowIndex == nil)
        #expect(after.endedAt == nil)
        #expect(!after.hasEnded)
        let model = SessionListModel()
        model.profileRows = [SessionListModel.ProfileRow(id: ws, name: "Daily", accentHex: "#000000",
                                                         state: .suspended, compromised: false)]
        #expect(SessionHome.bucket(for: after, in: model) == .working)
        #expect(SessionHome.statusLine(for: after, in: model) == "Waking up…")
        // The tab missing from the new boot's roster doesn't end it either.
        let t0 = Date()
        store.reconcile(entries: [roster(ws, [TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu")])], now: t0)
        store.reconcile(entries: [roster(ws, [TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu")])],
                        now: t0.addingTimeInterval(AgentSessionStore.missingGrace + 1))
        #expect(store.session(s.id)?.endedAt == nil)
    }

    @Test("an ended session that can be resumed reads Paused; just relaunched reads Starting")
    func pausedVocabulary() {
        let store = tempStore()
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~/lux")
        s.endedAt = Date()
        store.upsert(s)
        let model = SessionListModel()
        #expect(SessionHome.bucket(for: s, in: model) == .ended)
        #expect(SessionHome.statusLine(for: s, in: model) == "Paused")
        #expect(SessionBucket.ended.title == SessionBucket.asleep.title)
        // Relaunched a moment ago, no probe verdict yet: starting, whatever
        // the tab's label says; a verdict (or time) ends that.
        var r = AgentSession(profileID: ws, tool: .claude, title: "Lux", cwd: "~/lux", windowIndex: 1)
        r.resumedAt = Date()
        #expect(SessionHome.isStartingUp(r))
        r.agentAlive = true
        #expect(!SessionHome.isStartingUp(r))
        r.agentAlive = nil
        #expect(!SessionHome.isStartingUp(r, now: Date().addingTimeInterval(SessionHome.startingGrace + 1)))
    }

    @Test("Kimi between turns reads Ready; while its journal says a turn runs, Working")
    func kimiTurnFromTranscript() {
        let store = tempStore()
        let ws = UUID()
        var s = AgentSession(profileID: ws, tool: .kimi, title: "Hello", cwd: "~/hello", windowIndex: 1)
        s.agentAlive = true
        store.upsert(s)
        let tab = TabsModel.Tab(label: "kimi", index: 1, cwd: "/home/ubuntu/hello")
        let model = SessionListModel()
        model.headlessEntries = [roster(ws, [TabsModel.Tab(label: "bash", index: 0, cwd: "/home/ubuntu"), tab])]
        model.profileRows = [SessionListModel.ProfileRow(id: ws, name: "QA", accentHex: "#000000",
                                                         state: .running, compromised: false)]
        // Alive, hooks idle: Ready — not Finished.
        #expect(SessionHome.bucket(for: store.session(s.id)!, in: model) == .idle)
        store.setTranscriptWorking(s.id, true)
        #expect(SessionHome.bucket(for: store.session(s.id)!, in: model) == .working)
        store.setTranscriptWorking(s.id, false)
        #expect(SessionHome.bucket(for: store.session(s.id)!, in: model) == .idle)
    }

    @Test("the liveness probe's boot line parses and doesn't read as a window")
    func probeBootLine() {
        let out = "boot\t6f1c2d3e-aaaa-bbbb-cccc-0123456789ab\n2\tclaude\t\tWago\n"
        #expect(AgentSessionEngine.parseBootID(out) == "6f1c2d3e-aaaa-bbbb-cccc-0123456789ab")
        #expect(AgentSessionEngine.parseProbe(out).map(\.index) == [2])
        #expect(AgentSessionEngine.parseBootID("boot\t\n2\tclaude\t\t\n") == nil)
        #expect(AgentSessionEngine.parseBootID("2\tclaude\t\t\n") == nil)
    }

    @Test("the liveness probe is valid shell, all windows or one")
    func probeCommandParses() throws {
        for window in ["", "3"] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = ["-n", "-c", AgentSessionEngine.probeCommand(window: window)]
            let err = Pipe(); proc.standardError = err
            try proc.run()
            let diag = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0, "bash -n: \(diag)")
        }
    }
}

@Suite("Agent dying as it starts")
struct EarlyExitReasonTests {
    @Test("The agent's own words before the launcher's exit line")
    func agentSaid() {
        let screen = """
        [bromure-ac] starting claude in worktree…
        No conversation found to continue
        \u{1b}[31m[bromure-ac] claude exited with status 1\u{1b}[0m
        ubuntu@claudedev:~/claude-260926-1717$
        """
        #expect(AgentSessionEngine.earlyExitReason(screen, tool: "claude") == "No conversation found to continue")
    }

    @Test("Nothing said: the exit line itself")
    func silent() {
        let screen = "[bromure-ac] starting codex in worktree…\n[bromure-ac] codex exited with status 2\n$ "
        #expect(AgentSessionEngine.earlyExitReason(screen, tool: "codex") == "codex exited with status 2")
    }

    @Test("Any agent when none is named; color remnants stripped")
    func anyTool() {
        let screen = "No model configured\n33[31m[bromure-ac] kimi exited with status 1[0m\n$ "
        #expect(AgentSessionEngine.earlyExitReason(screen) == "No model configured")
        #expect(AgentSessionEngine.earlyExitReason("33[31m[bromure-ac] grok exited with status 3[0m") == "grok exited with status 3")
    }

    @Test("Still running, or another tool's line: no verdict")
    func running() {
        #expect(AgentSessionEngine.earlyExitReason("[bromure-ac] starting claude in worktree…\n╭─ Claude Code", tool: "claude") == nil)
        #expect(AgentSessionEngine.earlyExitReason("[bromure-ac] kimi exited with status 1", tool: "claude") == nil)
    }
}

@Suite("Nicknames: taken, and taken back from an archived session")
@MainActor
struct NicknameReclaimTests {
    private func store() -> AgentSessionStore {
        AgentSessionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("sessions-\(UUID().uuidString).json"))
    }

    @Test("A live session's name is refused, with who holds it")
    func liveRefused() {
        let st = store(); let ws = UUID()
        let a = AgentSession(profileID: ws, tool: .claude, title: "Vision", cwd: "~/a")
        let b = AgentSession(profileID: ws, tool: .claude, title: "Other", cwd: "~/b")
        st.upsert(a); st.upsert(b)
        #expect(st.setNickname(a.id, "vis") == nil)
        guard case .refused(let why) = st.checkNickname(b.id, "@vis") else { Issue.record("expected refused"); return }
        #expect(why.contains("Vision"))
        #expect(st.setNickname(b.id, "vis", reclaim: true) != nil)   // no taking from a live one
        #expect(st.session(a.id)?.nickname == "vis")
    }

    @Test("An archived session's name is offered back, and moves only on yes")
    func archivedReclaimed() {
        let st = store(); let ws = UUID()
        let a = AgentSession(profileID: ws, tool: .claude, title: "Old vision", cwd: "~/a")
        let b = AgentSession(profileID: ws, tool: .claude, title: "New", cwd: "~/b")
        st.upsert(a); st.upsert(b)
        #expect(st.setNickname(a.id, "vis") == nil)
        st.setArchived(a.id, true)
        guard case .reclaim(let q) = st.checkNickname(b.id, "vis") else { Issue.record("expected reclaim"); return }
        #expect(q.contains("Old vision") && q.contains("@vis"))
        #expect(st.setNickname(b.id, "vis") != nil)                    // not without the yes
        #expect(st.session(a.id)?.nickname == "vis")
        #expect(st.setNickname(b.id, "vis", reclaim: true) == nil)
        #expect(st.session(b.id)?.nickname == "vis")
        #expect(st.session(a.id)?.nickname == nil)
        #expect(st.checkNickname(a.id, "other") == .ok)
    }
}
