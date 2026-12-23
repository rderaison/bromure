import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

// Git worktrees and tabs.

extension ACAppDelegate {
    /// Add another tab (= a new tmux window). Wired from the toolbar "+"
    /// button and ⌘T. The roster tick adds the pill — tmux is authoritative.
    func spawnNewTab(in pane: SessionPane) {
        sendCommand("new-tab", in: pane)
    }

    /// Pin the workspace's active terminal into the grid and land on it —
    /// ⌘D and the Workspaces menu. Same payload as dragging the tab onto the
    /// sidebar's Grid node, but the stage switches to the grid with the cell
    /// focused. Docker attach tabs live under their container, not the tab
    /// bar, so they're not grid material.
    func addActiveTerminalToGrid(in pane: SessionPane) {
        guard let tab = pane.model.activeTab, tab.containerID == nil else { return }
        unifiedWindow?.addToGridAndReveal(profileID: pane.profile.id,
                                          windowIndex: tab.index,
                                          label: tab.shownLabel)
    }

    /// Select a tab → tmux select-window at that index (index == bar position).
    func requestSelectTab(index: Int, in pane: SessionPane) {
        sendCommand("select-tab \(index)", in: pane)
    }

    /// Close a tab → tmux kill-window at that index.
    func requestCloseTab(index: Int, in pane: SessionPane) {
        sendCommand("close-tab \(index)", in: pane)
    }

