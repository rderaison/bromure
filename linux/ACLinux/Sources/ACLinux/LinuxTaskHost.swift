import Foundation

/// The daemon as the coding-task and scheduled-automation engines' host
/// (macOS: ACAppDelegate, CodingTaskHost+App / AutomationHost+App). guestExec,
/// automationWorktreeCommand, profile(for:), unattendedLaunchRefusal and
/// tabsModel(for:) are the session host's (LinuxSessionHost).
extension LinuxSessionHost: CodingTaskHost, AutomationHost {
    // @port ACAppDelegate.readyAgents(for: Profile.ID) h=2e49808478518a1f @09b2d21ad
    func readyAgents(for id: Profile.ID) -> [Profile.Tool] { profile(for: id).map(agentUpdateReadyTools) ?? [] }

    /// An attached machine's agents don't go through the proxy: their
    /// spending isn't counted, so no budget holds them.
    // @port ACAppDelegate.countsSpending(for: Profile.ID) h=f3b93192007e8099 @81c2dd9e8
    func countsSpending(for id: Profile.ID) -> Bool { LinuxMachines.shared?.attached[id] == nil }

    // MARK: Tasks on other models

    /// A task's model on another source, made reachable for its agent about
    /// to start: the proxy told where the task's key leads, and what the
    /// guest needs. No on-device engine here: an "@device:" one is refused
    /// (the launch says it isn't available; the daemon log, why).
    // @port ACAppDelegate.prepareTaskRoute(_: TaskRoute, for: CodingTask) h=11a333f4b5824d88 @149f8b328
    // partial: no on-device place (the built-in engine is macOS-only): an "@device:" route is refused
    func prepareTaskRoute(_ route: TaskRoute, for task: CodingTask) async -> String? {
        let id = task.profileID
        guard route.place != TaskRoute.device else {
            FileHandle.standardError.write(Data("bromure-ac daemon: a task's model “\(route.model)” is on-device: \(TaskRoute.deviceRefusal)\n".utf8))
            return nil
        }
        guard let p = profile(for: id) else { return nil }
        let settings = ModelSettingsStore.shared.effective(for: p)
        guard let target = route.target(settings, profileID: id, awsRegion: p.awsCredentials.region, task: task.id),
              let e = target.engine else { return nil }
        InferenceRepairProxy.shared.addTaskRoute(id, route.id(for: task.id), target)
        InferenceRepairProxy.shared.startIfNeeded()
        var context = Profile.contextWindow(ofModel: target.model, in: settings)
            ?? EngineModelMeta.meta(base: e.base, model: target.model)?.context
        if context == nil, !e.isBedrock {
            context = await Task.detached {
                EngineModelMeta.refresh(base: e.base, apiKey: e.apiKey, model: target.model, waitUpTo: 1.5)?.context
            }.value
        }
        return route.launchArgument(profileID: id, task: task.id, context: context)
    }

    /// Tasks came, went or changed their model: every workspace's task
    /// routes told to the proxy again.
    // @port ACAppDelegate.taskModelsChanged() h=a8cd17f770e266d8 @728ade6f7
    // partial: no on-device models to load or let go (macOS: startTaskModelsOnDevice); the proxy is told every workspace's task routes again instead
    func taskModelsChanged() { registerAllTaskRoutes() }

    /// Where a workspace's tasks go, told to the proxy (its Models settings
    /// changed, it starts, the daemon was restarted).
    // @port ACAppDelegate.registerTaskRoutes(for: Profile) h=0c5e81f262a6bcff @728ade6f7
    // partial: no on-device models (startTaskModelsOnDevice)
    func registerTaskRoutes(for p: Profile) {
        guard let tasks = SessionStores.shared?.codingTasks.tasks else { return }
        TaskRoute.register(tasks, for: p, settings: ModelSettingsStore.shared.effective(for: p))
    }

