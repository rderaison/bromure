import Foundation

/// The offer to bring back what went down with the server (macOS:
/// LaunchRestore.swift's crash half over RunningJournal). The workspaces'
/// VMs outlive a daemon restarted under systemd (adoptRunning takes them
/// back), so what is left is what a power cut, a kernel panic or a daemon
/// without its fd store took: records still `running` whose VM can't be
/// taken back. A daemon that stops cleanly leaves none; one asked to stop
/// (SIGTERM, SIGINT, SIGHUP) but killed before it was done (the unit's
/// TimeoutStopSec, a `kill -9`) leaves some, and a note that it was
/// no crash.
///
/// The registry is the running journal. What adoption finds goes into
/// macOS's `crashed.json` (in the state dir), which stays there until a
/// client is connected to ask: a server has no window, and the daemon may
/// restart again before anyone looks.
extension Daemon {
    /// The crash file's directory, this daemon's alone.
    // @port-skip linux-only: RunningJournal.defaultDirectory, in the state dir
    nonisolated var runningJournalDir: URL {
        URL(fileURLWithPath: config.stateDir + "/running", isDirectory: true)
    }

    // @port-skip linux-only: the stop note's path (macOS removes its journal at a signal; here the records must stay, for the next start to end their VMs)
    nonisolated var stopAskedFile: String { runningJournalDir.path + "/stop-asked" }

    /// A stop was asked for: the workspaces it leaves behind, if it's cut
    /// short, aren't offered at the next start (macOS: the signal handler
    /// removes the journal).
    // @port-skip linux-only: RunningJournal.remove, as a note beside the registry
    nonisolated func noteStopAsked() {
        try? FileManager.default.createDirectory(atPath: runningJournalDir.path, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: stopAskedFile, contents: nil)
    }

    // @port-skip linux-only: see noteStopAsked
    nonisolated func wasStopAsked() -> Bool { FileManager.default.fileExists(atPath: stopAskedFile) }

    // @port-skip linux-only: see noteStopAsked
    nonisolated func forgetStopAsked() { try? FileManager.default.removeItem(atPath: stopAskedFile) }

    /// What a record not taken back is offered as: a workspace (a cluster's
    /// machine comes back with its cluster, a sign-in's is over).
    // partial: read from the registry's running records at the next start, not rewritten at each start and stop
    // @port ACAppDelegate.journalRunningWorkspacesSoon() h=dbf78694560a2b6a @45993dbcc
    static func crashEntry(_ rec: VMRecord) -> RunningJournal.Entry? {
        guard !rec.managed, rec.kube == nil, rec.registration != true, rec.rescueFor == nil,
              let id = UUID(uuidString: rec.id) else { return nil }
        return .init(profileID: id, name: rec.name)
    }

    /// The journals in the state dir merged into the crash file: one daemon
    /// per state dir, so any found at its start is a dead one's.
    // @port-skip linux-only: RunningJournal.adoptOrphans, with no other process to spare
    nonisolated func adoptRunningJournals() {
        RunningJournal.adoptOrphans(in: runningJournalDir, isAlive: { _ in false })
    }

    /// Those of `crashed` still worth offering: there, stopped, and not
    /// started since `since` (by hand, or at login).
    // @port-skip linux-only: offerCrashRestore's filter, over the registry
    func crashedToOffer(_ crashed: [RunningJournal.Entry], since: Date) -> [RunningJournal.Entry] {
        crashed.compactMap { e in
            let key = e.profileID.uuidString.lowercased()
            guard let rec = registry.find(key), let p = existingProfile(for: rec), rec.state == .stopped,
                  live[key] == nil, !starting.contains(key),
                  rec.bootedAt.map({ $0 <= since }) ?? true else { return nil }
            return .init(profileID: e.profileID, name: p.name)
        }
    }

    // @port-skip linux-only: offerCrashRestore's alert buttons, for the broker
    static var crashRestoreButtons: [String] {
        [NSLocalizedString("Restore Workspaces", comment: "crash restore alert button"),
         NSLocalizedString("Not Now", comment: "crash restore alert button")]
    }

    /// The question, as macOS's alert words it.
    // @port-skip linux-only: offerCrashRestore's alert text, for the broker
    static func crashRestoreQuestion(_ list: [RunningJournal.Entry]) -> (title: String, message: String) {
        (NSLocalizedString("Bromure quit unexpectedly", comment: "crash restore alert title"),
         String(format: NSLocalizedString(
            "These workspaces were running: %@.\n\nStart them again? They come back as they were: no image update is offered or applied while they start.",
            comment: "crash restore alert: the workspaces that were running"),
                list.map(\.name).joined(separator: ", ")))
    }

