import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Automations, tasks, and their transcripts.

extension ACAppDelegate {
    func saveAutomation(_ automation: ScheduledAutomation) {
        scheduledAutomationStore.upsert(automation)
        scheduledAutomationEngine.tick()
    }

    func openAutomationRun(_ run: AutomationRunRecord) {
        automationRunWindows.open(run: run)
    }

    /// A finished task's full session transcript: the host archive first
    /// (written when the card reached Done — survives even workspace
    /// deletion), then the guest (live vsock read), then the ext4 home
    /// image (workspace off). Before the guest: the task's own session —
    /// the `wt/` session its launch bound (`bindSession`) — whose transcript
    /// the host keeps a copy of, so a task whose worktree was cleaned up
    /// still reads after a restart drops the clients' caches. NOT a session
    /// the task was handed to (`assignment`): that conversation is mostly
    /// the session's other work; such a task reports through its delivery.
    ///
    /// `forArchive` (the Done archive, which every later read takes first):
    /// the guest's full transcript before the session copy -- that copy is a
    /// cache seeded from a tail plus a live tail, and can lack the start of
    /// a long conversation; archived, the loss would be permanent. The
    /// session copy is then only the fallback when no full read answers.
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
            // The full read stops at its cap (the file's first 25 MB): the
            // archive re-reads the file whole, then joins the session copy's
            // tail where the two share records. Over the whole read's
            // ceiling (or unreadable so), sharing none: the head and that
            // tail both -- the end is where the final report is -- never the
            // head alone (Finding "Capped transcript head is archived when
            // the session tail does not overlap") -- and only when the read
            // was of the session's own conversation (Finding "Capped
            // archive can append an unrelated session transcript").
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

    /// The guest transcript a capped full read came from, re-read whole in
    /// exact chunks up to `wholeReadCeiling`. `complete`: it reached the
    /// file's end. nil when unreadable, or not the same file as `head`.
    /// `pinnedID`: the conversation `head` was read by -- that file again,
    /// not the worktree's newest.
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
                // image): the pinned file from there, past the cap (Finding
                // "Pinned transcript head is truncated when the chunk reader
                // selects a newer conversation").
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
    /// file read from the home image (Claude only, as `fullTaskTranscript`'s
    /// offline read), up to `wholeReadCeiling`. nil when unreadable, or not
    /// the file `head` came from.
    private func wholeImageTranscript(_ task: CodingTask, head: String,
                                      conversationID id: String) async -> (data: Data, complete: Bool)? {
        guard task.tool == .claude,
              let profile = profiles.first(where: { $0.id == task.profileID }) else { return nil }
        let img = store.homeImageURL(for: profile)
        guard FileManager.default.fileExists(atPath: img.path) else { return nil }
        let ceiling = TaskTranscriptArchive.wholeReadCeiling
        guard let r = await Task.detached(priority: .userInitiated, operation: {
            Self.ext4TranscriptData(imagePath: img.path, conversationID: id, limit: ceiling)
        }).value, TaskTranscriptArchive.samePrefix(head, r.data) else { return nil }
        return (r.data, r.size <= UInt64(r.data.count))
    }