    /// The same for every workspace with a task that isn't done, and those
    /// told routes before (told none, when they have none any more).
    // @port-skip linux-only: registerTaskRoutes(for:) for all workspaces at once (the daemon's start, a task's change, the Models settings' change)
    func registerAllTaskRoutes() {
        guard let tasks = SessionStores.shared?.codingTasks.tasks else { return }
        let live = Set(tasks.filter { $0.stage != .done }.map(\.profileID))
        let profiles = ProfileStore().loadAll()
        var routed = Set<UUID>()
        for id in live.union(Self.taskRouteProfiles) {
            guard let p = profiles.first(where: { $0.id == id }) else {
                InferenceRepairProxy.shared.setTaskRoutes(id, [:])
                continue
            }
            TaskRoute.register(tasks, for: p, settings: ModelSettingsStore.shared.effective(for: p))
            if !InferenceRepairProxy.shared.taskEngines(for: id).isEmpty { routed.insert(id) }
        }
        Self.taskRouteProfiles = routed
    }

    /// The workspaces last told task routes.
    @MainActor static var taskRouteProfiles: Set<UUID> = []

    // MARK: The guest

    /// A task's transcript: its archived copy, else the guest's, else (a
    /// Claude task's, the workspace off) read from its home image.
    // @port ACAppDelegate.fetchTaskTranscriptRaw(_: CodingTask, forArchive: Bool) h=9aabd79e89c96fa0 @d7bd69f5
    // partial: calls HomeImageReader.claudeTranscript inline; no capped-read join (forArchive)
    // @port ACAppDelegate.static ext4Transcript(imagePath: String, slug: String, guestCwd: String) h=d0ebf29eb8eb89b3 @d3ebbda2
    // `forArchive` isn't acted on here: macOS completes a capped guest read
    // (past 25 MB) from the session's copy before archiving it; this
    // reader archives its read as it is.
    func fetchTaskTranscriptRaw(_ task: CodingTask, forArchive: Bool = false) async -> String? {
        if let archived = TaskTranscriptArchive.load(task.id) { return archived }
        guard let branch = task.branch ?? task.branchSlug.map({ "wt/" + $0 }) else { return nil }
        // Kimi: the session's own journal by id, when the task's session
        // learned it — no folder/slug guessing (Kimi cuts bucket names).
        if task.tool == .kimi {
            let slug = String(branch.dropFirst(3))
            if let id = agentSessionStore.sessions.first(where: { s in
                s.profileID == task.profileID
                    && (s.worktreeBranch == branch || (s.cwd as NSString).lastPathComponent == slug)
                    && (s.agentTranscriptID.map(AgentSessionLocator.isKimiSessionID) ?? false)
            })?.agentTranscriptID {
                let cmd = AgentSessionLocator.kimiPinnedFragment(id: id, into: "f")
                    + "if [ -n \"$f\" ]; then head -c 25000000 \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi"
                if let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 30), !out.isEmpty {
                    return out
                }
            }
        }
        if let cmd = CodingTaskEngine.taskTranscriptCommand(branch: branch, agent: task.tool),
           let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 30), !out.isEmpty {
            return out
        }
        // Offline: read the image directly (read-only; safe even if a VM
        // has the disk attached, as macOS). Claude only: the ext4 walker
        // knows ~/.claude/projects; other tools' stores are reachable while
        // the workspace runs (above).
        guard task.tool == .claude, let daemon else { return nil }
        let img = await daemon.vmDir(task.profileID.uuidString.lowercased()) + "/home.img"
        guard FileManager.default.fileExists(atPath: img) else { return nil }
        let slug = String(branch.dropFirst(3))
        let guestCwd = ScheduledAutomationEngine.guestPath(task.repoPath)
        return await Task.detached(priority: .userInitiated) {
            HomeImageReader.claudeTranscript(imagePath: img, slug: slug, guestCwd: guestCwd)
        }.value
    }

    /// Claude's trust dialog, accepted ahead for `dir` in the guest's
    /// ~/.claude.json, so an unattended run doesn't stop on it.
    // @port ACAppDelegate.pretrustGuestPath(profileID: Profile.ID, dir: String) h=5089240f67c94a3d @9936e30c
    func pretrustGuestPath(profileID: Profile.ID, dir rawDir: String) async {
        let dir = rawDir
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let py = """
        import json, os
        p = os.path.expanduser("~/.claude.json")
        try:
            cfg = json.load(open(p)) if os.path.exists(p) else {}
        except Exception:
            cfg = {}
        pr = cfg.setdefault("projects", {})
        e = pr.setdefault(os.path.expanduser("\(dir)"), {})
        if e.get("hasTrustDialogAccepted") is not True:
            e["hasTrustDialogAccepted"] = True
            tmp = p + ".tmp"
            json.dump(cfg, open(tmp, "w"), indent=2)
            os.replace(tmp, p)
        """
        let b64 = Data(py.utf8).base64EncodedString()
        _ = try? await guestExec(profileID: profileID, command: "echo \(b64) | base64 -d | python3 -", timeout: 10)
    }

    /// A Stop-hook "done" held until the session's transcript has been
    /// quiet for `quiet` seconds (background subagents may still write);
    /// an unreadable probe counts as quiet, `cap` bounds the wait. `tool`
    /// picks the agent's transcript store. Whether the probe read the
    /// transcript's age at all: false, nothing was watched.
    // @port ACAppDelegate.waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?, quiet: Int, cap: TimeInterval) h=5c4cf5a05ff45dd8 @5f46a841
    @discardableResult
    func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?,
                             quiet: Int, cap: TimeInterval) async -> Bool {
        guard branch.hasPrefix("wt/"),
              let cmd = CodingTaskEngine.transcriptAgeCommand(slug: String(branch.dropFirst(3)), agent: tool)
        else { return false }
        let deadline = Date().addingTimeInterval(cap)
        var held = false, read = false
        while Date() < deadline {
            guard let out = try? await guestExec(profileID: profileID, command: cmd, timeout: 10),
                  let age = Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return read }
            read = true
            if age >= quiet {
                if held { BACDebug.log("session", "\(branch): transcript quiet — completing") }
                return true
            }
            if !held {
                held = true
                BACDebug.log("session", "\(branch): done signaled but the "
                    + "transcript is still active (\(age)s ago) — background "
                    + "agents? holding completion")
            }
            try? await Task.sleep(nanoseconds: UInt64(max(quiet - age, 5)) * 1_000_000_000)
        }
        BACDebug.log("session", "\(branch): settle cap reached — completing anyway")
        return read
    }

    /// A finished run's transcript, copied out of the guest into the run's
    /// archive before its worktree (or clone) goes.
    // @port ACAppDelegate.pullAutomationTranscript(profileID: Profile.ID, branch: String, runID: UUID, tool: Profile.Tool) h=44965c99ed15c870 @1a4adce28
    /// Whether a transcript was kept.
    @discardableResult
    func pullAutomationTranscript(profileID: Profile.ID, branch: String, runID: UUID, tool: Profile.Tool) async -> Bool {
        guard let cmd = CodingTaskEngine.taskTranscriptCommand(branch: branch, agent: tool) else { return false }
        do {
            let out = try await guestExec(profileID: profileID, command: cmd, timeout: 60)
            guard !out.isEmpty else {
                BACDebug.log("automation", "no transcript found in guest for \(branch)")
                return false
            }
            try AutomationRunArchive.saveTranscript(Data(out.utf8), runID: runID)
            BACDebug.log("automation", "transcript for \(branch) archived (\(out.count) bytes)")
            return true
        } catch {
            BACDebug.log("automation", "transcript pull for \(branch) failed: \(error)")
            return false
        }
    }

    // MARK: The workspace

    /// Boots the workspace for a run; headless either way on a server.
    // @port ACAppDelegate.startProfileForAutomation(_: Profile.ID, detached: Bool) h=94d42a800f5fdc4f @9936e30c
    func startProfileForAutomation(_ id: Profile.ID, detached: Bool) { boot(id, unattended: true) }

    /// One process runs the workspaces here: none is open elsewhere.
    // @port ACAppDelegate.workspaceOpenElsewhere(_: Profile.ID) h=da71c9e10f9c8655 @9936e30c
    func workspaceOpenElsewhere(_ id: Profile.ID) -> Bool { false }

    /// Duplicate a workspace for a clone-first automation run: the profile
    /// and its VM's images as reflinks (Daemon.cloneWorkspace; none on a
    /// filesystem without them, and the run fails with the engine's
    /// "couldn't clone"). A running source is cloned live, crash-consistent,
    /// after a guest `sync`, as on macOS.
    // @port ACAppDelegate.cloneWorkspaceForAutomation(_: Profile.ID, runSlug: String) h=abef7f23e3400941 @d7bd69f51
    func cloneWorkspaceForAutomation(_ baseID: Profile.ID, runSlug: String) async -> Profile? {
        guard let daemon else { return nil }
        if LinuxSessionHost.running.withLockedValue({ $0.contains(baseID) }) {
            _ = try? await guestExec(profileID: baseID, command: "sync", timeout: 60)
        }
        return await daemon.cloneWorkspace(baseID, runSlug: runSlug)
    }

    /// The run's clone goes once it's stopped (Daemon.destroyClone).
    // @port ACAppDelegate.destroyAutomationClone(_: Profile.ID) h=f939dc0b5504c416 @d7bd69f51
    func destroyAutomationClone(_ id: Profile.ID) {
        guard let daemon else { return }
        Task { await daemon.destroyClone(id) }
    }

    /// Every worktree branch with an open tab in a running workspace.
    // @port ACAppDelegate.openWorktreeBranches(profileID: UUID) h=a83ea7fd66826ea4 @9936e30c
    func openWorktreeBranches(profileID: UUID) -> [String] { liveWorktreeBranches(profileID: profileID) ?? [] }

    /// The roster's worktree branches; [] when the workspace isn't running.
    // @port ACAppDelegate.liveWorktreeBranches(profileID: UUID) h=03891fc4cd0a7be5 @9936e30c
    func liveWorktreeBranches(profileID: UUID) -> [String]? {
        tabsModel(for: profileID)?.tabs.compactMap(\.worktreeBranch) ?? []
    }

    /// A finished run's session goes to the Archived fold, resolved off the
    /// roster (so before the tab is killed). `windowIDs`: the tmux windows
    /// being closed; a session stamped with another id stays.
    // @port ACAppDelegate.archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String, windowIDs: Set<String>?, strict: Bool) h=896954021a1bff83 @9936e30c
    func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                windowIDs: Set<String>?, strict: Bool) {
        let store = agentSessionStore
        for tab in tabsModel(for: profileID)?.tabs ?? [] where tab.worktreeBranch == worktreeBranch {
            guard let s = store.session(profileID: profileID, windowIndex: tab.index),
                  !s.isArchived, !s.isDeleted else { continue }
            if let ids = windowIDs {
                if let w = s.windowID { if !ids.contains(w) { continue } } else if strict { continue }
            }
            BACDebug.log("sessions", "archiving finished “\(s.title)” (\(worktreeBranch))")
            store.setArchived(s.id, true)
        }
    }

    // MARK: Plan streams

    /// True while a streamed planning session for this branch is running:
    /// the plan watchdog's "the session exists" signal in driver mode.
    // @port ACAppDelegate.planStreamLive(profileID: Profile.ID, branch: String) h=bdfe0a6387699d1a @ac3ea65d
    func planStreamLive(profileID: Profile.ID, branch: String) -> Bool {
        SessionStores.shared?.planStreamHub.isLive(profileID: profileID, branch: branch) ?? false
    }

    /// Tear a streamed planning session down: the driver replies with its
    /// terminal result and exits. A no-op when no live stream claims the
    /// branch.
    // @port ACAppDelegate.endPlanStream(profileID: Profile.ID, branch: String) h=d13b0e0c9f3fbf03 @ac3ea65d
    func endPlanStream(profileID: Profile.ID, branch: String) {
        guard let stores = SessionStores.shared,
              stores.planStreamHub.isLive(profileID: profileID, branch: branch) else { return }
        _ = stores.planBridges[profileID]?.send(branch: branch, .end)
    }

    // MARK: Sessions and the task dispatcher

    // @port-skip linux-only: the daemon's session store
    var agentSessionStore: AgentSessionStore { SessionStores.shared!.sessions }

    // @port ACAppDelegate.dispatcherSendBack(_: UUID, feedback: String) h=9ed1a4fccf48b950 @0c31f70f
    func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool {
        await SessionStores.shared?.taskDispatcher?.sendBack(taskID, feedback: feedback) ?? false
    }

    // @port ACAppDelegate.dispatcherSteerLanding(_: UUID, text: String) h=f8667552280f3a78 @0c31f70f
    func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool {
        await SessionStores.shared?.taskDispatcher?.steerLanding(taskID, text: text) ?? false
    }

    // @port ACAppDelegate.dispatcherRecall(_: UUID) h=20cea9c7d2978c98 @0c31f70f
    func dispatcherRecall(_ taskID: UUID) { _ = SessionStores.shared?.taskDispatcher?.recall(taskID) }

    // @port ACAppDelegate.settleCodingTaskRefusals(now: Date, liveBranches: (UUID)->[String]) h=6c290afbe8141d2e @0c31f70f
    func settleCodingTaskRefusals(now: Date, liveBranches: (UUID) -> [String]) {
        SessionStores.shared?.codingTaskEngine?.settlePendingRefusals(now: now, liveBranches: liveBranches)
    }
}