    /// At the daemon's start: asked once a client is there (nobody to ask
    /// yet, or the client gone before an answer: asked again when one is).
    /// Returns once declined, or the restore is over.
    // partial: asked through the client (PendingPromptBroker); on macOS the headless agent leaves the question to the app
    // @port ACAppDelegate.offerCrashRestore(_: [RunningJournal.Entry]) h=3a4bf04c94c8b006 @45993dbcc
    func offerCrashRestore(every poll: Duration = .seconds(5)) async {
        let dir = runningJournalDir
        let file = RunningJournal.crashedURL(in: dir).path
        while !Task.isCancelled {
            guard let at = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            else { return }
            guard PendingPromptBroker.hasLiveListener() else {
                try? await Task.sleep(for: poll)
                continue
            }
            let list = crashedToOffer(RunningJournal.takeCrashed(in: dir), since: at)
            guard !list.isEmpty else { return }
            let (title, message) = Self.crashRestoreQuestion(list)
            let answer = await PendingPromptBroker.shared.answerAsync(
                profileID: nil, title: title, message: message,
                buttons: Self.crashRestoreButtons, fallback: 1, timeout: 24 * 3600)
            // One started while the question was up needs nothing from it.
            let still = crashedToOffer(list, since: at)
            switch answer {
            case 0?:
                await restoreCrashed(still)
                return
            case _?:
                FileHandle.standardError.write(Data("bromure-ac daemon: crash restore: declined\n".utf8))
                return
            case nil:
                // The client left: kept for the next one (or the next daemon).
                RunningJournal.write(still, in: dir)
                adoptRunningJournals()
                try? await Task.sleep(for: poll)
            }
        }
    }

    /// The sessions to resume in a workspace: those open when it went down,
    /// in their tabs' order (a crash unbinds nothing).
    // @port LaunchRestorePlan.static restorable(_: AgentSession) h=e95a50ac188b3ca1 @45993dbcc
    // @port LaunchRestorePlan.static make(running: [(id:UUID,name:String)], sessions: [AgentSession], now: Date) h=cbc9fcc11ee02a39 @45993dbcc
    static func sessionsToRestore(in profileID: UUID, _ sessions: [AgentSession]) -> [UUID] {
        sessions.filter {
            $0.profileID == profileID && !$0.isArchived && !$0.isDeleted && $0.windowIndex != nil && $0.agentAlive != false
        }
        .sorted { ($0.windowIndex ?? 0) < ($1.windowIndex ?? 0) }
        .map(\.id)
    }

    /// Starts each workspace in turn -- up, or failed, before the next, so
    /// they don't all claim their memory at once -- then resumes its
    /// sessions. Unattended starts: no image update is asked or applied, and
    /// a compromised disk is refused rather than asked about.
    // partial: no progress panel: the log has it, and the clients are told what didn't start
    // @port ACAppDelegate.runLaunchRestore(_: LaunchRestorePlan, asIs: Bool) h=c7a2d0cb8046cdf8 @45993dbcc
    @MainActor func restoreCrashed(_ list: [RunningJournal.Entry]) async {
        guard let stores = SessionStores.shared, let engine = stores.engine else { return }
        // Read before any of them boots: a new boot lets go of the old one's tabs.
        let plan = list.map { (workspace: $0, sessions: Self.sessionsToRestore(in: $0.profileID, stores.sessions.sessions)) }
        var failed: [String] = []
        for (w, sessions) in plan {
            guard await engine.ensureUp(w.profileID, quietly: true) else {
                let why = LinuxSessionHost.shared?.unattendedLaunchRefusal(w.profileID)
                    ?? NSLocalizedString("did not start in time", comment: "launch restore: a workspace that never came up")
                failed.append("\(w.name): \(why)")
                continue
            }
            for id in sessions {
                guard let s = stores.sessions.session(id), !s.isArchived, !s.isDeleted else { continue }
                engine.resume(id, quietly: true)
            }
        }
        FileHandle.standardError.write(Data("bromure-ac daemon: crash restore: over (\(plan.count - failed.count) up, \(failed.count) failed)\n".utf8))
        guard !failed.isEmpty else { return }
        Task {
            _ = await PendingPromptBroker.shared.answerAsync(
                profileID: nil, title: "Some workspaces didn't start again", message: failed.joined(separator: "\n"),
                buttons: [NSLocalizedString("OK", comment: "")], fallback: 0, timeout: 600, holdWithoutListener: true)
        }
    }
}
