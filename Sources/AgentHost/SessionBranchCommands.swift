import Foundation

/// Sessions on a branch of their own: made, opened, merged, discarded.
extension SessionEngine {
    /// The branch verbs of a session made on a branch (Worktrees.swift).
    func branchCommand(_ s: HostSession, _ action: String, _ body: [String: Any]) -> Result<[String: Any], HostError> {
        // Declining what isn't requested, and keeping (nothing reopens
        // branches at boot here), are no-ops.
        if action == "branch-keep" { return .success(["ok": true]) }
        if action == "branch-decline", s.branchMerge?.phase != "requested" { return .success(["ok": true]) }
        guard let branch = s.worktreeBranch else { return .failure(.bad("not a branch session")) }
        let asked = (body["into"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let squash = body["squash"] as? Bool ?? false
        switch action {
        case "branch-request":
            // An agent asks to merge (worktree_merge): it waits for the user.
            if let p = s.branchMerge?.phase, p == "merging" || p == "conflicts" {
                return .failure(.bad("a merge is already under way"))
            }
            let target = asked ?? s.branchParent ?? "main"
            if let bad = BranchMergeCommands.unsafeBranch(branch, target) { return .failure(.bad(Self.unsafeBranchWhy(bad))) }
            let askedBy = (body["askedBy"] as? String).flatMap(UUID.init(uuidString:))
            update(s.id) {
                $0.branchMerge = BranchMerge(target: target, squash: squash, removeAfter: true,
                                             startedAt: Date(), phase: "requested", askedBy: askedBy)
            }
        case "branch-merge":
            let into = asked ?? s.branchMerge?.target ?? s.branchParent ?? "main"
            if let bad = BranchMergeCommands.unsafeBranch(branch, into) { return .failure(.bad(Self.unsafeBranchWhy(bad))) }
            let merge = BranchMerge(target: into, squash: squash, removeAfter: body["removeAfter"] as? Bool ?? true,
                                    startedAt: Date(), phase: "merging", askedBy: s.branchMerge?.askedBy)
            update(s.id) { $0.branchMerge = merge }
            var merging = s
            merging.branchMerge = merge
            Thread.detachNewThread { self.merge(merging) }
        case "branch-decline":
            guard let m = s.branchMerge else { break }
            update(s.id) { $0.branchMerge = nil }
            let asker = m.askedBy.flatMap { self.session($0) } ?? s
            Thread.detachNewThread {
                self.tell(asker.id, "The user declined merging '\(branch)' into '\(m.target)' for now. Don't ask again unless they bring it up.")
            }
        case "branch-pr":
            let into = asked ?? s.branchParent ?? "main"
            if let bad = BranchMergeCommands.unsafeBranch(branch, into) { return .failure(.bad(Self.unsafeBranchWhy(bad))) }
            return resumeCommand(s.id, ["message": Worktrees.pullRequestPrompt(branch: branch, into: into)])
        case "branch-discard":
            // The checkout, the branch and the session.
            closeTab(s) { $0.deletedAt = Date() }
            if let root = s.branchRoot { Thread.detachNewThread { Worktrees.remove(root: root, branch: branch) } }
        default:
            break
        }
        return .success(["ok": true])
    }

    // MARK: Branches

    /// A session on a new branch of `parent`'s folder (Worktrees.make), its
    /// agent started there with `message`.
    func startWorktree(from parent: HostSession, name: String, tool: String, message: String?,
                       initGit: Bool, base: String?) -> Result<(id: UUID, window: Int), HostError> {
        guard Self.tools.contains(tool) else { return .failure(.bad("unknown agent \(tool)")) }
        let made: Worktrees.Made
        switch Worktrees.make(from: parent.cwd, name: name, initGit: initGit, base: base, tool: tool) {
        case .success(let m): made = m
        case .failure(let e): return .failure(e)
        }
        return launchBranch(made, name: name, tool: tool, message: message, worktreeOf: parent.id,
                            from: "“\(parent.title)”")
    }

    /// An automation's run (the VM guest's `run`): the agent on a new branch
    /// `wt/<slug>` of the folder when it's a git repository, else in the
    /// folder itself. The branch, when one was made, comes back too.
    func startRun(cwd: String, slug: String, name: String, tool: String, message: String?,
                  base: String?) -> Result<(id: UUID, window: Int, branch: String?), HostError> {
        guard Self.tools.contains(tool) else { return .failure(.bad("unknown agent \(tool)")) }
        if let missing = Self.notInstalled(tool) { return .failure(missing) }
        let dir = Self.expand(cwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            return .failure(.bad("No folder \(dir) on this Mac"))
        }
        guard Worktrees.isRepo(dir) else {
            return start(.init(tool: tool, cwd: dir, message: message)).map { ($0.id, $0.window, nil) }
        }
        let made: Worktrees.Made
        switch Worktrees.make(from: dir, name: name, initGit: false, base: base, tool: tool, exactSlug: slug) {
        case .success(let m): made = m
        case .failure(let e): return .failure(e)
        }
        return launchBranch(made, name: name, tool: tool, message: message, worktreeOf: nil, from: "an automation")
            .map { ($0.id, $0.window, made.branch) }
    }

    /// The agent in a checkout `Worktrees.make` just made, known as its branch.
    private func launchBranch(_ made: Worktrees.Made, name: String, tool: String, message: String?,
                              worktreeOf: UUID?, from: String) -> Result<(id: UUID, window: Int), HostError> {
        let id = UUID()
        let msg = message.flatMap { $0.isEmpty ? nil : $0 }
        let line: String
        switch Self.launchLine(tool: tool, message: msg, resume: nil) {
        case .success(let l): line = l
        case .failure(let e): return .failure(e)
        }
        guard let idx = Tmux.newWindow(cwd: made.dir, name: tool, command: line, options: [
            "@display": name, "@bromure_session": id.uuidString,
            "@worktree": made.branch, "@parent_branch": made.parent, "@root_repo": made.root,
        ]) else { return .failure(.failed("Couldn't open a tmux window")) }
        var s = HostSession(id: id, profileID: hostID, tool: tool, title: name, cwd: made.dir, createdAt: Date())
        s.openingMessage = msg
        s.windowIndex = idx
        s.launchingSince = Date()
        s.launchDisplay = name
        s.userTitled = true
        s.worktreeOf = worktreeOf
        s.worktreeBranch = made.branch
        s.branchParent = made.parent
        s.branchRoot = made.root
        add(s)
        AgentHostLog.log("sessions: branch \(made.branch) of \(from) → window \(idx)")
        return .success((id, idx))
    }

    /// The Branches window's "Open in a session": an agent in a branch's
    /// checkout nobody looks after, known as that branch.
    func openBranch(dir: String, branch: String, parent: String, root: String, display: String,
                    tool: String) -> Result<(id: UUID, window: Int), HostError> {
        guard dir.hasPrefix(NSHomeDirectory() + "/.bromure/worktrees/") else { return .failure(.bad("Not a Bromure worktree")) }
        let r = start(.init(tool: tool, cwd: dir))
        guard case .success(let made) = r else { return r }
        for (k, v) in ["@worktree": branch, "@parent_branch": parent, "@root_repo": root,
                       "@display": display.isEmpty ? branch : display] where !v.isEmpty {
            Tmux.setWindowOption(made.window, k, v)
        }
        update(made.id) {
            $0.title = display.isEmpty ? branch : display
            $0.launchDisplay = display.isEmpty ? branch : display
            $0.userTitled = true
            $0.worktreeBranch = branch
            $0.branchParent = parent.isEmpty ? nil : parent
            $0.branchRoot = root.isEmpty ? nil : root
        }
        return r
    }

    /// The Branches window's "Discard": with its session, or just the
    /// checkout and the branch.
    func discardWorktree(root: String, branch: String, session: UUID?) {
        if let session, self.session(session)?.worktreeBranch == branch {
            _ = command(session, "branch-discard", [:])
            return
        }
        guard !root.isEmpty, branch.hasPrefix("wt/") else { return }
        Worktrees.remove(root: root, branch: branch)
        AgentHostLog.log("sessions: discarded left-behind \(branch)")
    }

    /// Both names reach git — from the merge script and from the agent's
    /// brief — so a name git would read as an option is refused up front.
    static func unsafeBranchWhy(_ name: String) -> String {
        "“\(name)” isn't a plain branch name — git would read it as an option. Rename the branch, then retry."
    }

    /// The merge the user asked for: on its own when the branch is clean,
    /// else the session's agent finishes it (watched by the branch loop).
    private func merge(_ s: HostSession) {
        guard let branch = s.worktreeBranch, let root = s.branchRoot, let m = s.branchMerge else { return }
        let tip = Worktrees.tip(root: root, branch: branch)
        update(s.id) { $0.branchMerge?.startTip = tip }
        let outcome = Worktrees.tryMerge(root: root, branch: branch, into: m.target, source: s.cwd, squash: m.squash)
        AgentHostLog.log("sessions: merge \(branch) → \(m.target): \(outcome)")
        if outcome == .merged { landed(s.id); return }
        update(s.id) { $0.branchMerge?.phase = "conflicts" }
        if let e = tell(s.id, Worktrees.mergePrompt(branch: branch, into: m.target, squash: m.squash, why: outcome)) {
            update(s.id) {
                guard $0.branchMerge?.phase == "conflicts" else { return }
                $0.branchMerge?.phase = "failed"
                $0.branchMerge?.detail = "The agent couldn't be asked to finish the merge. \(e.message)"
            }
        }
    }

    /// The branch is in: tell whoever asked, and tidy up as asked.
    private func landed(_ id: UUID) {
        guard let s = session(id), let m = s.branchMerge else { return }
        update(id) { $0.branchMerge?.phase = "merged"; $0.branchInfo = nil }
        if let asker = m.askedBy, asker != id, session(asker) != nil {
            // On a thread of its own: it may wait minutes for a dialog, and
            // this one watches every branch.
            let news = "'\(s.worktreeBranch ?? "")' (session “\(s.title)”) is merged into '\(m.target)'."
            Thread.detachNewThread { self.tell(asker, news) }
        }
        guard m.removeAfter, let branch = s.worktreeBranch, let root = s.branchRoot else { return }
        // Work left uncommitted in the checkout stays, and its agent with it.
        guard Worktrees.isClean(s.cwd) else {
            AgentHostLog.log("sessions: \(branch) merged; its checkout has uncommitted work, kept")
            return
        }
        if let w = s.windowIndex { Tmux.killWindow(w) }
        Worktrees.remove(root: root, branch: branch)
        update(id) {
            $0.windowIndex = nil
            $0.agentAlive = false
            $0.folderMissing = true
            if $0.endedAt == nil { $0.endedAt = Date() }
            $0.archivedAt = Date()
        }
    }

    /// Every few seconds: merges finishing; every 20 s: each open branch's
    /// ahead / behind / uncommitted counts.
    func startBranchLoop() {
        Thread.detachNewThread { [weak self] in
            var tick = 0
            while let self {
                Thread.sleep(forTimeInterval: 5)
                tick += 1
                let all = self.known
                for s in all {
                    guard let branch = s.worktreeBranch, let root = s.branchRoot, s.deletedAt == nil else { continue }
                    if let m = s.branchMerge, m.phase == "merging" || m.phase == "conflicts" {
                        if Worktrees.landed(root: root, branch: branch, target: m.target, squash: m.squash,
                                            source: s.cwd, startTip: m.startTip) {
                            self.landed(s.id)
                        } else if Date().timeIntervalSince(m.startedAt) > 30 * 60 {
                            self.update(s.id) {
                                $0.branchMerge?.phase = "failed"
                                $0.branchMerge?.detail = "The merge hasn't landed after 30 minutes — ask the agent where it stands."
                            }
                        }
                        continue
                    }
                    guard tick % 4 == 0, s.branchMerge?.phase != "merged", s.folderMissing != true else { continue }
                    if let p = Worktrees.probe(dir: s.cwd, parent: s.branchParent),
                       let data = try? JSONSerialization.data(withJSONObject: p.info) {
                        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
                        let info = try? dec.decode(BranchInfo.self, from: data)
                        self.update(s.id) {
                            let changed = $0.branchInfo.map { o in
                                o.ahead != info?.ahead || o.behind != info?.behind || o.changed != info?.changed } ?? true
                            if changed { $0.branchInfo = info }
                            if $0.branchRoot == nil { $0.branchRoot = p.root }
                            if $0.branchParent == nil { $0.branchParent = p.parent }
                        }
                    } else if !FileManager.default.fileExists(atPath: s.cwd) {
                        self.update(s.id) { $0.folderMissing = true }
                    }
                }
            }
        }
    }
}
