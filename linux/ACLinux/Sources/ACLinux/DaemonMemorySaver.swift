import Foundation
import NIOConcurrencyHelpers

/// Memory saver on a Linux server (MemorySaver.swift; macOS:
/// MemorySaverMonitor): every `checkEvery`, each running workspace with the
/// setting on is looked at; one idle for `idleAfter` is shut down. Its idle
/// sessions are marked `restingIdle` first, so they read Ready while it is
/// off; their next message boots it (AgentSessionEngine.ensureUp).
///
/// A server has no window of its own: nothing is ever on screen here, as on
/// a Mac whose window doesn't show the workspace. A fat client keeps a
/// workspace up through what it does in it (a message, an attached terminal
/// in use), as it does on a Mac server.
@MainActor
final class LinuxMemorySaver {
    static var shared: LinuxMemorySaver?

    /// What the daemon's actor reads without a hop here: /vms' idle fields,
    /// the workspace rows' run state, the session host's `workspaceStopping`.
    struct Shared {
        /// When each workspace was last seen busy, and why (for the log).
        var lastBusy: [UUID: Date] = [:]
        var lastReason: [UUID: String] = [:]
        var shuttingDown: Set<UUID> = []
        /// Files being copied into the workspaces (Daemon.guestFileOp).
        var copies = MemorySaver.Copies()
    }
    nonisolated static let state = NIOLockedValueBox(Shared())

    private weak var daemon: Daemon?
    private var probing: Set<UUID> = []
    /// The guest's network byte counter at its last probe, and when.
    private var lastNet: [UUID: (bytes: UInt64, at: Date)] = [:]
    /// The vitals report each CPU reading came from (its file's date).
    private var lastVitals: [UUID: Date] = [:]
    private var loops: [Task<Void, Never>] = []

    // @port-skip linux-only: daemon wiring (macOS: MemorySaverMonitor.shared)
    init(daemon: Daemon) { self.daemon = daemon }

