import AppKit
import Foundation

/// Memory saver's clock (see `MemorySaver`): every `checkEvery`, each running
/// workspace with the setting on is looked at; one idle for `idleAfter` is
/// shut down. Its idle sessions are marked `restingIdle` first, so they read
/// Ready while it is off; their next message boots it.
@MainActor
final class MemorySaverMonitor {
    static let shared = MemorySaverMonitor()

    private weak var app: ACAppDelegate?
    private var timer: Timer?
    /// When each workspace was last seen busy, and why (for the log).
    private var lastBusy: [Profile.ID: Date] = [:]
    private var lastReason: [Profile.ID: String] = [:]
    private var probing: Set<Profile.ID> = []
    /// The guest's network byte counter at its last probe, and when.
    private var lastNet: [Profile.ID: (bytes: UInt64, at: Date)] = [:]
    private var shuttingDown: Set<Profile.ID> = []

    func start(_ app: ACAppDelegate) {
        self.app = app
        timer?.invalidate()
        let t = Timer(timeInterval: MemorySaver.checkEvery, repeats: true) { _ in
            MainActor.assumeIsolated { MemorySaverMonitor.shared.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Something ran in workspace `id` just now.
    func noteBusy(_ id: Profile.ID, _ why: String) {
        lastBusy[id] = Date()
        lastReason[id] = why
    }

    /// Files on their way into each workspace, by the guest path being
    /// filled: the requests running now, and until when a next one is
    /// expected.
    private var copies: [Profile.ID: [String: (running: Int, until: Date)]] = [:]
    /// How long the next piece may take to get here: over a slow link that's
    /// longer than the idle limit, and so are a dropped link's retries.
    static let nextPiece: TimeInterval = 5 * 60

    /// A piece of `path` is being written (or a folder unpacked) in `id`;
    /// `endCopy` says it's done. `more`: another may follow it.
    func beginCopy(_ id: Profile.ID, _ path: String) {
        copies[id, default: [:]][path, default: (0, .distantPast)].running += 1
        noteBusy(id, "a file is being copied")
    }
    func endCopy(_ id: Profile.ID, _ path: String, more: Bool) {
        guard var c = copies[id]?[path] else { return }
        c.running -= 1
        c.until = more ? Date().addingTimeInterval(Self.nextPiece) : .distantPast
        copies[id]?[path] = c.running > 0 || more ? c : nil
        noteBusy(id, "a file is being copied")
    }
    func isCopying(_ id: Profile.ID, now: Date = Date()) -> Bool {
        copies[id]?.values.contains { $0.running > 0 || $0.until > now } ?? false
    }

    /// The guest's CPU, as each vitals report brings it.
    func noteCPU(_ id: Profile.ID, _ cpu: Double) {
        if cpu >= MemorySaver.busyCPUPercent { noteBusy(id, "CPU \(MemorySaver.whole(cpu)) %") }
    }

    /// Seconds workspace `id` has been idle (nil: not watched).
    func idleSeconds(_ id: Profile.ID) -> Int? {
        lastBusy[id].map { Int(Date().timeIntervalSince($0)) }
    }
    func busyReason(_ id: Profile.ID) -> String? { lastReason[id] }
    /// Shutting workspace `id` down right now.
    func isShuttingDown(_ id: Profile.ID) -> Bool { shuttingDown.contains(id) }

    func tick() {
        guard let app else { return }
        let store = app.agentSessionEngine.store
        for id in Array(lastBusy.keys) where app.runningSessions[id] == nil {
            lastBusy[id] = nil; lastReason[id] = nil
        }
        for id in Array(copies.keys) where app.runningSessions[id] == nil { copies[id] = nil }
        for id in Array(lastNet.keys) where app.runningSessions[id] == nil { lastNet[id] = nil }
        RemoteViewers.shared.keep(only: Set(app.runningSessions.keys))
        for (id, s) in app.runningSessions {
            // Up again: its sessions are live, no longer resting.
            if !s.stopping, !shuttingDown.contains(id) {
                // Not mid-launch: a wake stays quiet until its chat is up.
                for r in store.sessions where r.profileID == id && r.restingIdle == true && !r.isLaunching {
                    store.mutate(r.id) { $0.restingIdle = nil }
                    SessionHome.quietEcho[r.id] = nil
                }
            }
            guard watches(id, s) else {
                noteBusy(id, "not watched")
                continue
            }
            if lastBusy[id] == nil { noteBusy(id, "booted") }
            if let typed = TerminalAttaches.shared.lastInput(id.uuidString),
               typed > (lastBusy[id] ?? .distantPast) {
                lastBusy[id] = typed; lastReason[id] = "typing in a terminal"
            }
            if let why = busyNow(id, s, app) {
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
                    let out = try await app.guestExec(profileID: id, command: MemorySaver.probeCommand, timeout: 15)
                    busy = MemorySaver.busyPrograms(MemorySaver.parse(out),
                                                    mcpLaunchers: MemorySaver.mcpLaunchers(s.profile.mcpServers))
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
                guard let since = self.lastBusy[id],
                      Date().timeIntervalSince(since) >= MemorySaver.idleAfter else { return }
                await self.shutDown(id)
            }
        }
    }

    private func busyNow(_ id: Profile.ID, _ s: RunningSession, _ app: ACAppDelegate) -> String? {
        isCopying(id) ? "a file is being copied" : MemorySaver.busyReason(snapshot(id, s, app))
    }

    private func snapshot(_ id: Profile.ID, _ s: RunningSession, _ app: ACAppDelegate) -> MemorySaver.Snapshot {
        let live = Set(s.tabs.map(\.index))
        return MemorySaver.Snapshot(
            onScreen: app.workspaceOnScreen(id),
            remoteViewer: RemoteViewers.shared.watching(id, within: MemorySaver.remoteViewerFresh),
            terminalAttached: TerminalAttaches.shared.count(id.uuidString) > 0,
            sessionLaunching: app.agentSessionEngine.store.sessions.contains { $0.profileID == id && $0.isLaunching },
            messageOwed: app.delegationEngine.holdsWorkspaceAwake(id) || app.agentUpdater.updating.contains(id),
            switchboardHere: MemorySaver.runsSwitchboard(id, in: app.agentSessionEngine.store.sessions),
            agentStatuses: s.agentStatus.filter { live.contains($0.key) }.map(\.value),
            runningContainers: s.dockerContainers.filter { $0.state == "running" }.count)
    }

    /// Memory saver may shut workspace `id` down: the setting on, not a
    /// `vm run --rm` workspace (its stop deletes it), the VM up and
    /// answering, not a cluster's machine, not being stopped or rebooted.
    private func watches(_ id: Profile.ID, _ s: RunningSession) -> Bool {
        guard let app else { return false }
        return MemorySaver.watches(s.profile, ephemeral: app.isEphemeralWorkspace(s.profile))
            && s.kubeClusterID == nil && !s.stopping
            && !s.rebootRequested && !s.guestUnresponsive
            && s.sandbox.vm?.state == .running && !shuttingDown.contains(id)
    }

    private func shutDown(_ id: Profile.ID) async {
        // The whole rule again after the probe's await: the setting may have
        // been turned off, a reboot begun or the guest gone silent meanwhile.
        // From here to the stop nothing awaits.
        guard let app, let s = app.runningSessions[id], watches(id, s) else { return }
        // Last look: a message may have started a turn since the probe.
        if let why = busyNow(id, s, app) { noteBusy(id, why); return }
        if let typed = TerminalAttaches.shared.lastInput(id.uuidString),
           Date().timeIntervalSince(typed) < MemorySaver.idleAfter {
            noteBusy(id, "typing in a terminal"); return
        }
        shuttingDown.insert(id)
        app.refreshSidebar()   // its sessions read off from now (see runState)
        defer { shuttingDown.remove(id); app.refreshSidebar() }
        let idle = Int(Date().timeIntervalSince(lastBusy[id] ?? Date()))
        AppLog.stamp("Memory saver: '\(s.profile.name)' idle for \(idle) s — shutting it down")
        let store = app.agentSessionEngine.store
        for r in store.sessions where r.profileID == id && !r.hasEnded && !r.isArchived {
            store.mutate(r.id) { $0.restingIdle = true }
        }
        await app.stopSession(id, action: .shutdown)
        lastBusy[id] = nil; lastReason[id] = nil
    }
}