    /// The host's copy of the task's own session (cache + live tail).
    private func taskSessionTranscript(_ task: CodingTask) async -> String? {
        guard let sid = task.sessionID, let s = agentSessionStore.session(sid),
              let data = await agentSessionEngine.readableTranscript(s), !data.isEmpty
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The task's whole transcript file. Its own session's conversation by
    /// id when that session learned one -- the guest's file, else (Claude,
    /// workspace off) the home image's -- and never the worktree's newest
    /// file then: another conversation started in the same worktree before
    /// the Done archive ran would be saved as this task's, for good
    /// (Finding "Archiving can save a newer conversation from the same
    /// worktree"). Without an id: by branch, as before, but not a file that
    /// is another session's conversation. `pinnedID`: the conversation id
    /// the file was read by (nil for the by-branch lookups).
    private func fullTaskTranscript(_ task: CodingTask) async -> (text: String, pinnedID: String?)? {
        guard let branch = task.branch ?? task.branchSlug.map({ "wt/" + $0 })
        else { return nil }
        let emit = "if [ -n \"$f\" ]; then head -c 25000000 \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi"
        let own = task.sessionID.flatMap { agentSessionStore.session($0) }?.agentTranscriptID
        if let id = own {
            let pick = AgentSessionLocator.pinnedFragment(tool: task.tool.rawValue, id: id, into: "f")
            if !pick.isEmpty {
                if let out = try? await guestExec(profileID: task.profileID, command: "f=\"\"; " + pick + emit,
                                                  timeout: 30),
                   !out.isEmpty {
                    return (out, id)
                }
                guard task.tool == .claude,
                      let profile = profiles.first(where: { $0.id == task.profileID }) else { return nil }
                let img = store.homeImageURL(for: profile)
                guard FileManager.default.fileExists(atPath: img.path) else { return nil }
                return await Task.detached(priority: .userInitiated) {
                    Self.ext4Transcript(imagePath: img.path, conversationID: id)
                }.value.map { ($0, id) }
            }
        }
        let others = Set(agentSessionStore.sessions.compactMap { s -> String? in
            guard s.id != task.sessionID, s.profileID == task.profileID else { return nil }
            return s.agentTranscriptID?.lowercased()
        })
        func mine(_ text: String) -> (text: String, pinnedID: String?)? {
            TaskTranscriptArchive.fallbackBelongs(text, tool: task.tool.rawValue, otherConversationIDs: others)
                ? (text, nil) : nil
        }
        // Kimi, a task with no session of its own: the worktree session's
        // journal by id — no folder/slug guessing (Kimi cuts bucket names).
        // (A task's own session without an id yet: any other session here
        // with one is another conversation.)
        if task.tool == .kimi, task.sessionID == nil {
            let slug = String(branch.dropFirst(3))
            if let id = agentSessionStore.sessions.first(where: { s in
                s.profileID == task.profileID
                    && (s.worktreeBranch == branch || (s.cwd as NSString).lastPathComponent == slug)
                    && (s.agentTranscriptID.map(AgentSessionLocator.isKimiSessionID) ?? false)
            })?.agentTranscriptID {
                let cmd = AgentSessionLocator.kimiPinnedFragment(id: id, into: "f")
                    + "if [ -n \"$f\" ]; then head -c 25000000 \"$f\" | iconv -f UTF-8 -t UTF-8 -c; fi"
                if let out = try? await guestExec(profileID: task.profileID, command: cmd, timeout: 30),
                   !out.isEmpty {
                    return (out, nil)
                }
            }
        }
        if let cmd = CodingTaskEngine.taskTranscriptCommand(branch: branch,
                                                            agent: task.tool),
           let out = try? await guestExec(profileID: task.profileID,
                                          command: cmd, timeout: 30),
           !out.isEmpty {
            return mine(out)
        }
        // Offline: read the image directly (read-only; safe even if a VM
        // has the disk attached — same tolerance as the ext4 browser).
        // Claude only: the ext4 walker knows ~/.claude/projects — other
        // tools' stores are reachable while the workspace runs (above).
        guard task.tool == .claude,
              let profile = profiles.first(where: { $0.id == task.profileID })
        else { return nil }
        let img = store.homeImageURL(for: profile)
        guard FileManager.default.fileExists(atPath: img.path) else { return nil }
        let slug = String(branch.dropFirst(3))
        let guestCwd = ScheduledAutomationEngine.guestPath(task.repoPath)
        return await Task.detached(priority: .userInitiated) {
            Self.ext4Transcript(imagePath: img.path, slug: slug, guestCwd: guestCwd)
        }.value.flatMap(mine)
    }

    /// The folders inside `path` ("~", "~/proj", an absolute guest path)
    /// on a workspace, for the new-session folder browser: asked of the
    /// guest when it runs (what's there this second), read straight out
    /// of the home image (or the legacy host home dir) when it's off.
    /// Dotfolders are left out. nil when the machine can't be read right
    /// now — no agent yet, or a path outside the home of a machine that
    /// is off.
    func listGuestFolders(profileID: UUID, path: String) async -> [String]? {
        if let m = attachedMachines[profileID] {
            let r = await m.control("POST", "/agent-sessions/folders",
                                    ["profile": profileID.uuidString, "path": path])
            return r?.json["folders"] as? [String]
        }
        guard let profile = profiles.first(where: { $0.id == profileID }) else { return nil }
        let guestPath = SessionHome.guestPath(path)
        let q = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        // Only a machine that is actually up answers; a suspended one still
        // holds a session entry (sandbox stopped, state saved) and would
        // just time out — its home image is the source then.
        if runState(for: profile) == .running,
           let out = try? await guestExec(
                profileID: profileID,
                command: "if [ -d \(q) ]; then find \(q) -mindepth 1 -maxdepth 1 -type d "
                    + "! -name '.*' -printf '%f\\n' 2>/dev/null | sort -f; fi; true",
                timeout: 10) {
            return out.split(whereSeparator: \.isNewline).map(String.init)
        }
        // The Mac folders the machine mounts: in the guest they're ~/<name>
        // symlinks into /mnt/bromure-share-N, which only exist while it
        // runs — off, they're read straight from the Mac.
        let shares = SessionDisk.sharedFolders(profile.folderPaths)
        if let dir = Self.hostShareDirectory(guestPath: guestPath, shares: shares) {
            return Self.hostFolders(in: dir)
        }
        let home = "/home/ubuntu"
        guard guestPath == home || guestPath.hasPrefix(home + "/") else { return nil }
        let rel = guestPath == home ? "/" : String(guestPath.dropFirst(home.count))
        var names: [String]?
        switch profile.homeModel {
        case .virtiofs:
            let dir = store.homeDirectory(for: profile).appendingPathComponent(String(rel.dropFirst()))
            names = Self.hostFolders(in: dir)
        case .ext4:
            // Read-only; safe even if a VM has the disk attached — same
            // tolerance as the ext4 browser and the transcript read below.
            let img = store.homeImageURL(for: profile).path
            if FileManager.default.fileExists(atPath: img) {
                names = await Task.detached(priority: .userInitiated) {
                    Self.ext4Folders(imagePath: img, path: rel)
                }.value
            }
        }
        guard rel == "/", !shares.isEmpty else { return names }
        // The home lists the shares too (a home never booted has none of
        // their symlinks yet).
        let all = Set(names ?? []).union(shares.map(\.mountName))
        return all.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// The Mac folder behind a guest path inside a shared folder
    /// (~/<name>/… or /mnt/bromure-share-N/…), nil for any other path.
    nonisolated static func hostShareDirectory(guestPath: String,
                                               shares: [SessionDisk.SharedFolder]) -> URL? {
        for (i, share) in shares.enumerated() {
            for root in ["/home/ubuntu/" + share.mountName, "/mnt/bromure-share-\(i + 1)"] {
                if guestPath == root { return share.url }
                if guestPath.hasPrefix(root + "/") {
                    return share.url.appendingPathComponent(String(guestPath.dropFirst(root.count + 1)))
                }
            }
        }
        return nil
    }

    /// `listGuestFolders` for the fat client, which names the workspace
    /// by id or name.
    func listGuestFolders(profileKey: String, path: String) async -> [String]? {
        guard let p = profiles.first(where: {
            $0.id.uuidString == profileKey || $0.name.lowercased() == profileKey.lowercased() })
        else { return nil }
        return await listGuestFolders(profileID: p.id, path: path)
    }

    nonisolated static func hostFolders(in dir: URL) -> [String]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        return names.filter { name in
            var isDir: ObjCBool = false
            return !name.hasPrefix(".")
                && FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path,
                                                  isDirectory: &isDir)
                && isDir.boolValue
        }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Subfolder names of a directory inside a home.img (HomeImageReader).
    nonisolated static func ext4Folders(imagePath: String, path: String) -> [String]? {
        HomeImageReader.folders(imagePath: imagePath, path: path)
    }

    /// Claude conversation `id`'s transcript in the home image, whichever
    /// project folder holds it (HomeImageReader).
    nonisolated static func ext4Transcript(imagePath: String, conversationID id: String) -> String? {
        HomeImageReader.claudeTranscript(imagePath: imagePath, conversationID: id)
    }

    /// Claude conversation `id`'s transcript in the home image: its first
    /// `limit` bytes and the file's whole size (HomeImageReader).
    nonisolated static func ext4TranscriptData(imagePath: String, conversationID id: String,
                                               limit: Int) -> (data: Data, size: UInt64)? {
        HomeImageReader.claudeTranscriptData(imagePath: imagePath, conversationID: id, limit: limit)
    }

    /// A task's newest Claude transcript inside a home.img (HomeImageReader).
    nonisolated static func ext4Transcript(imagePath: String, slug: String,
                                           guestCwd: String) -> String? {
        HomeImageReader.claudeTranscript(imagePath: imagePath, slug: slug, guestCwd: guestCwd)
    }

    /// Tail of the live Claude transcript for a task's planning session.
    func fetchLivePlanTranscript(_ task: CodingTask) async -> String? {
        guard let since = task.validationRequestedAt,
              let cmd = CodingTaskEngine.planTranscriptCommand(
                  guestCwd: ScheduledAutomationEngine.guestPath(task.repoPath),
                  since: Int(since.timeIntervalSince1970))
        else { return nil }
        return try? await guestExec(profileID: task.profileID, command: cmd, timeout: 15)
    }

    /// Repo branches for the review window's "Merge into…" picker.
    func fetchTaskBranches(_ task: CodingTask) async -> [String] {
        guard let root = task.rootRepo, !root.isEmpty else { return [] }
        let cmd = "git -C '" + root.replacingOccurrences(of: "'", with: "'\\''")
            + "' for-each-ref refs/heads --format='%(refname:short)' 2>/dev/null | head -50"
        guard let out = try? await guestExec(profileID: task.profileID,
                                             command: cmd, timeout: 15) else { return [] }
        return out.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.isEmpty && !$0.hasPrefix("wt/") }
    }

