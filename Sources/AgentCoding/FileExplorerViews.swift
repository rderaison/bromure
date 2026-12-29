#if os(macOS)
import AppKit
#endif
import MarkdownUI
import SwiftUI
import UniformTypeIdentifiers

// The Files pane (right side of the unified window): the active tab's
// folder — the repo root when it sits in one — as a tree with IDE-style
// git-status coloring, ".." to go up, files that drag out to the Finder and
// a drop target that copies files in, plus a detail split showing a colored
// diff or a rendered preview (Markdown / highlighted source) of the selected
// file. Data arrives via FileExplorerModel over the guest shell vsock — see
// FileExplorer.swift.

struct FileExplorerPane: View {
    @Bindable var model: FileExplorerModel
    @Bindable var listModel: SessionListModel
    /// Called on repo transitions: true when the active tab ENTERS a git repo
    /// while the pane is closed (IDE-style auto-show), false when it LEAVES a
    /// repo for a non-repo directory (auto-collapse).
    let onAutoSetOpen: (Bool) -> Void
    /// Worktree actions for the selected workspace's active tab. When non-nil, a
    /// worktree action bar appears while the active tab is inside a git repo:
    /// New worktree… always, plus Merge / Delete when the active tab IS a
    /// worktree. Left nil in remote (fat-client) mode, where worktrees are
    /// managed from the sidebar.
    var onWorktreeAction: ((TabAction) -> Void)? = nil
    /// Browse this machine and folder (a session's), whatever the list
    /// selection says -- the iOS session and room stages, which don't run
    /// the sessions-first selection the desktop does.
    var pinnedContext: (profile: Profile.ID, cwd: String)? = nil
    /// Shown on its own, not as the side pane: the phone's Files sheet.
    /// Open (located, polling) while mounted, whatever the shared
    /// `filePaneOpen` / grid state says, and never auto-opens or -closes
    /// the side pane.
    var standalone = false

    /// The pane is on screen: a standalone sheet, the open side pane (not
    /// covered by the grid), or the pop-out viewer window.
    private var showing: Bool {
        standalone || (listModel.filePaneOpen && !listModel.gridSelected) || model.poppedOut
    }

    /// A Finder drag is over the pane.
    @State private var dropTargeted = false
    /// Repo the tree was last auto-expanded for (dirs containing changes).
    @State private var autoExpandedRepo: String?
    /// The (VM, repo) context the pane last auto-opened for. Keeps the 0.7s
    /// roster ticks from re-opening after a manual close: only a TRANSITION
    /// into a repo triggers, and leaving the repo re-arms it.
    @State private var lastAutoOpenKey: String?
    /// Last DEFINITIVE repo-ness (a live tab with a cwd). Detects the
    /// repo → non-repo edge for auto-collapse; unknown states (booting VM,
    /// empty selection, no roster yet) never count as "left the repo".
    @State private var wasInRepo = false