    /// A run is over and its tab is on its way out — a coding task handed to
    /// review, an automation run that finished with closeWhenDone, a
    /// planning interview that filed its phases: the session that tab was
    /// showing goes to the Archived fold by itself, readable as ever,
    /// instead of lingering under Ended. Resolved off the live roster (or
    /// the mirrored one, for a detached session), so it must run before
    /// the tab is killed.
    /// `windowIDs`: the tmux windows being closed. A session stamped with
    /// another id is on a newer tab of the same branch (the task was
    /// restarted, a landing resumed it) and stays; one not stamped yet goes
    /// unless `strict` (the task restarted since the close was decided).
    func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                windowIDs: Set<String>? = nil, strict: Bool = false) {
        let tabs: [(index: Int, branch: String?)] =
            pane(for: profileID)?.model.tabs.map { ($0.index, $0.worktreeBranch) }
            ?? runningSessions[profileID]?.tabs.map { ($0.index, $0.worktreeBranch) }
            ?? []
        for tab in tabs where tab.branch == worktreeBranch {
            guard let s = agentSessionStore.session(profileID: profileID, windowIndex: tab.index),
                  !s.isArchived, !s.isDeleted else { continue }
            if let ids = windowIDs {
                if let w = s.windowID { if !ids.contains(w) { continue } } else if strict { continue }
            }
            BACDebug.log("sessions", "archiving finished “\(s.title)” (\(worktreeBranch))")
            agentSessionStore.setArchived(s.id, true)
        }
    }

    // MARK: - Git worktrees

    //
    // All args are base64 (space-joined; base64 has no spaces) so paths and
    // pretty names with spaces/parens survive the guest's `set -- $arg` split.

    /// One positional guest field (empty → "-"; see `GuestCommand`).
    func b64(_ s: String) -> String { GuestCommand.arg(s) }

    /// Create a git worktree off `cwd`'s HEAD and open a tab in it running
    /// `tool`. `cwd` may itself be a worktree — the new branch descends from
    /// whatever's checked out there (recursive nesting). `prompt` (v3) is the
    /// agent's initial message; nil/empty → the sentinel "-".
    func requestCreateWorktree(cwd: String, slug: String, display: String,
                               tool: String, prompt: String?, in pane: SessionPane) {
        sendCommand("worktree-create \(b64(cwd)) \(b64(slug)) \(b64(display)) \(b64(tool)) \(b64(prompt ?? ""))", in: pane)
    }

    /// Merge `sourceBranch` into `targetBranch` (an ancestor) in a visible tab
    /// checked out at the target. The guest resolves the target's checkout from
    /// `mainRoot`; `display` labels the merge tab.
    func requestMergeWorktree(sourceBranch: String, targetBranch: String,
                              mainRoot: String, display: String, tool: String,
                              in pane: SessionPane) {
        sendCommand("worktree-merge \(b64(sourceBranch)) \(b64(targetBranch)) \(b64(mainRoot)) \(b64(display)) \(b64(tool))", in: pane)
    }

    /// Open a PR-authoring tab in the worktree's checkout: the agent gets a
    /// best-practices prompt (guest-side `_PR_PROMPT`) to review the branch,
    /// push it, and `gh pr create` against `targetBranch`. Only offered when
    /// the profile carries a GitHub token — that token is what authenticates
    /// `gh` inside the VM.
    func requestWorktreePR(sourceBranch: String, targetBranch: String,
                           mainRoot: String, display: String, tool: String,
                           in pane: SessionPane) {
        sendCommand("worktree-pr \(b64(sourceBranch)) \(b64(targetBranch)) \(b64(mainRoot)) \(b64(display)) \(b64(tool))", in: pane)
    }

    /// Remove a worktree and delete its branch (post-merge cleanup).
    func requestRemoveWorktree(mainRoot: String, branch: String, in pane: SessionPane) {
        sendCommand("worktree-remove \(b64(mainRoot)) \(b64(branch))", in: pane)
    }

    /// Spawn the agent in a conflicted merge checkout to resolve it (v3).
    func requestResolveWorktree(dir: String, tool: String, in pane: SessionPane) {
        sendCommand("worktree-resolve \(b64(dir)) \(b64(tool))", in: pane)
    }

    /// Open a plain terminal tab in a worktree's checkout — no agent, just a
    /// shell cd'd there so the user can inspect/test the worktree by hand.
    /// Shown nested under the worktree (the guest tags the window with
    /// @parent_branch only). The guest resolves the dir from the branch.
    func requestAttachTerminal(mainRoot: String, branch: String, in pane: SessionPane) {
        sendCommand("worktree-terminal \(b64(mainRoot)) \(b64(branch))", in: pane)
    }

    /// Queue a worktree command for a (possibly detached) session — the SSH/CLI
    /// path. Builds the same guest command as the GUI request functions but
    /// writes straight to the session's outbox, so no window/pane is needed.
    @MainActor
    /// The worktree branches of a workspace's open tabs — what an
    /// automation run's slot is checked against. [] when the workspace isn't
    /// running (nothing runs there), nil when its tabs can't be told (no
    /// window has its entry).
    /// Every worktree branch with an open tab in a running workspace: the
    /// window's tabs and the session roster's (a detached session has no
    /// window entry). [] when it isn't running.
    func openWorktreeBranches(profileID: UUID) -> [String] {
        guard let s = runningSessions[profileID] else { return [] }
        return s.tabs.compactMap(\.worktreeBranch) + (liveWorktreeBranches(profileID: profileID) ?? [])
    }

    func liveWorktreeBranches(profileID: UUID) -> [String]? {
        guard runningSessions[profileID] != nil else { return [] }
        guard let entry = unifiedWindow?.listModel.entries.first(where: { $0.id == profileID }) else { return nil }
        return entry.model.tabs.compactMap(\.worktreeBranch)
    }

    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool {
        guard let p = profileByNameOrID(profileNameOrID),
              let session = runningSessions[p.id],
              let outbox = session.sandbox.sessionDisk?.outboxDirectory else { return false }
        // Encoding lives in GuestCommand: every positional field is one
        // non-empty token (empty → "-") so the guest's whitespace split
        // can never shift later fields.
        guard let line = GuestCommand.line(action: action, args: args) else { return false }
        let file = outbox.appendingPathComponent("cmd-\(UUID().uuidString).txt")
        try? (line + "\n").write(to: file, atomically: true, encoding: .utf8)
        return true
    }

    /// Tab command for a (possibly detached) running session — the SSH/CLI
    /// counterpart of the GUI's ⌘T / tab switch. Queues the guest command
    /// (new-tab / select-tab / close-tab) to the session's outbox.
    @MainActor
    func automationTabCommand(profileNameOrID: String, action: String, index: Int) -> Bool {
        guard let p = profileByNameOrID(profileNameOrID),
              let session = runningSessions[p.id],
              let outbox = session.sandbox.sessionDisk?.outboxDirectory else { return false }
        let line: String
        switch action {
        case "new":    line = "new-tab"
        case "select": line = "select-tab \(index)"
        case "close":  line = "close-tab \(index)"
        default:       return false
        }
        let file = outbox.appendingPathComponent("cmd-\(UUID().uuidString).txt")
        try? (line + "\n").write(to: file, atomically: true, encoding: .utf8)
        return true
    }

    // MARK: Worktree dialogs

    /// A filesystem/branch-safe slug from a free-form task name.
    private func worktreeSlug(_ name: String) -> String { AgentSession.worktreeSlug(name) }

    /// "New worktree…" dialog: task name, tool, and an optional initial prompt.
    @MainActor
    func presentCreateWorktree(cwd: String, defaultTool: String, in pane: SessionPane) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("New worktree", comment: "")
        alert.informativeText = NSLocalizedString(
            "Creates a git worktree branched from this tab's current commit and opens a nested agent in it.",
            comment: "")
        alert.addButton(withTitle: NSLocalizedString("Create", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 96))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 68, width: 320, height: 24))
        nameField.placeholderString = NSLocalizedString("Task name (e.g. Website refactoring)", comment: "")
        let toolPopup = NSPopUpButton(frame: NSRect(x: 0, y: 36, width: 320, height: 24))
        let tools = ["claude", "codex", "grok", "kimi", "omp", "hermes", "muse"]
        toolPopup.addItems(withTitles: tools)
        toolPopup.selectItem(withTitle: tools.contains(defaultTool) ? defaultTool : "claude")
        let promptField = NSTextField(frame: NSRect(x: 0, y: 4, width: 320, height: 24))
        promptField.placeholderString = NSLocalizedString("Initial prompt (optional)", comment: "")
        container.addSubview(nameField)
        container.addSubview(toolPopup)
        container.addSubview(promptField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = nameField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let tool = toolPopup.titleOfSelectedItem ?? defaultTool
        let display = "\(name) (\(tool))"
        let prompt = promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        requestCreateWorktree(cwd: cwd, slug: worktreeSlug(name), display: display,
                              tool: tool, prompt: prompt.isEmpty ? nil : prompt, in: pane)
    }

    /// "Merge…" dialog: pick a destination along the ancestor chain. Defaults to
    /// the immediate parent; higher targets are flagged as skipping intermediates.
    @MainActor
    func presentMergeWorktree(tab: TabsModel.Tab, allTabs: [TabsModel.Tab], in pane: SessionPane) {
        guard let branch = tab.worktreeBranch, let mainRoot = tab.rootRepo else { return }
        // Ancestor chain: follow parentBranch through the sibling worktree tabs,
        // then terminate at the main repo (the last parentBranch that isn't a
        // worktree here). Each entry is (targetBranch, human label).
        var chain: [(branch: String, label: String)] = []
        var parentBranch = tab.parentBranch
        var guardCount = 0
        while let pb = parentBranch, !pb.isEmpty, guardCount < 8 {
            if let parent = allTabs.first(where: { $0.worktreeBranch == pb }) {
                chain.append((pb, parent.shownLabel))
                parentBranch = parent.parentBranch
            } else {
                chain.append((pb, String(format: NSLocalizedString("%@ (repo root)", comment: ""), pb)))
                break
            }
            guardCount += 1
        }
        guard !chain.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = String(
            format: NSLocalizedString("Merge “%@”", comment: ""), tab.shownLabel)
        alert.informativeText = NSLocalizedString(
            "Runs the merge in a new tab in the destination's checkout. Uncommitted work on the branch is committed first by the coding agent, so nothing is left behind; conflicts start the agent right there to resolve them. The worktree isn't discarded — use “Discard worktree” once you're happy.",
            comment: "")
        alert.addButton(withTitle: NSLocalizedString("Merge", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        // A GitHub token means the VM's `gh` is authenticated — offer opening
        // a PR instead of merging locally. The agent drives it from a
        // best-practices prompt (guest-side _PR_PROMPT).
        let canPR = pane.profile.hasGitHubCredential
        if canPR {
            alert.informativeText += "\n\n" + NSLocalizedString(
                "Create Pull Request instead pushes the branch and has the agent open a clean GitHub PR against the selected destination.",
                comment: "")
            alert.addButton(withTitle: NSLocalizedString("Create Pull Request", comment: ""))
        }

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 25))
        for (i, dest) in chain.enumerated() {
            // The immediate parent (index 0) is the safe default; anything above
            // skips the intermediate worktrees, which then won't get these changes.
            popup.addItem(withTitle: i == 0 ? dest.label
                : String(format: NSLocalizedString("%@  ⚠︎ skips intermediates", comment: ""), dest.label))
        }
        popup.selectItem(at: 0)
        alert.accessoryView = popup

        let response = alert.runModal()
        let target = chain[popup.indexOfSelectedItem]
        switch response {
        case .alertFirstButtonReturn:
            requestMergeWorktree(sourceBranch: branch, targetBranch: target.branch,
                                 mainRoot: mainRoot, display: tab.shownLabel,
                                 tool: pane.profile.tool.rawValue, in: pane)
        case .alertThirdButtonReturn where canPR:
            requestWorktreePR(sourceBranch: branch, targetBranch: target.branch,
                              mainRoot: mainRoot, display: tab.shownLabel,
                              tool: pane.profile.tool.rawValue, in: pane)
        default:
            return   // Cancel
        }
    }

    /// "Discard worktree" confirmation: remove the checkout + delete the branch.
    @MainActor
    func confirmRemoveWorktree(tab: TabsModel.Tab, in pane: SessionPane) {
        guard let branch = tab.worktreeBranch, let mainRoot = tab.rootRepo else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            format: NSLocalizedString("Discard worktree “%@”?", comment: ""), tab.shownLabel)
        alert.informativeText = String(
            format: NSLocalizedString(
                "Removes the checkout and deletes branch “%@”. Any commits on this branch that haven't been merged will be lost.",
                comment: ""), branch)
        alert.addButton(withTitle: NSLocalizedString("Discard", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        requestRemoveWorktree(mainRoot: mainRoot, branch: branch, in: pane)
        // Close the tab too — its cwd is about to vanish.
        if tab.index >= 0 { requestCloseTab(index: tab.index, in: pane) }
    }
}