    /// The review window's data: commits, status, and full diff of the
    /// task's branch against its parent — read live from the guest so it
    /// always reflects the worktree as it is right now (including work the
    /// agent hasn't committed).
    func fetchTaskReview(_ task: CodingTask, base: TaskReviewData.Base? = nil) async -> TaskReviewData? {
        var wt = task.worktreeDir
        var parent = task.parentBranch
        // Self-heal: a task that finished while its session was detached
        // reached Testing without worktree metadata (there was no pane to
        // capture it from) — resolve it from the guest now and persist,
        // instead of showing a "workspace down" dead end.
        if (wt ?? "").isEmpty || (parent ?? "").isEmpty, let branch = task.branch {
            let m = await codingTaskEngine.resolveWorktreeMetadata(
                profileID: task.profileID, branch: branch, repoPath: task.repoPath)
            wt = (wt ?? "").isEmpty ? m.dir : wt
            parent = (parent ?? "").isEmpty ? m.parent : parent
            if m.dir != nil || m.parent != nil || m.root != nil {
                codingTaskStore.mutate(task.id) {
                    if ($0.worktreeDir ?? "").isEmpty { $0.worktreeDir = m.dir }
                    if ($0.parentBranch ?? "").isEmpty { $0.parentBranch = m.parent }
                    if ($0.rootRepo ?? "").isEmpty { $0.rootRepo = m.root }
                }
            }
        }
        guard let wt, !wt.isEmpty, let parent, !parent.isEmpty else { return nil }
        let cmd = TaskReviewData.sessionCommand(dir: wt, base: base ?? .branch(parent))
        guard let out = try? await guestExec(profileID: task.profileID,
                                             command: cmd, timeout: 30) else { return nil }
        return TaskReviewData.parse(out)
    }

