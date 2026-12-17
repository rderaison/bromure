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
    // @port ACAppDelegate.workspaceOnScreen(_: Profile.ID) h=46efd4d2672c187c @0c733b453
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
    // @port MemorySaverMonitor.tick() h=31c01af2bc52a890 @5fcf2b0dd
    func tick() async {
        guard let daemon else { return }
        let views = await daemon.memorySaverViews()
        let running = Set(views.map(\.id))
        Self.state.withLockedValue { s in
            for id in s.lastBusy.keys where !running.contains(id) { s.lastBusy[id] = nil; s.lastReason[id] = nil }
        }
        for id in lastNet.keys where !running.contains(id) { lastNet[id] = nil }
        for id in lastVitals.keys where !running.contains(id) { lastVitals[id] = nil }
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
            if let why = MemorySaver.busyReason(snapshot(v)) {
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
                    busy = MemorySaver.busyPrograms(MemorySaver.parse(out))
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

    // partial: onScreen is always false (a server has no window); the agents' statuses are the session host's, by live tab
    // @port MemorySaverMonitor.snapshot(_: Profile.ID, _: RunningSession, _: ACAppDelegate) h=c6f2ecc06884e90b @af92f1cc0
    private func snapshot(_ v: Daemon.MemorySaverView) -> MemorySaver.Snapshot {
        let sessions = SessionStores.shared?.sessions.sessions ?? []
        return MemorySaver.Snapshot(
            onScreen: Self.workspaceOnScreen(v.id),
            remoteViewer: TerminalAttaches.shared.count(v.id.uuidString) > 0
                && ConsolePresence.shared.remoteActive(within: MemorySaver.idleAfter),
            sessionLaunching: sessions.contains { $0.profileID == v.id && $0.isLaunching },
            switchboardHere: sessions.contains {
                $0.profileID == v.id && $0.isSwitchboard && !$0.hasEnded && !$0.isArchived },
            agentStatuses: LinuxSessionHost.shared?.liveAgentStatuses(v.id) ?? [],
            runningContainers: v.runningContainers)
    }

    // partial: the stop is the daemon's shutdown (deleteVM, 20 s grace); the session list refreshed through reconcileSessions
    // @port MemorySaverMonitor.shutDown(_: Profile.ID) h=56a4b5fb6eff88bb @af92f1cc0
    private func shutDown(_ id: UUID) async {
        guard let daemon, let v = await daemon.memorySaverViews().first(where: { $0.id == id }),
              v.watched, !v.stopping, !Self.isShuttingDown(id) else { return }
        // Last look: a message may have started a turn since the probe.
        if let why = MemorySaver.busyReason(snapshot(v)) { noteBusy(id, why); return }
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
        if let store = SessionStores.shared?.sessions {
            for r in store.sessions where r.profileID == id && !r.hasEnded && !r.isArchived {
                store.mutate(r.id) { $0.restingIdle = true }
            }
        }
        await daemon.memorySaverShutDown(id)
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
    }

    /// The running VMs that are workspaces, with what Memory saver needs.
    // @port-skip linux-only: the daemon's side of MemorySaverMonitor.tick's runningSessions walk
    func memorySaverViews() -> [MemorySaverView] {
        let profiles = Dictionary(profileStore.loadAll().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return live.keys.sorted().compactMap { key -> MemorySaverView? in
            guard let rec = registry.find(key), !rec.managed, rec.rescueFor == nil,
                  let id = UUID(uuidString: key), let p = profiles[id] else { return nil }
            let stoppingNow = stopping[key] != nil || suspending.contains(key) || pendingStops[key] != nil
            let watched = MemorySaver.watches(p, ephemeral: profileStore.isEphemeral(p)) && rec.kube == nil && !stoppingNow
                && !rebooting.contains(key) && !guestRebootIntents.contains(key)
                && !guestSilent.contains(key) && pauseHolds[key] == nil && rec.state == .running
            let docker = GuestOutboxReports.dockerContainers(GuestOutbox.read(vmDir(key) + "/outbox/docker.txt") ?? "")
            return MemorySaverView(id: id, name: p.name, stopping: stoppingNow, watched: watched,
                                   runningContainers: docker.filter { $0.state == "running" }.count)
        }
    }

    /// Memory saver's stop: a shutdown, as a client's (macOS: stopSession(_, .shutdown)).
    // @port-skip linux-only: the daemon's side of MemorySaverMonitor.shutDown's stopSession
    func memorySaverShutDown(_ id: UUID) async {
        guard let rec = registry.find(id.uuidString.lowercased()) else { return }
        // A `vm run --rm` workspace's stop deletes it (dropAbandonedEphemeral):
        // looked at again here, the marker may be newer than the last check.
        if let p = existingProfile(for: rec), !MemorySaver.watches(p, ephemeral: profileStore.isEphemeral(p)) { return }
        _ = await deleteVM(rec, action: "shutdown")
    }

    /// Being stopped right now (a stop under way, or Memory saver's), for
    /// the session engine's wake (LinuxSessionHost.workspaceStopping).
    // @port-skip linux-only: published for LinuxSessionHost.workspaceStopping
    func publishStopping() {
        let ids = Set(stopping.keys.compactMap(UUID.init(uuidString:)))
        LinuxSessionHost.stoppingNow.withLockedValue { $0 = ids }
    }
}
