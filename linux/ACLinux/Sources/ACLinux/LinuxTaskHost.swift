import Foundation

/// The daemon as the coding-task and scheduled-automation engines' host
/// (macOS: ACAppDelegate, CodingTaskHost+App / AutomationHost+App). guestExec,
/// automationWorktreeCommand, profile(for:), unattendedLaunchRefusal and
/// tabsModel(for:) are the session host's (LinuxSessionHost).
extension LinuxSessionHost: CodingTaskHost, AutomationHost {
    // MARK: The guest

    /// A finished task's transcript. On demand: the archive, then the task's
    /// own session's copy (it outlives the worktree), then the whole file
    /// from the guest or, the workspace off, its home image.
    ///
    /// `forArchive` (the Done archive, which every later read takes first):
    /// the whole file before the session's copy, which is seeded from a tail
    /// and can lack a long conversation's start. A read that stopped at its
    /// cap (the file's first 25 MB) is re-read whole and joined with the
    /// session copy's tail, where the final report is, only when the two are
    /// one conversation.
    // @port ACAppDelegate.fetchTaskTranscriptRaw(_: CodingTask, forArchive: Bool) h=9aabd79e89c96fa0 @1a4adce28
    func fetchTaskTranscriptRaw(_ task: CodingTask, forArchive: Bool = false) async -> String? {
        for source in TaskTranscriptArchive.readOrder(forArchive: forArchive) {
            let text: String?
            var pinned: String?
            switch source {
            case .archive: text = TaskTranscriptArchive.load(task.id)
            case .session: text = await taskSessionTranscript(task)
            case .guest:
                let full = await fullTaskTranscript(task)
                text = full?.text
                pinned = full?.pinnedID
            }
            guard let text, !text.isEmpty else { continue }
            if forArchive, source == .guest, TaskTranscriptArchive.mayBeCapped(text) {
                let whole = await wholeGuestTranscript(task, head: text, pinnedID: pinned)
                let tail = await taskSessionTranscript(task)
                let same = TaskTranscriptArchive.sameConversation(
                    pinnedID: pinned, tool: task.tool.rawValue, head: text, sessionTail: tail)
                let kept = TaskTranscriptArchive.archiveJoin(
                    whole: whole?.data ?? Data(text.utf8), complete: whole?.complete ?? false,
                    sessionTail: tail.map { Data($0.utf8) }, sameConversation: same)
                return String(decoding: kept, as: UTF8.self)
            }
            return text
        }
        return nil
    }