    /// The check every `checkEvery`, and the CPU as each vitals report
    /// brings it (agentd writes one every 1.5 s; macOS: onVMStats).
    // partial: two Task loops (RunLoop.main never runs in the daemon); the CPU from vmstat.txt as agentd rewrites it
    // @port MemorySaverMonitor.start(_: ACAppDelegate) h=53110ca49e8c65c9 @af92f1cc0
    func start() {
        loops.forEach { $0.cancel() }
        loops = [
            Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(MemorySaver.checkEvery))
                    await self?.tick()
                }
            },
            Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(1500))
                    self?.readVitals()
                }
            },
        ]
    }

    /// Something ran in workspace `id` just now.
    // @port MemorySaverMonitor.noteBusy(_: Profile.ID, _: String) h=e019881fbddbcf4f @af92f1cc0
    func noteBusy(_ id: UUID, _ why: String) {
        Self.state.withLockedValue {
            $0.lastBusy[id] = Date()
            $0.lastReason[id] = why
        }
    }

    /// One op of a file copy into `id` begins, or is over (guestFileOp, on
    /// the daemon's actor).
    // @port-skip linux-only: MemorySaverMonitor.copies is reached directly on macOS; the daemon's actor goes through the lock
    nonisolated static func noteCopy(_ id: UUID, _ copy: (path: String, more: Bool), done: Bool) {
        state.withLockedValue {
            if done { $0.copies.end(id, copy.path, more: copy.more) } else { $0.copies.begin(id, copy.path) }
            $0.lastBusy[id] = Date()
            $0.lastReason[id] = MemorySaver.Copies.why
        }
    }
    // @port-skip linux-only: MemorySaverMonitor.copies.isCopying behind the lock
    nonisolated static func isCopying(_ id: UUID) -> Bool { state.withLockedValue { $0.copies.isCopying(id) } }

    /// The guest's CPU, as each vitals report brings it.
    // @port MemorySaverMonitor.noteCPU(_: Profile.ID, _: Double) h=d98027a683f280bc @5fcf2b0dd
    func noteCPU(_ id: UUID, _ cpu: Double) {
        if cpu >= MemorySaver.busyCPUPercent { noteBusy(id, "CPU \(MemorySaver.whole(cpu)) %") }
    }

    /// Seconds workspace `id` has been idle (nil: not watched).
    // @port MemorySaverMonitor.idleSeconds(_: Profile.ID) h=bbbbea8b4168db60 @af92f1cc0
    nonisolated static func idleSeconds(_ id: UUID) -> Int? {
        state.withLockedValue { $0.lastBusy[id] }.map { Int(Date().timeIntervalSince($0)) }
    }
    // @port MemorySaverMonitor.busyReason(_: Profile.ID) h=cbc8647930db7d2b @af92f1cc0
    nonisolated static func busyReason(_ id: UUID) -> String? { state.withLockedValue { $0.lastReason[id] } }
    /// Shutting workspace `id` down right now.
    // @port MemorySaverMonitor.isShuttingDown(_: Profile.ID) h=f187eae70e954092 @af92f1cc0
    nonisolated static func isShuttingDown(_ id: UUID) -> Bool { state.withLockedValue { $0.shuttingDown.contains(id) } }

    /// Whether a window shows workspace `id`: a server has none, so never
    /// (macOS: its own window or the main window's stage).
    // partial: no window on a server
    // @port ACAppDelegate.workspaceOnScreen(_: Profile.ID) h=f8ec64ceb4f9321d @d31a9a9c4
    nonisolated static func workspaceOnScreen(_ id: UUID) -> Bool { false }

    /// Each running workspace's vitals report, read once per report.
    // partial: vmstat.txt read as agentd rewrites it (every 1.5 s), its cpu to noteCPU
    // @port ACAppDelegate.wireSandboxCallbacks(_: UbuntuSandboxVM) / sandbox.onVMStats h=5c37eee0a8d9eaf6 @0c733b453
    private func readVitals() {
        guard let host = LinuxSessionHost.shared else { return }
        for id in LinuxSessionHost.running.withLockedValue({ $0 }) {
            let path = host.stateDir + "/vms/" + id.uuidString.lowercased() + "/outbox/vmstat.txt"
            guard let at = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                  at != lastVitals[id], let raw = GuestOutbox.read(path) else { continue }
            lastVitals[id] = at
            if case .number(let cpu)? = GuestOutbox.vitalsJSON(raw)["cpu"] { noteCPU(id, cpu) }
        }
    }

    // partial: the workspaces and their state from the daemon (Daemon.memorySaverViews); no window ever shows one
    // @port MemorySaverMonitor.tick() h=c862fdf360b79d35 @a6840e281
    func tick() async {
        guard let daemon else { return }
        let views = await daemon.memorySaverViews()
        let running = Set(views.map(\.id))
        Self.state.withLockedValue { s in
            for id in s.lastBusy.keys where !running.contains(id) { s.lastBusy[id] = nil; s.lastReason[id] = nil }
            s.copies.keep(only: running)
        }
        for id in lastNet.keys where !running.contains(id) { lastNet[id] = nil }
        for id in lastVitals.keys where !running.contains(id) { lastVitals[id] = nil }
        RemoteViewers.shared.keep(only: running)
        let store = SessionStores.shared?.sessions
        for v in views {
            let id = v.id
            // Up again: its sessions are live, no longer resting.
            if !v.stopping, !Self.isShuttingDown(id), let store {
                // Not mid-launch: a wake stays quiet until its chat is up.
                for r in store.sessions where r.profileID == id && r.restingIdle == true && !r.isLaunching {
                    store.mutate(r.id) { $0.restingIdle = nil }
                    SessionHome.quietEcho[r.id] = nil
                }
            }
            guard v.watched, !Self.isShuttingDown(id) else {
                noteBusy(id, "not watched")
                continue
            }
            if Self.state.withLockedValue({ $0.lastBusy[id] }) == nil { noteBusy(id, "booted") }
            if let typed = TerminalAttaches.shared.lastInput(id.uuidString) {
                Self.state.withLockedValue { s in
                    if typed > (s.lastBusy[id] ?? .distantPast) {
                        s.lastBusy[id] = typed; s.lastReason[id] = "typing in a terminal"
                    }
                }
            }
            if let why = busyNow(v) {
                noteBusy(id, why)
                // Traffic is measured afresh once it's quiet: a rate averaged
                // over a busy stretch would hide what runs now. The clock's
                // 30 s leave room for two readings before a shutdown.
                lastNet[id] = nil
                continue
            }
            guard !probing.contains(id) else { continue }
            probing.insert(id)
            Task { @MainActor in
                defer { self.probing.remove(id) }
                let busy: [String]
                do {
                    let out = try await daemon.guestExec(profileID: id, command: MemorySaver.probeCommand, timeout: 15)
                    busy = MemorySaver.busyPrograms(MemorySaver.parse(out), mcpLaunchers: v.mcpLaunchers)
                    // Traffic since the last probe: a download, an upload, a
                    // stream — whoever's behind it (an agent's own child too).
                    if let bytes = MemorySaver.netBytes(out) {
                        let now = Date()
                        if let prev = self.lastNet[id],
                           let rate = MemorySaver.netRate(from: prev.bytes, to: bytes,
                                                          seconds: now.timeIntervalSince(prev.at)),
                           rate >= MemorySaver.busyNetBytesPerSecond {
                            self.noteBusy(id, "network: \(MemorySaver.whole(rate / 1024)) KB/s")
                        }
                        self.lastNet[id] = (bytes, now)
                    }
                } catch {
                    self.noteBusy(id, "probe failed")
                    return
                }
                if !busy.isEmpty {
                    self.noteBusy(id, "running: " + busy.prefix(4).joined(separator: ", "))
                    return
                }
                guard let since = Self.state.withLockedValue({ $0.lastBusy[id] }),
                      Date().timeIntervalSince(since) >= MemorySaver.idleAfter else { return }
                await self.shutDown(id)
            }
        }
    }

    // @port MemorySaverMonitor.busyNow(_: Profile.ID, _: RunningSession, _: ACAppDelegate) h=aba7401245407e16 @a6840e281
    private func busyNow(_ v: Daemon.MemorySaverView) -> String? {
        Self.isCopying(v.id) ? MemorySaver.Copies.why : MemorySaver.busyReason(snapshot(v))
    }

    // partial: onScreen is always false (a server has no window); the agents' statuses are the session host's, by live tab
    // @port MemorySaverMonitor.snapshot(_: Profile.ID, _: RunningSession, _: ACAppDelegate) h=8f61f69e5e956671 @b21d77828
    private func snapshot(_ v: Daemon.MemorySaverView) -> MemorySaver.Snapshot {
        let sessions = SessionStores.shared?.sessions.sessions ?? []
        return MemorySaver.Snapshot(
            onScreen: Self.workspaceOnScreen(v.id),
            remoteViewer: RemoteViewers.shared.watching(v.id, within: MemorySaver.remoteViewerFresh),
            terminalAttached: TerminalAttaches.shared.count(v.id.uuidString) > 0,
            sessionLaunching: sessions.contains { $0.profileID == v.id && $0.isLaunching },
            // A message owed, or an agent update under way there.
            messageOwed: (SessionStores.shared?.delegationEngine?.holdsWorkspaceAwake(v.id) ?? false)
                || (LinuxSessionHost.shared?.agentUpdater?.updating.contains(v.id) ?? false),
            switchboardHere: MemorySaver.runsSwitchboard(v.id, in: sessions),
            taskChecked: SessionStores.shared?.codingTasks.checksWork(in: v.id) ?? false,
            agentStatuses: LinuxSessionHost.shared?.liveAgentStatuses(v.id) ?? [],
            runningContainers: v.runningContainers)
    }

    // partial: the stop is the daemon's shutdown (deleteVM, 20 s grace); the session list refreshed through reconcileSessions
    // @port MemorySaverMonitor.shutDown(_: Profile.ID) h=37cd3b0391f8227f @a6840e281
    private func shutDown(_ id: UUID) async {
        // Looked at again after the probe's await: the setting may have been
        // turned off, a reboot or pause begun, a stop asked meanwhile.
        guard let daemon, let v = await daemon.memorySaverViews().first(where: { $0.id == id }),
              v.watched, !v.stopping, !Self.isShuttingDown(id) else { return }
        // Last look: a message may have started a turn since the probe.
        if let why = busyNow(v) { noteBusy(id, why); return }
        if let typed = TerminalAttaches.shared.lastInput(id.uuidString),
           Date().timeIntervalSince(typed) < MemorySaver.idleAfter {
            noteBusy(id, "typing in a terminal"); return
        }
        Self.state.withLockedValue { _ = $0.shuttingDown.insert(id) }
        refreshSessionList()   // its sessions read off from now (see the workspace rows' state)
        defer {
            Self.state.withLockedValue { _ = $0.shuttingDown.remove(id) }
            refreshSessionList()
        }
        let idle = Int(Date().timeIntervalSince(Self.state.withLockedValue { $0.lastBusy[id] } ?? Date()))
        AppLog.stamp("Memory saver: '\(v.name)' idle for \(idle) s — shutting it down")
        var rested: [UUID] = []
        if let store = SessionStores.shared?.sessions {
            for r in store.sessions where r.profileID == id && !r.hasEnded && !r.isArchived && r.restingIdle != true {
                store.mutate(r.id) { $0.restingIdle = true }
                rested.append(r.id)
            }
        }
        // The daemon looks once more on its own actor, right before the stop.
        guard await daemon.memorySaverShutDown(id) else {
            // Not stopped after all: its sessions aren't resting.
            if let store = SessionStores.shared?.sessions {
                for sid in rested { store.mutate(sid) { $0.restingIdle = nil } }
            }
            AppLog.stamp("Memory saver: '\(v.name)' no longer eligible — left up")
            noteBusy(id, "not watched")
            return
        }
        Self.state.withLockedValue { $0.lastBusy[id] = nil; $0.lastReason[id] = nil }
    }

    /// The session list and the fat clients' /state see the change now
    /// (macOS: refreshSidebar).
    // @port-skip linux-only: the daemon's refreshSidebar is reconcileSessions, and its clients' /state the mutation counter
    private func refreshSessionList() {
        LinuxSessionHost.shared?.reconcileSessions()
        StateGeneration.noteMutation()
    }
}