/// The daemon as the board dispatcher's host (macOS: TaskDispatchHost+App.swift).
extension LinuxSessionHost: TaskDispatchHost {
    // @port-skip linux-only: the daemon's stores (set at start, before the dispatcher runs)
    var codingTaskStore: CodingTaskStore { SessionStores.shared!.codingTasks }
    // @port-skip linux-only: the daemon's engines (set at start, before the dispatcher runs)
    var codingTaskEngine: CodingTaskEngine { SessionStores.shared!.codingTaskEngine! }
    // @port-skip linux-only: the daemon's engines (set at start, before the dispatcher runs)
    var delegationEngine: DelegationEngine { SessionStores.shared!.delegationEngine! }
    /// This server's sessions and the attached machines'.
    // @port ACAppDelegate.var allSessionRecords h=465c6e879255dab4 @d2db8346
    var allSessionRecords: [AgentSession] {
        agentSessionStore.sessions + (LinuxMachines.shared?.attached.values.flatMap(\.sessionStore.sessions) ?? [])
    }
    /// The session list's model, kept without a window (refreshSidebar).
    // @port ACAppDelegate.var sessionListModel h=b55aac90da9b04da @a1896aec
    var sessionListModel: SessionListModel? { listModel }
    // @port ACAppDelegate.attachedMachineName(_: Profile.ID) h=2b2c216aa08778df @fa0f94e5
    func attachedMachineName(_ id: Profile.ID) -> String? { LinuxMachines.shared?.attached[id]?.name }
    // @port ACAppDelegate.ensureSwitchboard(room: AgentRoom?) h=68b9817700f6a730 @a1896aec
    func ensureSwitchboard(room: AgentRoom?) -> UUID? { SessionStores.shared?.switchboardEngine?.ensureSwitchboard(room: room) }
}