    /// The guest transcript a capped read came from, re-read whole in exact
    /// chunks up to `wholeReadCeiling`. `complete`: it reached the file's
    /// end. nil when unreadable, or not the same file as `head`. `pinnedID`:
    /// the conversation `head` was read by: that file again, not the
    /// worktree's newest.
    // @port ACAppDelegate.wholeGuestTranscript(_: CodingTask, head: String, pinnedID: String?) h=8aa0b41e0f09ec4d @1a4adce28
    private func wholeGuestTranscript(_ task: CodingTask, head: String,
                                      pinnedID: String?) async -> (data: Data, complete: Bool)? {
        let locate: String
        if let pinnedID {
            let pick = AgentSessionLocator.pinnedFragment(tool: task.tool.rawValue, id: pinnedID, into: "f")
            guard !pick.isEmpty else { return nil }
            locate = "f=\"\"; " + pick
        } else {
            guard let branch = task.branch ?? task.branchSlug.map({ "wt/" + $0 }),
                  let byBranch = CodingTaskEngine.taskTranscriptLocate(branch: branch, agent: task.tool)
            else { return nil }
            locate = byBranch
        }
        let chunk = TaskTranscriptArchive.wholeReadChunk
        var data = Data()
        while data.count < TaskTranscriptArchive.wholeReadCeiling {
            let cmd = locate + TaskTranscriptArchive.chunkEmit(offset: data.count, bytes: chunk)
            guard let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 60),
                  let d = Data(base64Encoded: out.trimmingCharacters(in: .whitespacesAndNewlines))
            else {
                // The workspace is off (the capped head came from the home
                // image): the pinned file from there, past the cap.
                guard data.isEmpty, let pinnedID else { return nil }
                return await wholeImageTranscript(task, head: head, conversationID: pinnedID)
            }
            if data.isEmpty, !TaskTranscriptArchive.samePrefix(head, d) { return nil }
            data.append(d)
            if d.count < chunk { return (data, true) }
        }
        return (data, false)
    }

    /// `wholeGuestTranscript` with the workspace off: conversation `id`'s
    /// file from the home image (Claude only), up to `wholeReadCeiling`.
    // partial: calls HomeImageReader.claudeTranscriptData directly
    // @port ACAppDelegate.static ext4TranscriptData(imagePath: String, conversationID: String, limit: Int) h=3481c1f3263ac820 @1a4adce28
    // @port ACAppDelegate.wholeImageTranscript(_: CodingTask, head: String, conversationID: String) h=08246ec7a591cace @1a4adce28
    private func wholeImageTranscript(_ task: CodingTask, head: String,
                                      conversationID id: String) async -> (data: Data, complete: Bool)? {
        guard task.tool == .claude, let img = await homeImage(task.profileID) else { return nil }
        let ceiling = TaskTranscriptArchive.wholeReadCeiling
        guard let r = await Task.detached(priority: .userInitiated, operation: {
            HomeImageReader.claudeTranscriptData(imagePath: img, conversationID: id, limit: ceiling)
        }).value, TaskTranscriptArchive.samePrefix(head, r.data) else { return nil }
        return (r.data, r.size <= UInt64(r.data.count))
    }

    /// The host's copy of the task's own session (cache and live tail).
    // @port ACAppDelegate.taskSessionTranscript(_: CodingTask) h=9dc3db9235d972c3 @1a4adce28
    private func taskSessionTranscript(_ task: CodingTask) async -> String? {
        guard let stores = SessionStores.shared, let sid = task.sessionID, let s = stores.sessions.session(sid),
              let data = await stores.engine?.readableTranscript(s), !data.isEmpty
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The task's whole transcript file. Its own session's conversation by
    /// id when that session learned one (the guest's file, else, Claude with
    /// the workspace off, the home image's), and never the worktree's newest
    /// file then: another conversation started in the same worktree before
    /// the Done archive ran would be saved as this task's, for good. Without
    /// an id: by branch, but not a file that is another session's
    /// conversation. `pinnedID`: the conversation id the file was read by
    /// (nil for the by-branch lookups).
    // partial: calls HomeImageReader.claudeTranscript directly
    // @port ACAppDelegate.static ext4Transcript(imagePath: String, slug: String, guestCwd: String) h=d0ebf29eb8eb89b3 @1a4adce28
    // @port ACAppDelegate.static ext4Transcript(imagePath: String, conversationID: String) h=3778c7b0c55aea10 @1a4adce28
    // @port ACAppDelegate.fullTaskTranscript(_: CodingTask) h=36f4d154d2360788 @1a4adce28
    private func fullTaskTranscript(_ task: CodingTask) async -> (text: String, pinnedID: String?)? {
        guard let branch = task.branch ?? task.branchSlug.map({ "wt/" + $0 }) else { return nil }
        let store = agentSessionStore
        let emit = "if [ -n \"$f\" ]; then head -c 25000000 \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi"
        let own = task.sessionID.flatMap { store.session($0) }?.agentTranscriptID
        if let id = own {
            let pick = AgentSessionLocator.pinnedFragment(tool: task.tool.rawValue, id: id, into: "f")
            if !pick.isEmpty {
                if let out = try? await guestExec(profileID: task.profileID, command: "f=\"\"; " + pick + emit,
                                                  timeout: 30), !out.isEmpty {
                    return (out, id)
                }
                guard task.tool == .claude, let img = await homeImage(task.profileID) else { return nil }
                return await Task.detached(priority: .userInitiated) {
                    HomeImageReader.claudeTranscript(imagePath: img, conversationID: id)
                }.value.map { ($0, id) }
            }
        }
        let others = Set(store.sessions.compactMap { s -> String? in
            guard s.id != task.sessionID, s.profileID == task.profileID else { return nil }
            return s.agentTranscriptID?.lowercased()
        })
        func mine(_ text: String) -> (text: String, pinnedID: String?)? {
            TaskTranscriptArchive.fallbackBelongs(text, tool: task.tool.rawValue, otherConversationIDs: others)
                ? (text, nil) : nil
        }
        // Kimi, a task with no session of its own: the worktree session's
        // journal by id, no folder/slug guessing (Kimi cuts bucket names).
        // (A task's own session without an id yet: any other session here
        // with one is another conversation.)
        if task.tool == .kimi, task.sessionID == nil {
            let slug = String(branch.dropFirst(3))
            if let id = store.sessions.first(where: { s in
                s.profileID == task.profileID
                    && (s.worktreeBranch == branch || (s.cwd as NSString).lastPathComponent == slug)
                    && (s.agentTranscriptID.map(AgentSessionLocator.isKimiSessionID) ?? false)
            })?.agentTranscriptID {
                let cmd = AgentSessionLocator.kimiPinnedFragment(id: id, into: "f") + emit
                if let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 30), !out.isEmpty {
                    return (out, nil)
                }
            }
        }
        if let cmd = CodingTaskEngine.taskTranscriptCommand(branch: branch, agent: task.tool),
           let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 30), !out.isEmpty {
            return mine(out)
        }
        // Offline: read the image directly (read-only; safe even if a VM
        // has the disk attached, as macOS). Claude only: the ext4 walker
        // knows ~/.claude/projects; other tools' stores are reachable while
        // the workspace runs (above).
        guard task.tool == .claude, let img = await homeImage(task.profileID) else { return nil }
        let slug = String(branch.dropFirst(3))
        let guestCwd = ScheduledAutomationEngine.guestPath(task.repoPath)
        return await Task.detached(priority: .userInitiated) {
            HomeImageReader.claudeTranscript(imagePath: img, slug: slug, guestCwd: guestCwd)
        }.value.flatMap(mine)
    }

    /// The workspace's home image, nil when it has none.
    // @port-skip linux-only: macOS's store.homeImageURL(for:) and its exists check, inline there
    private func homeImage(_ id: Profile.ID) async -> String? {
        guard let daemon else { return nil }
        let img = await daemon.vmDir(id.uuidString.lowercased()) + "/home.img"
        return FileManager.default.fileExists(atPath: img) ? img : nil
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

    // @port ACAppDelegate.dispatcherRecall(_: UUID) h=6609099936c08ba2 @621e8f46d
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