extension Daemon {
    /// A running workspace as Memory saver looks at it (macOS: its
    /// RunningSession).
    struct MemorySaverView: Sendable {
        let id: UUID
        let name: String
        /// Being stopped (a client's stop, a reboot's, a suspend's).
        let stopping: Bool
        /// The setting on, and the VM up and answering: not a cluster's
        /// machine, not being stopped or rebooted, not paused.
        let watched: Bool
        let runningContainers: Int
        /// Its stdio MCP servers' command lines (`MemorySaver.mcpLaunchers`).
        var mcpLaunchers: Set<String> = []
    }

    /// The running VMs that are workspaces, with what Memory saver needs.
    // @port-skip linux-only: the daemon's side of MemorySaverMonitor.tick's runningSessions walk
    func memorySaverViews() -> [MemorySaverView] {
        let profiles = Dictionary(profileStore.loadAll().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return live.keys.sorted().compactMap { key -> MemorySaverView? in
            guard let rec = registry.find(key), !rec.managed, rec.rescueFor == nil,
                  let id = UUID(uuidString: key), let p = profiles[id] else { return nil }
            let stoppingNow = stopping[key] != nil || suspending.contains(key) || pendingStops[key] != nil
            let watched = memorySaverWatches(key, rec, p)
            let docker = GuestOutboxReports.dockerContainers(GuestOutbox.read(vmDir(key) + "/outbox/docker.txt") ?? "")
            return MemorySaverView(id: id, name: p.name, stopping: stoppingNow, watched: watched,
                                   runningContainers: docker.filter { $0.state == "running" }.count,
                                   mcpLaunchers: MemorySaver.mcpLaunchers(p.mcpServers))
        }
    }

    /// Whether Memory saver may shut the workspace down now (its view's `watched`).
    // @port-skip linux-only: the daemon's state behind MemorySaverMonitor.tick's guard
    func memorySaverWatches(_ key: String, _ rec: VMRecord, _ p: Profile) -> Bool {
        Self.memorySaverWatches(
            setting: MemorySaver.watches(p, ephemeral: profileStore.isEphemeral(p)), cluster: rec.kube != nil, running: live[key] != nil && rec.state == .running,
            stopping: stopping[key] != nil || suspending.contains(key) || pendingStops[key] != nil,
            rebooting: rebooting.contains(key) || guestRebootIntents.contains(key),
            unresponsive: guestSilent.contains(key), paused: pauseHolds[key] != nil)
    }

    /// The rule itself: the setting on, the VM up and answering -- not a
    /// cluster's machine, not being stopped or rebooted, not held paused.
    // partial: over the daemon's state (no window; its pause holds and reboot intents added)
    // @port MemorySaverMonitor.watches(_: Profile.ID, _: RunningSession) h=014b2cb4a3e72848 @76cd16fbe
    static func memorySaverWatches(setting: Bool, cluster: Bool, running: Bool, stopping: Bool,
                                   rebooting: Bool, unresponsive: Bool, paused: Bool) -> Bool {
        setting && !cluster && running && !stopping && !rebooting && !unresponsive && !paused
    }

    /// Memory saver's stop: a shutdown, as a client's (macOS: stopSession(_, .shutdown)).
    /// Its eligibility looked at again here, on the daemon's actor with no
    /// await before the stop begins: whatever changed while the monitor
    /// probed (the setting off, a reboot, a pause, a stop, a file copy) is seen. False:
    /// not stopped.
    // @port-skip linux-only: the daemon's side of MemorySaverMonitor.shutDown's stopSession
    func memorySaverShutDown(_ id: UUID) async -> Bool {
        let key = id.uuidString.lowercased()
        guard let rec = registry.find(key), !rec.managed, rec.rescueFor == nil,
              let p = profileStore.loadAll().first(where: { $0.id == id }),
              memorySaverWatches(key, rec, p), !LinuxMemorySaver.isCopying(id) else { return false }
        _ = await deleteVM(rec, action: "shutdown")
        return true
    }

    /// Being stopped right now (a stop under way, or Memory saver's), for
    /// the session engine's wake (LinuxSessionHost.workspaceStopping).
    // @port-skip linux-only: published for LinuxSessionHost.workspaceStopping
    func publishStopping() {
        let ids = Set(stopping.keys.compactMap(UUID.init(uuidString:)))
        LinuxSessionHost.stoppingNow.withLockedValue { $0 = ids }
    }
}