    /// The selected VM's active tab, live via @Observable.
    private var activeTab: TabsModel.Tab? {
        listModel.entries.first { $0.id == listModel.selectedID }?.model.activeTab
    }
    /// Sessions-first: the pane follows the SELECTED SESSION — its machine
    /// and its folder — whether or not its tab is the one on stage (an
    /// ended session's folder is still there to browse). Otherwise the
    /// selected machine's active tab, as in the classic layout.
    private var sessionContext: (profile: Profile.ID, cwd: String)? {
        // A room on stage: the focused cell's session.
        let pid: Profile.ID, cwd: String
        if let pinned = pinnedContext {
            pid = pinned.profile; cwd = pinned.cwd
        } else if listModel.sessionsFirst, listModel.selectedRoomID != nil,
           let p = listModel.roomFocusProfileID, let c = listModel.roomFocusCwd {
            pid = p; cwd = c
        } else {
            guard listModel.sessionsFirst, listModel.selectedSessionID != nil,
                  let p = listModel.selectedSessionProfileID,
                  let c = listModel.selectedSessionCwd else { return nil }
            pid = p; cwd = c
        }
        let home = "/home/ubuntu"
        let abs: String
        if cwd.isEmpty || cwd == "~" { abs = home }
        else if cwd.hasPrefix("~/") { abs = home + cwd.dropFirst(1) }
        else if cwd.hasPrefix("/") { abs = cwd }
        else { abs = home + "/" + cwd }
        return (pid, abs)
    }
    private var contextProfileID: Profile.ID? { sessionContext?.profile ?? listModel.selectedID }
    private var contextCwd: String? { sessionContext?.cwd ?? activeTab?.cwd }
    private var currentRepoRoot: String? {
        guard let tab = activeTab, tab.isGitRepo else { return nil }
        // The tab's repo only describes the session's folder when it IS the
        // session's tab.
        if let sc = sessionContext, listModel.selectedID != sc.profile || tab.cwd != sc.cwd { return nil }
        return tab.repoRoot
    }
    /// One key that captures everything the pane's context depends on; any
    /// change re-points the model and restarts the status polling task.
    private var contextKey: String {
        let id = contextProfileID?.uuidString ?? "-"
        return "\(id)|\(contextCwd ?? "-")|\(currentRepoRoot ?? "-")|\(listModel.filePaneOpen)|\(listModel.gridSelected)|\(model.poppedOut)|\(standalone)"
    }
    /// Auto-open watches only (VM, repo) — deliberately NOT filePaneOpen, so
    /// closing the pane doesn't retrigger the transition check.
    private var autoRepoKey: String {
        "\(listModel.selectedID?.uuidString ?? "-")|\(currentRepoRoot ?? "")"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            worktreeBar
            if let note = model.uploadNote {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(note).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button { model.uploadNote = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help(NSLocalizedString("Dismiss", comment: "files pane"))
                }
                .font(.system(size: 10.5))
                .padding(.horizontal, 10).padding(.vertical, 6)
                Divider().opacity(0.5)
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.platformWindowBackground)
        // Seam against the terminal — the pane owns its own divider line.
        .overlay(alignment: .leading) {
            Rectangle().fill(Color.platformSeparator).frame(width: 1)
        }
        // Drop files from the Finder anywhere on the pane: they land in the
        // folder on show.
        .overlay {
            if dropTargeted && model.canReceive {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.06)))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard model.canReceive else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in model.receive([url]) }
                }
            }
            return true
        }
        .onAppear {
            applyContext()
            handleRepoTransition()
        }
        .onChange(of: contextKey) { applyContext() }
        .onChange(of: autoRepoKey) { handleRepoTransition() }
        .onChange(of: model.loading) {
            // Auto-expand directories containing changes once per repo, when
            // the first listing lands. Additive only — the user's collapse
            // choices survive later refreshes.
            guard !model.loading, let repo = model.repoRoot, autoExpandedRepo != repo
            else { return }
            autoExpandedRepo = repo
            model.expand(Self.dirtyDirectories(model.rootNodes))
        }
        .task(id: contextKey) {
            // Poll while the pane is actually showing (not closed, not covered
            // by the grid) — or while the pop-out viewer window is up, which
            // shows this model regardless of the pane. 4s keeps the tree live
            // against agent edits without meaningfully loading the guest.
            guard showing, contextCwd != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { return }
                updateAgentTab()
                await model.pollRefresh()
            }
        }
    }

    private func applyContext() {
        guard standalone || listModel.filePaneOpen || model.poppedOut else {
            model.setLocation(profileID: nil, cwd: nil, repoRoot: nil)   // park while closed
            return
        }
        model.setLocation(profileID: contextProfileID, cwd: contextCwd, repoRoot: currentRepoRoot)
        updateAgentTab()
    }

    /// The diff pane's commenting UI targets the coding agent in the
    /// ACTIVE tab; a shell (or no tab) turns it off. The roster's label is
    /// "claude" for a bare agent but "Refactor website (claude)" once the
    /// agent sets a session title — match both, for every agent the guest
    /// roster recognizes. Worktree tabs are agent-launched by construction.
    private static let agentNames = ["claude", "codex", "grok", "kimi", "omp", "hermes", "muse",
                                     "kimi-code", "kimi-co", "aider",
                                     "goose", "amp", "opencode", "gemini",
                                     "cursor"]
    private func updateAgentTab() {
        model.agentTabIndex = activeTab.flatMap { tab in
            let l = tab.label.lowercased()
            let isAgent = Self.agentNames.contains(l)
                || Self.agentNames.contains { l.hasSuffix("(\($0))") }
            return (isAgent || tab.isWorktree) ? tab.index : nil
        }
        let target = model.agentTabIndex.flatMap { i in
            activeTab.map { PaneTarget.chat(window: i, windowID: nil, display: $0.display,
                                            worktree: $0.worktreeBranch) }
        }
        if model.agentTabTarget != target { model.agentTabTarget = target }
    }

    /// IDE-style auto-show/auto-hide, both edge-triggered so the 0.7s roster
    /// ticks can't fight a manual toggle:
    ///  - entering a repo (cd in, or switching to a tab sitting in one) while
    ///    closed → open. A manual close then wins for as long as the context
    ///    stays on that repo.
    ///  - leaving a repo for a definitively non-repo directory → close.
    /// Only a live tab with a cwd counts as definitive; unknown states (VM
    /// booting, nothing selected) change nothing in either direction.
    private func handleRepoTransition() {
        guard !standalone, let tab = activeTab, let cwd = tab.cwd, !cwd.isEmpty else { return }
        let inRepo = currentRepoRoot != nil
        defer { wasInRepo = inRepo }
        if inRepo {
            if !listModel.filePaneOpen, lastAutoOpenKey != autoRepoKey {
                lastAutoOpenKey = autoRepoKey
                onAutoSetOpen(true)
            }
        } else {
            lastAutoOpenKey = nil
            if wasInRepo, listModel.filePaneOpen {
                onAutoSetOpen(false)
            }
        }
    }

    private static func dirtyDirectories(_ nodes: [FileNode]) -> Set<String> {
        var result: Set<String> = []
        func walk(_ node: FileNode) {
            if node.isDirectory && node.containsChanges {
                result.insert(node.path)
                node.children.forEach(walk)
            }
        }
        nodes.forEach(walk)
        return result
    }

    // MARK: Worktree action bar

    /// Shown while the active tab is inside a git repo (and worktree actions are
    /// available). New worktree… always; Merge / Delete only when the active tab
    /// itself is a worktree.
    @ViewBuilder
    private var worktreeBar: some View {
        if currentRepoRoot != nil, let act = onWorktreeAction {
            HStack(spacing: 6) {
                Button { act(.newWorktree) } label: {
                    Label("New worktree…", systemImage: "arrow.branch")
                }
                .help("Create a git worktree branched from this tab's HEAD and open an agent in it")
                if activeTab?.isWorktree == true {
                    Button { act(.merge) } label: {
                        Label("Merge", systemImage: "arrow.triangle.merge")
                    }
                    .help("Merge this worktree's branch back into an ancestor")
                    Button { act(.removeWorktree) } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .help("Discard this worktree and delete its branch")
                }
                Spacer()
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            Divider().opacity(0.5)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            // ".." — the folder above, all the way up if need be.
            Button { model.goUp() } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(model.canGoUp ? Color.secondary : Color.secondary.opacity(0.35))
                    .frame(width: 18, height: 18)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
            }
            .buttonStyle(.plain)
            .disabled(!model.canGoUp)
            .help(NSLocalizedString("Up to the enclosing folder", comment: "files pane"))
            Text(folderTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.root.map(prettyGuestPath) ?? "")
            if let t = model.transferText {
                Text(t)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            UploadsBadge(model: model)
            if !model.statuses.isEmpty {
                Text("\(model.statuses.count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                    .help("\(model.statuses.count) changed files")
            }
            Spacer()
            Button {
                model.changedOnly.toggle()
            } label: {
                Image(systemName: model.changedOnly
                    ? "line.3.horizontal.decrease.circle.fill"
                    : "line.3.horizontal.decrease.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(model.changedOnly ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(model.changedOnly ? "Show all files" : "Show changed files only")
            Button {
                Task { await model.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Refresh now")
        }
        .padding(.leading, 10)
        .padding(.trailing, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// "~", "clock", or the repo's name — the folder on show, as its own name.
    private var folderTitle: String {
        guard let root = model.root else { return NSLocalizedString("Files", comment: "files pane") }
        let pretty = prettyGuestPath(root)
        if pretty == "~" || pretty == "/" { return pretty }
        return (pretty as NSString).lastPathComponent
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if model.root == nil {
            placeholder(icon: "folder.badge.questionmark",
                        text: NSLocalizedString("No session selected", comment: "files pane"))
        } else if model.loading && model.rootNodes.isEmpty {
            VStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                .frame(maxWidth: .infinity)
        } else if let err = model.loadError, model.rootNodes.isEmpty {
            placeholder(icon: "exclamationmark.triangle", text: err, retry: true)
        } else if model.selectedPath == nil {
            tree
        } else {
#if os(macOS)
            VSplitView {
                tree.frame(minHeight: 110, maxHeight: .infinity)
                FileDetailSection(model: model)
                    .frame(minHeight: 140, maxHeight: .infinity)
            }
#else
            VStack(spacing: 0) {
                tree.frame(minHeight: 110, maxHeight: .infinity)
                Divider()
                FileDetailSection(model: model)
                    .frame(minHeight: 140, maxHeight: .infinity)
            }
#endif
        }
    }

    private func placeholder(icon: String, text: String, retry: Bool = false) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: icon).font(.system(size: 24)).foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if retry {
                Button("Retry") { Task { await model.refresh() } }
                    .controlSize(.small)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
    }

    static let statusFailedText = "Git status failed here — changed files aren't marked"

    /// The changed-files list with nothing in it: "No changes" only when git
    /// could say so.
    static func changedEmptyText(statusFailed: Bool) -> String {
        statusFailed ? statusFailedText : "No changes"
    }

    static func offlineText(_ o: FileExplorerModel.Offline) -> (short: String, full: String) {
        let short = o == .suspended ? NSLocalizedString("VM suspended: files read from its disk", comment: "files pane")
            : NSLocalizedString("VM off: files read from its disk", comment: "files pane")
        switch o {
        case .suspended:
            return (short, NSLocalizedString("What the VM wrote just before may be missing. Changed files aren't marked until it's on. Dropping a file here starts it.", comment: "files pane: the VM is suspended"))
        case .disk:
            return (short, NSLocalizedString("Changed files aren't marked until the VM is on. Dropping a file here starts it.", comment: "files pane: the VM is off"))
        case .unsettled:
            return (short, NSLocalizedString("The VM wasn't shut down cleanly: what it wrote last may be missing.", comment: "files pane: the VM is off"))
        }
    }

    private var tree: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                if let o = model.offline {
                    let t = Self.offlineText(o)
                    Label(t.short, systemImage: o == .disk ? "power" : o == .suspended ? "pause.circle" : "exclamationmark.triangle")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .help(t.full)
                }
                if model.changedOnly {
                    let changed = model.statuses.keys.sorted()
                    if let o = model.offline {
                        Text(Self.offlineText(o).full)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .padding(8)
                    } else if changed.isEmpty {
                        // A status that failed marks nothing: that isn't "no
                        // changes" — say what it is, as the list's headline.
                        Text(LocalizedStringKey(Self.changedEmptyText(statusFailed: model.statusFailed)))
                            .font(.system(size: 11))
                            .foregroundStyle(model.statusFailed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                            .padding(8)
                    }
                    ForEach(changed, id: \.self) { path in
                        FileRow(name: path, depth: 0, isDirectory: false,
                                isExpanded: false, status: model.statuses[path],
                                isSelected: model.selectedPath == path,
                                onTap: { model.select(path) },
                                onDoubleTap: {},
                                dragPath: dragPath(path), model: model,
                                onDownload: model.canTransfer ? { model.saveToDownloads(path) } : nil,
                                onCopyPath: { copyPath(path) })
                    }
                } else {
                    if model.rootNodes.isEmpty, !model.loading {
                        Text(NSLocalizedString("Empty folder — drop files here to add some.", comment: "files pane"))
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                            .padding(8)
                    }
                    ForEach(Self.flatten(model.rootNodes, expanded: model.expandedDirs),
                            id: \.node.id) { item in
                        FileRow(name: item.node.name, depth: item.depth,
                                isDirectory: item.node.isDirectory,
                                isExpanded: model.expandedDirs.contains(item.node.path),
                                status: item.node.status,
                                containsChanges: item.node.containsChanges,
                                isSelected: model.selectedPath == item.node.path,
                                onTap: {
                                    if item.node.isDirectory {
                                        model.toggleExpanded(item.node.path)
                                    } else {
                                        model.select(item.node.path)
                                    }
                                },
                                onDoubleTap: {
                                    if item.node.isDirectory { model.enter(item.node.path) }
                                },
                                dragPath: item.node.isDirectory ? nil : dragPath(item.node.path), model: model,
                                onDownload: (model.canTransfer && !item.node.isDirectory)
                                    ? { model.saveToDownloads(item.node.path) } : nil,
                                onCopyPath: { copyPath(item.node.path) },
                                upload: model.upload(at: item.node.path))
                    }
                }
                // (Already the headline of an empty changed-files list.)
                if model.statusFailed, !(model.changedOnly && model.statuses.isEmpty) {
                    Text(LocalizedStringKey(Self.statusFailedText))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .padding(8)
                }
                if model.truncated {
                    Text("Tree truncated — repo has too many files to list")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .padding(8)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    /// The file a row drags out (nil: not draggable — no file service).
    private func dragPath(_ path: String) -> String? {
        model.canTransfer ? path : nil
    }

    private func copyPath(_ path: String) {
#if os(macOS)
        guard let root = model.root else { return }
        let full = (root as NSString).appendingPathComponent(path)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(full, forType: .string)
#endif
    }

    /// Depth-first flatten of the visible (expanded) tree — keeps the list
    /// lazy-friendly instead of nesting recursive view structs.
    static func flatten(_ nodes: [FileNode], expanded: Set<String>,
                        depth: Int = 0) -> [(node: FileNode, depth: Int)] {
        var rows: [(FileNode, Int)] = []
        for node in nodes {
            rows.append((node, depth))
            if node.isDirectory && expanded.contains(node.path) {
                rows.append(contentsOf: flatten(node.children, expanded: expanded,
                                                depth: depth + 1))
            }
        }
        return rows
    }
}

// MARK: - Uploads

/// Under a file's icon: how much of it is copied. A view of its own, like
/// the two below: a step of the copy redraws this, not the tree.
private struct UploadIconBar: View {
    let item: UploadItem
    var body: some View { UploadBar(fraction: item.state == .queued ? 0 : item.fraction) }
}

/// A row's end while its file is copied: how much, or the way to stop it.
private struct UploadRowEnd: View {
    let item: UploadItem
    let hovering: Bool
    var body: some View {
        #if os(macOS)
        if hovering { stop } else { amount }
        #else
        HStack(spacing: 6) { amount; stop }
        #endif
    }
    private var stop: some View {
        Button { UploadQueue.shared.cancel(item) } label: {
            Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString("Stop Copying", comment: "file upload"))
        .accessibilityLabel(NSLocalizedString("Stop Copying", comment: "file upload"))
    }
    @ViewBuilder private var amount: some View {
        if item.state == .queued {
            Image(systemName: "clock").font(.system(size: 9)).foregroundStyle(.tertiary)
        } else if item.progress.phase == .waiting {
            Image(systemName: "wifi.exclamationmark").font(.system(size: 9)).foregroundStyle(.orange)
        } else if let f = item.fraction {
            Text("\(Int(f * 100)) %").font(.system(size: 9.5)).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// In the header: the copies into this machine, wherever in it they go.
private struct UploadsBadge: View {
    let model: FileExplorerModel
    var body: some View {
        let all = model.uploads
        if let first = all.first {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.circle")
                Text("\(all.count)").monospacedDigit()
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .help(first.name + "\n" + first.detail)
            .contextMenu {
                Button(NSLocalizedString("Stop All Copies", comment: "files pane: uploads")) {
                    for i in all { UploadQueue.shared.cancel(i) }
                }
            }
        }
    }
}

// MARK: - Tree row

private struct FileRow: View {
    let name: String
    let depth: Int
    let isDirectory: Bool
    let isExpanded: Bool
    let status: GitFileStatus?
    var containsChanges = false
    let isSelected: Bool
    let onTap: () -> Void
    /// Folders: make this the folder on show.
    var onDoubleTap: () -> Void = {}
    /// Files: drag out to the Finder (a download on drop).
    var dragPath: String? = nil
    var model: FileExplorerModel? = nil
    var onDownload: (() -> Void)? = nil
    var onCopyPath: (() -> Void)? = nil
    /// The copy on its way here.
    var upload: UploadItem? = nil
    @State private var hovering = false

    var body: some View {
        rowBody
            .contentShape(Rectangle())
            // Not there yet: nothing to open.
            .onTapGesture(count: 2) { if upload == nil { onDoubleTap() } }
            .onTapGesture { if upload == nil { onTap() } }
            .onHover { hovering = $0 }
            .help(upload.map { name + "\n" + $0.detail } ?? name)
            .contextMenu {
                if let upload {
                    Button(NSLocalizedString("Stop Copying", comment: "file upload")) { UploadQueue.shared.cancel(upload) }
                }
                if let onDownload {
                    Button(NSLocalizedString("Save to Downloads", comment: "files pane"), action: onDownload)
                }
                if let onCopyPath {
                    Button(NSLocalizedString("Copy Path", comment: "files pane"), action: onCopyPath)
                }
                if isDirectory {
                    Button(NSLocalizedString("Show This Folder", comment: "files pane"), action: onDoubleTap)
                }
            }
#if os(macOS)
            .modifier(FileDragOutGesture(relPath: upload == nil ? dragPath : nil, model: dragPath == nil || upload != nil ? nil : model))
#endif
    }

    private var rowBody: some View {
        Group {
            HStack(spacing: 4) {
                if isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                } else {
                    Spacer().frame(width: 10)
                }
                Image(systemName: iconName)
                    .font(.system(size: 10))
                    .foregroundStyle(isDirectory ? Color.accentColor.opacity(0.8) : Color.secondary)
                    .opacity(upload == nil ? 1 : 0.6)
                    .frame(width: 14)
                    .padding(.bottom, upload == nil ? 0 : 4)
                    .overlay(alignment: .bottom) {
                        if let upload { UploadIconBar(item: upload).frame(width: 16, height: 3) }
                    }
                Text(name)
                    .font(.system(size: 11.5))
                    .foregroundStyle(nameColor)
                    .strikethrough(status == .deleted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 2)
                if let upload {
                    UploadRowEnd(item: upload, hovering: hovering)
                } else if let status {
                    Text(status.badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(status.tint)
                } else if containsChanges {
                    Circle().fill(Color.orange.opacity(0.7)).frame(width: 5, height: 5)
                }
            }
            .padding(.leading, CGFloat(depth) * 12 + 4)
            .padding(.trailing, 6)
            .padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(
                isSelected ? Color.accentColor.opacity(0.18)
                           : hovering ? Color.primary.opacity(0.06) : .clear))
        }
    }

    private var iconName: String {
        if isDirectory { return "folder" }
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "icns": return "photo"
        case "md", "markdown": return "doc.richtext"
        default: return "doc.text"
        }
    }

    private var nameColor: Color {
        if let status { return status.tint }
        return .primary
    }
}

// MARK: - Detail (diff / preview)

private struct FileDetailSection: View {
    @Bindable var model: FileExplorerModel
    /// True inside the pop-out viewer window: no pop-out/close-selection
    /// buttons (the window has its own chrome), and an idle placeholder
    /// instead of empty space when nothing is selected.
    var windowed = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            detailBody
        }
        .background(Color.platformWindowBackground)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text((model.selectedPath as NSString?)?.lastPathComponent ?? "")
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.selectedPath ?? "")
            if case .diff(let doc) = model.detail, doc.additions + doc.deletions > 0 {
                Text("+\(doc.additions)").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.green)
                Text("−\(doc.deletions)").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.red)
            }
            Spacer()
            if model.selectionHasDiff {
                Picker("", selection: Binding(
                    get: { model.detailMode },
                    set: { model.setDetailMode($0) })) {
                    Text("Diff").tag(FileExplorerModel.DetailMode.diff)
                    Text("File").tag(FileExplorerModel.DetailMode.preview)
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .frame(width: 110)
            }
            if !windowed {
#if os(macOS)
                Button { FileViewerWindowController.shared.show(model: model) } label: {
                    Image(systemName: "macwindow.badge.plus")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open in a separate window (full-screen capable)")
#endif
                Button { model.select(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var detailBody: some View {
        switch model.detail {
        case .none:
            if windowed {
                centered("Select a file in the Files pane")
            } else {
                Color.clear
            }
        case .loading:
            VStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                .frame(maxWidth: .infinity)
        case .diff(let doc):
            if doc.lines.isEmpty {
                centered("No changes against HEAD")
            } else {
                DiffView(document: doc, model: model,
                         filePath: model.selectedPath ?? "")
            }
        case .markdown(let text):
            ScrollView {
                Markdown(text)
                    .markdownTheme(.gitHub)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.platformTextBackground)
        case .code(let text, let language):
            CodePreview(text: text, language: language)
        case .media(let path, let reader):
            ScrollView {
                // A video waits for Play, as in the chat: a click on a
                // 500 MB movie shouldn't start fetching it.
                MediaView(path: path, expanded: DisplayMediaKind(path: path) != .video)
                    .environment(\.displayFileReader, reader)
                    .padding(10)
            }
            // A new file is a new view: its own player and loading state.
            .id(reader.cacheKey(path))
            .background(Color.platformTextBackground)
        case .binary:
            centered("Binary file")
        case .tooLarge:
            centered("File is too large to preview")
        case .error(let message):
            centered(message)
        }
    }

    private func centered(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
    }
}

// MARK: - Pop-out viewer window

/// One floating, full-screen-capable window hosting the pane's detail
/// section (diff / preview). Shares the pane's model, so it follows the
/// pane's selection live; `model.poppedOut` keeps the model un-parked and
/// its git polling running even while the pane itself is collapsed. The
/// green traffic light (or double-tap on the title bar) takes it full
/// screen — the point of popping out.
#if os(macOS)
@MainActor
final class FileViewerWindowController: NSObject, NSWindowDelegate {
    static let shared = FileViewerWindowController()
    private var window: NSWindow?
    private var model: FileExplorerModel?

    func show(model: FileExplorerModel) {
        if self.model !== model {
            self.model?.poppedOut = false
            self.model = model
        }
        model.poppedOut = true
        let hosting = NSHostingController(
            rootView: FileViewerWindowContent(model: model))
        if let window {
            window.contentViewController = hosting
        } else {
            let w = NSWindow(contentViewController: hosting)
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.collectionBehavior.insert(.fullScreenPrimary)
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 900, height: 640))
            w.center()
            // After the defaults above so a saved frame wins when present.
            w.setFrameAutosaveName("ACFileViewerWindow")
            w.delegate = self
            window = w
        }
        updateTitle()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Title follows the shown file; the content view pings on selection
    /// changes.
    func updateTitle() {
        guard let window else { return }
        let name = (model?.selectedPath as NSString?)?.lastPathComponent
        window.title = name ?? "File Viewer"
    }

    func windowWillClose(_ notification: Notification) {
        model?.poppedOut = false
        model = nil
        window?.delegate = nil
        window = nil
    }
}

private struct FileViewerWindowContent: View {
    @Bindable var model: FileExplorerModel

    var body: some View {
        FileDetailSection(model: model, windowed: true)
            .frame(minWidth: 480, minHeight: 320)
            .onChange(of: model.selectedPath) {
                FileViewerWindowController.shared.updateTitle()
            }
    }
}

// MARK: - Colored diff

#endif

private struct DiffView: View {
    let document: DiffDocument
    var model: FileExplorerModel
    let filePath: String

    /// The line id whose inline comment editor is open.
    @State private var composing: Int?
    @State private var draft = ""

    private var canComment: Bool { model.agentTabIndex != nil }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(document.lines) { line in
                    DiffLineRow(
                        line: line,
                        annotatable: canComment && line.newLine != nil
                            && (line.kind == .addition || line.kind == .context),
                        onAnnotate: {
                            draft = ""
                            composing = composing == line.id ? nil : line.id
                        })
                    ForEach(model.reviewDrafts.filter {
                        $0.file == filePath && $0.line == line.newLine
                            && line.newLine != nil && line.kind != .hunk
                    }) { d in
                        DiffDraftRow(draft: d) { model.removeReviewDraft(d.id) }
                    }
                    if composing == line.id, let n = line.newLine {
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 10))
                                .foregroundStyle(.purple)
                            TextField(String(format: NSLocalizedString(
                                "Comment on line %d", comment: "diff pane"), n),
                                text: $draft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11))
                                .onSubmit { addDraft(n) }
                            Button(NSLocalizedString("Add", comment: "diff pane")) {
                                addDraft(n)
                            }
                            .controlSize(.small)
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                            Button {
                                composing = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.purple.opacity(0.06))
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .background(Color.platformTextBackground)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if canComment && !model.reviewDrafts.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.purple)
                    Text(TaskPlurals.commentsDrafted(model.reviewDrafts.count))
                        .font(.system(size: 11))
                    Spacer(minLength: 8)
                    Button(NSLocalizedString("Discard", comment: "diff pane")) {
                        model.reviewDrafts.removeAll()
                    }
                    .controlSize(.small)
                    Button {
                        Task { _ = await model.submitReviewDrafts() }
                    } label: {
                        if model.sendingReview {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(NSLocalizedString("Send to agent", comment: "diff pane"),
                                  systemImage: "arrow.up.circle.fill")
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .disabled(model.sendingReview)
                    .help(NSLocalizedString(
                        "Types every drafted comment into the coding agent running in the active tab.",
                        comment: "diff pane"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(.bar)
            }
        }
    }

    private func addDraft(_ line: Int) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.addReviewDraft(file: filePath, line: line, text: text)
        draft = ""
        composing = nil
    }
}

/// A drafted comment pinned under the diff line it annotates.
private struct DiffDraftRow: View {
    let draft: FileExplorerModel.ReviewDraft
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "bubble.left.fill")
                .font(.system(size: 9))
                .foregroundStyle(.purple)
                .padding(.top, 2)
            Text(draft.text)
                .font(.system(size: 11))
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button(action: onDelete) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 78)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(Color.purple.opacity(0.05))
    }
}

private struct DiffLineRow: View {
    let line: DiffDocument.Line
    var annotatable = false
    var onAnnotate: () -> Void = {}

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Button(action: onAnnotate) {
                Image(systemName: "plus.bubble")
                    .font(.system(size: 9))
                    .foregroundStyle(.purple)
                    .opacity(hovering && annotatable ? 1 : 0)
                    .frame(width: 14)
            }
            .buttonStyle(.plain)
            .disabled(!annotatable)
            .help(NSLocalizedString("Comment on this line", comment: "diff pane"))
            gutter(line.oldLine)
            gutter(line.newLine)
            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 6)
                .padding(.vertical, 0.5)
        }
        .background(backgroundColor)
        .onHover { hovering = $0 }
    }

    private func gutter(_ number: Int?) -> some View {
        Text(number.map(String.init) ?? "")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 34, alignment: .trailing)
    }

    private var backgroundColor: Color {
        switch line.kind {
        case .addition: .green.opacity(0.13)
        case .deletion: .red.opacity(0.13)
        case .hunk: .blue.opacity(0.07)
        case .context, .meta: .clear
        }
    }

    private var textColor: Color {
        switch line.kind {
        case .hunk: .blue.opacity(0.8)
        case .meta: .secondary
        default: .primary
        }
    }
}