    /// Pre-seed Claude's folder trust for a guest directory — the host-side
    /// twin of agentd's `_pretrust`, for workspaces resumed from suspend
    /// that still run a pre-fix agentd. Worktrees inherit the main repo's
    /// trust (git common dir), so trusting the repo path covers the run.
    /// Best-effort; same clobber race as the guest version.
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
        _ = try? await guestExec(
            profileID: profileID,
            command: "echo \(b64) | base64 -d | python3 -", timeout: 10)
    }

    /// A Stop-hook "done" can be premature: the hook fires when the MAIN
    /// thread ends its turn, but background subagents it spawned are still
    /// working — their sidechain writes keep the session transcript hot,
    /// and each completion re-wakes the main thread for another turn (and
    /// another Stop). Tearing the session down on the first done kills
    /// them mid-flight. This holds completion until the transcript has
    /// been quiet for `quiet` seconds; an unreadable probe (no transcript,
    /// VM gone) counts as quiet, and `cap` bounds the total wait. `tool`
    /// picks the agent's transcript store. Returns whether the probe read the
    /// transcript's age at all: false, nothing was watched.
    @discardableResult
    func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool? = nil,
                             quiet: Int = 20, cap: TimeInterval = 1800) async -> Bool {
        guard branch.hasPrefix("wt/"),
              let cmd = CodingTaskEngine.transcriptAgeCommand(
                  slug: String(branch.dropFirst(3)), agent: tool) else { return false }
        let deadline = Date().addingTimeInterval(cap)
        var held = false, read = false
        while Date() < deadline {
            guard let out = try? await guestExec(profileID: profileID,
                                                 command: cmd, timeout: 10),
                  let age = Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return read }
            read = true
            if age >= quiet {
                if held {
                    BACDebug.log("session",
                                 "\(branch): transcript quiet — completing")
                }
                return true
            }
            if !held {
                held = true
                BACDebug.log("session", "\(branch): done signaled but the "
                    + "transcript is still active (\(age)s ago) — background "
                    + "agents? holding completion")
            }
            try? await Task.sleep(nanoseconds:
                UInt64(max(quiet - age, 5)) * 1_000_000_000)
        }
        BACDebug.log("session", "\(branch): settle cap reached — completing anyway")
        return read
    }

    /// Copy a finished automation run's Claude transcript out of the guest
    /// into the host-side per-run archive (runs/<runID>/transcript.jsonl).
    /// Called by the engine BEFORE automation-finish: an empty run's worktree
    /// (with its guest-side transcript copy) is removed there, and a
    /// clone-first run's VM is destroyed moments later — the host copy is the
    /// one that survives.
    ///
    /// The transcript is located by the worktree slug where the run's tool
    /// allows it (Claude's project dir and Kimi's workspace bucket both end
    /// in the slug), by the tab's marker cwd otherwise. No tab roster
    /// needed for the slug path — it works for detached sessions and
    /// clones alike.
    /// Whether a transcript was kept.
    @discardableResult
    func pullAutomationTranscript(profileID: Profile.ID, branch: String, runID: UUID,
                                  tool: Profile.Tool = .claude) async -> Bool {
        // Slug validity (branchSlug(for:at:) plus the guest's -N suffix) is
        // checked by taskTranscriptCommand — nil means nothing to splice.
        guard let cmd = CodingTaskEngine.taskTranscriptCommand(branch: branch,
                                                               agent: tool)
        else { return false }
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

    func runAutomationNow(_ id: UUID) {
        guard let automation = scheduledAutomationStore.automation(id) else { return }
        scheduledAutomationEngine.runNow(automation)
    }

    func toggleAutomation(_ id: UUID) {
        guard var automation = scheduledAutomationStore.automation(id) else { return }
        automation.enabled.toggle()
        saveAutomation(automation)
    }

    /// Delete with a confirmation — automations are cheap to recreate, but a
    /// misclick on a context menu shouldn't silently drop a schedule.
    func confirmDeleteAutomation(_ id: UUID) {
        guard let automation = scheduledAutomationStore.automation(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Delete “%@”?", comment: "delete automation"),
            automation.name.isEmpty
                ? NSLocalizedString("Untitled automation", comment: "") : automation.name)
        alert.informativeText = NSLocalizedString(
            "The schedule and its run history are removed. Worktrees already created by past runs are kept.",
            comment: "delete automation")
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Delete", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        scheduledAutomationStore.remove(id)
        // The automation is gone — a dirty draft of it isn't worth a warning.
        unifiedWindow?.clearAutomationEditor(force: true)
    }
}