/// Typing into a session's pane (macOS: ACAppDelegate's typeOnMachine and
/// typeIntoPane).
extension LinuxSessionHost: MachineTypeHost {
    // @port-skip linux-only: MachineTypeHost over LinuxMachines.typeOnMachine (DaemonMachines)
    func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult {
        await LinuxMachines.typeOnMachine(profileID: profileID, target: target, text: text)
    }

    /// Type a message into a session's pane, guarded: by the machine itself
    /// when it can (`typeOnMachine`), else step by step over guestExec.
    // @port ACAppDelegate.typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) h=544b38fe05e5503c @1a4adce28
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String? {
        if case .output(let out) = await typeOnMachine(profileID: profileID, target: target, text: text) { return out }
        return await PaneTypeGuard.runType(target: target, text: text) { [weak self] cmd in
            try? await self?.guestExec(profileID: profileID, command: cmd, timeout: timeout)
        }
    }
}

/// The Switchboard's host (macOS: the app delegate).
extension LinuxSessionHost: SwitchboardHost {
    // @port-skip linux-only: LinuxMachines answers it (DaemonMachines)
    func machine(forSession id: UUID) -> AttachedMachine? { LinuxMachines.shared?.machine(forSession: id) }
    /// The Macs attached to this server (macOS: ACAppDelegate.attachedMachines).
    // @port-skip linux-only: LinuxMachines' roster (DaemonMachines)
    var attachedMachines: [UUID: AttachedMachine] { LinuxMachines.shared?.attached ?? [:] }
}

extension TaskRoute {
    /// Why a task can't run on an on-device model here.
    // @port-skip linux-only: the built-in on-device engine is macOS-only
    static let deviceRefusal = "On-device models run only on a Mac's built-in engine, which this server doesn't have: pick a model from the custom server or a provider for the task."

    /// A task (or its planner) set to an on-device model: why that's refused
    /// here. `doc`: a task as a client sends it.
    // @port-skip linux-only: the built-in on-device engine is macOS-only
    static func deviceRefusal(task doc: [String: Any]) -> String? {
        let models = [doc["model"] as? String, (doc["lead"] as? [String: Any])?["model"] as? String]
        return models.contains { TaskRoute($0)?.place == device } ? deviceRefusal : nil
    }
}