// MARK: - Source preview (Highlightr)

/// One shared highlight.js context; JavaScriptCore setup is ~100ms, so it's
/// created once and reused off the main actor.
private actor CodeHighlighter {
    static let shared = CodeHighlighter()
#if os(macOS)
    // Highlightr (JavaScriptCore + highlight.js) ships in the macOS app's
    // resource bundle. The iOS client skips it — the preview falls back to
    // the plain monospaced path — to keep the port free of that bundle.
    private var highlightr: Highlightr?
    private var themeName: String?

    func highlight(_ text: String, language: String, dark: Bool)
        -> (text: NSAttributedString, background: PlatformColor)? {
        guard let h = highlightr ?? Highlightr() else { return nil }
        highlightr = h
        let theme = dark ? "atom-one-dark" : "xcode"
        if themeName != theme {
            h.setTheme(to: theme)
            h.theme.setCodeFont(PlatformFont.monospacedSystemFont(ofSize: 11.5, weight: .regular))
            themeName = theme
        }
        guard let attributed = h.highlight(text, as: language, fastRender: true)
        else { return nil }
        return (attributed, h.theme.themeBackgroundColor ?? .platformTextBackgroundColor)
    }
#else
    func highlight(_ text: String, language: String, dark: Bool)
        -> (text: NSAttributedString, background: PlatformColor)? { nil }
#endif
}

private struct CodePreview: View {
    let text: String
    let language: String?
    @Environment(\.colorScheme) private var colorScheme
    @State private var rendered: (text: NSAttributedString, background: PlatformColor)?

    var body: some View {
        Group {
            if let rendered {
                AttributedTextView(text: rendered.text, background: rendered.background)
            } else {
                // Plain monospaced while highlighting (or when no language).
                AttributedTextView(text: Self.plain(text), background: nil)
            }
        }
        .task(id: "\(language ?? "")|\(colorScheme == .dark)|\(text.hashValue)") {
            guard let language else {
                rendered = nil
                return
            }
            rendered = await CodeHighlighter.shared.highlight(
                text, language: language, dark: colorScheme == .dark)
        }
    }

    static func plain(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: PlatformFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: PlatformColor.platformLabel,
        ])
    }
}

/// Selectable, read-only text view — SwiftUI Text chokes on multi-hundred-KB
/// attributed strings; TextKit doesn't.
#if os(macOS)
private struct AttributedTextView: NSViewRepresentable {
    let text: NSAttributedString
    let background: NSColor?

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.textStorage?.isEqual(to: text) != true {
            textView.textStorage?.setAttributedString(text)
        }
        let bg = background ?? .textBackgroundColor
        textView.backgroundColor = bg
        scroll.backgroundColor = bg
    }
}
#else
/// UITextView twin of the macOS wrapper — same contract: selectable,
/// read-only, scrollable, tinted background.
private struct AttributedTextView: UIViewRepresentable {
    let text: NSAttributedString
    let background: PlatformColor?

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        textView.adjustsFontForContentSizeCategory = false
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        if textView.attributedText?.isEqual(to: text) != true {
            textView.attributedText = text
        }
        textView.backgroundColor = background ?? .systemBackground
    }
}
#endif
