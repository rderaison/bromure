import SwiftUI

// MARK: - Sidebar section

/// Red numeric badge for the sidebar sections — "N items need you".
/// Renders nothing at zero.
/// A relative timestamp that stays current. A plain formatted string only
/// re-renders when something else invalidates the view tree, so a quiet
/// board shows "started 1 sec ago" forever — this recomputes on a timer.
struct RelativeTimeText: View {
    /// Format with one %@ placeholder for the relative time ("started %@"),
    /// or nil for the bare relative time.
    var format: String?
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let rel = date.formatted(.relative(presentation: .named))
            Text(format.map { String(format: $0, rel) } ?? rel)
        }
    }
}

struct SidebarAttentionBadge: View {
    let count: Int
    var tint: Color = .red

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(tint))
        }
    }
}

/// The one shape every sidebar section header has — Sessions, Archived,
/// Tasks, Automations, Virtual Machines, Kubernetes, Registries:
///
///   [›] TITLE [attention badges]  ………………  count  [+]
///
/// A foldable section shows the chevron and its title toggles the fold; a
/// board section's title opens the board (tinted while it's on stage).
/// Badges right after the title are what needs the user (red), what's
/// waiting for a review (orange) or what's alive (green); the count at the
/// right is the section's size, plain; "+" creates, when the section can.
struct SidebarSectionHeader: View {
    let title: String
    /// A shorter title for a narrowed sidebar ("VMs"), tried second.
    var narrowTitle: String? = nil
    /// nil = not foldable (no chevron); else the fold's state.
    var expanded: Bool? = nil
    /// Tint the title (a board that is the stage surface).
    var selected = false
    /// (count, tint) pills after the title; zero counts are skipped.
    var badges: [(Int, Color)] = []
    var count: Int? = nil
    var help: String = ""
    let onTitle: () -> Void
    var onAdd: (() -> Void)? = nil
    var addHelp: String = ""
    var topPadding: CGFloat = 12

    private func titleText(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .textCase(.uppercase)
            .tracking(0.7)
            .lineLimit(1)
            .fixedSize()
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTitle) {
                HStack(spacing: 6) {
                    if let expanded {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 10)
                    }
                    if let narrowTitle {
                        ViewThatFits(in: .horizontal) {
                            titleText(title)
                            titleText(narrowTitle)
                        }
                    } else {
                        titleText(title)
                    }
                    ForEach(Array(badges.enumerated()), id: \.offset) { _, b in
                        SidebarAttentionBadge(count: b.0, tint: b.1)
                    }
                    Spacer(minLength: 0)
                    if let count, count > 0 {
                        Text("\(count)")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            if let onAdd {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(addHelp)
            } else {
                // Keep the count column aligned with the sections that have "+".
                Color.clear.frame(width: 16, height: 16)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.top, topPadding)
        .padding(.bottom, 4)
    }
}

/// "Automations" — a board-first sidebar section: header (title opens the
/// board, "+" creates) plus ONE status row with the pulse — running, soonest
/// next fire — and a red badge by the title when runs need the user.
/// The per-automation rows are gone: they duplicated the board's Scheduled
/// column, and the board is one click (or ⇧⌘A) away.
struct AutomationsSection: View {
    var store: ScheduledAutomationStore
    @Bindable var model: SessionListModel
    /// New (untriaged) repository-watch findings — an orange pill.
    var openFindings: Int = 0
    let onNew: () -> Void
    /// Open the kanban board (Scheduled / In Progress / Done) in the stage.
    let onShowBoard: () -> Void

    private static let fireFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE HH:mm"
        return f
    }()

    /// Live launched runs and their agent status — resolved through the
    /// sidebar's tab models, same matching as the board.
    private var liveRuns: [AgentStatus] {
        store.runs.compactMap { run in
            guard run.outcome == .launched, run.completedAt == nil,
                  let slug = run.branchSlug,
                  let pid = run.runProfileID
                      ?? store.automation(run.automationID)?.profileID,
                  let entry = model.entries.first(where: { $0.id == pid })
            else { return nil }
            return entry.model.tabs.first {
                AutomationBoard.branchMatches($0.worktreeBranch, slug: slug)
            }?.agentStatus
        }
    }

    /// What the badge counts: the board's Needs Attention column
    /// (unacknowledged failed/blocked runs) plus live agents waiting on
    /// the user.
    private var attentionCount: Int {
        let parked = store.runs.filter {
            ($0.outcome == .failed || $0.outcome == .blocked)
                && $0.acknowledgedAt == nil
        }.count
        return parked + liveRuns.filter { $0 == .needsInput }.count
    }

    /// The pulse (the header carries the count): running, soonest next fire.
    private var statusLine: String {
        var parts: [String] = []
        let running = liveRuns.count
        if running > 0 {
            parts.append(String(format: NSLocalizedString("%d running", comment: ""), running))
        }
        if let next = store.automations.filter(\.enabled)
            .compactMap({ store.nextFire(for: $0.id) }).min() {
            // Local time — with its zone named when the schedules run on
            // another clock (the host's): "16:00" alone read as the host's.
            let zone = AutomationDescriber.differs(store.scheduleTimeZone, .current, at: next)
                ? " " + AutomationDescriber.zoneName(.current, at: next) : ""
            parts.append(String(format: NSLocalizedString("next %@", comment: ""),
                                Self.fireFormatter.string(from: next) + zone))
        }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        // Name the destination, not a "board" the hub never calls itself.
        return store.automations.isEmpty
            ? NSLocalizedString("No automations yet", comment: "")
            : NSLocalizedString("Open Automations", comment: "automations sidebar")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            // The title itself opens the board — the icon alone was easy
            // to miss.
            SidebarSectionHeader(title: NSLocalizedString("Automations", comment: "sidebar section"),
                                 selected: model.automationBoardSelected,
                                 badges: [(attentionCount, .red), (openFindings, .orange)],
                                 count: store.automations.count,
                                 help: NSLocalizedString("Open Automations (⇧⌘A)", comment: ""),
                                 onTitle: onShowBoard,
                                 onAdd: onNew,
                                 addHelp: NSLocalizedString("New automation", comment: ""))

            Button(action: onShowBoard) {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.badge.clock")
                        .font(.system(size: 11))
                        .foregroundStyle(attentionCount > 0 ? .red : .secondary)
                    Text(statusLine)
                        .font(.system(size: 12))
                        .foregroundStyle(model.automationBoardSelected ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(model.automationBoardSelected
                      ? Color.accentColor.opacity(0.16) : .clear))
        }
    }
}

/// "Weekdays 9:00" / "Fri 17:00" / "PR · owner/repo" — the row's one-line
/// trigger summary. The time is the host's (`timeZone`): named when the
/// viewer is elsewhere ("Daily 3:00 EDT").
func scheduleSummary(_ a: ScheduledAutomation, timeZone: TimeZone = .current) -> String {
    switch a.trigger {
    case .githubPullRequest, .githubIssue:
        let kind = a.trigger == .githubIssue ? "Issue" : "PR"
        return "\(kind) · " + (a.githubRepo.isEmpty ? "?" : a.githubRepo)
    case .githubCommit:
        var s = "Commit · " + (a.githubRepo.isEmpty ? "?" : a.githubRepo)
        if !a.filters.commitSubfolder.isEmpty { s += "/" + a.filters.commitSubfolder }
        return s
    case .linearIssue:
        var parts = ["Linear"]
        if !a.linearTeam.isEmpty { parts.append(a.linearTeam.uppercased()) }
        parts.append(a.assignmentFilter == .assignedToMe
                     ? NSLocalizedString("Mine", comment: "linear row summary")
                     : NSLocalizedString("Unassigned", comment: "linear row summary"))
        return parts.joined(separator: " · ")
    case .afterAutomation:
        return NSLocalizedString("Chained", comment: "row summary")
    case .schedule:
        break
    }
    let now = Date()
    let zone = AutomationDescriber.differs(timeZone, .current, at: now)
        ? " " + AutomationDescriber.zoneName(timeZone, at: now) : ""
    let time = String(format: "%d:%02d", a.hour, a.minute) + zone
    switch a.frequency {
    case .interval:
        let m = max(5, a.intervalMinutes)
        return m % 60 == 0
            ? String(format: NSLocalizedString("Every %dh", comment: ""), m / 60)
            : String(format: NSLocalizedString("Every %dm", comment: ""), m)
    case .daily:    return String(format: NSLocalizedString("Daily %@", comment: ""), time)
    case .weekdays: return String(format: NSLocalizedString("Weekdays %@", comment: ""), time)
    case .weekly:
        let symbols = Calendar.current.shortWeekdaySymbols
        let day = symbols[(min(max(a.weekday, 1), 7)) - 1]
        return "\(day) \(time)"
    }
}

extension AutomationRunRecord.Outcome {
    var glyph: String {
        switch self {
        case .launched: return "checkmark.circle"
        case .skipped:  return "forward.end"
        case .failed:   return "xmark.circle"
        case .blocked:  return "shield.slash"
        }
    }
    var tint: Color {
        switch self {
        case .launched: return .green
        case .skipped:  return .secondary
        case .failed:   return .red
        case .blocked:  return .red
        }
    }
    var helpText: String {
        switch self {
        case .launched: return NSLocalizedString("Last run launched", comment: "")
        case .skipped:  return NSLocalizedString("Last run skipped (Mac was asleep)", comment: "")
        case .failed:   return NSLocalizedString("Last run failed", comment: "")
        case .blocked:  return NSLocalizedString("Last item blocked by the prompt-injection screen", comment: "")
        }
    }
}

/// Right-click "New automation…" on a terminal tab: seeds the editor with
/// that tab's workspace and working directory.
struct AutomationPrefill: Sendable {
    var profileID: UUID
    /// Guest path of the tab's cwd.
    var repoPath: String
}

// MARK: - Editor

/// The automation editor, shown as a stage overlay. Sections mirror the
/// agreed design: Workspace (first — it decides which triggers and agents
/// are available), Trigger, Task, unattended-run warnings, recent runs.
/// Guardrail overrides and macOS notifications are follow-ups — the
/// permissions section links to the workspace's settings instead.
/// The lists a workspace's GitHub token or Linear key can see, for an
/// editor that doesn't hold them: a fat client mirrors workspaces without
/// their credentials, so it asks its host (`POST /automation-sources`).
/// Without this the editor knew the token existed, never fetched, and
/// spun on "loading repositories…" for good.
struct AutomationSources {
    /// {profile, kind, repo?, branch?} → the host's reply.
    var call: (_ body: [String: Any]) async throws -> [String: Any]

    private func items(_ profileID: UUID, _ kind: String, _ extra: [String: Any] = [:]) async throws -> [String: Any] {
        var body = extra
        body["profile"] = profileID.uuidString
        body["kind"] = kind
        let reply = try await call(body)
        // The asking view moved on while the host looked (a fat client's
        // read can't be interrupted): never its answer.
        try Task.checkCancellation()
        return reply
    }
    func repos(_ pid: UUID) async throws -> [String] {
        try await items(pid, "repos")["items"] as? [String] ?? []
    }
    func branches(_ pid: UUID, repo: String) async throws -> [String] {
        try await items(pid, "branches", ["repo": repo])["items"] as? [String] ?? []
    }
    /// nil: the tree was too big to list (free text), as locally.
    func directories(_ pid: UUID, repo: String, branch: String) async throws -> [String]? {
        let r = try await items(pid, "dirs", ["repo": repo, "branch": branch])
        return r["truncated"] as? Bool == true ? nil : (r["items"] as? [String] ?? [])
    }
    func teams(_ pid: UUID) async throws -> [LinearPoller.LinearTeam] {
        ((try await items(pid, "teams")["items"] as? [[String: Any]]) ?? []).compactMap {
            guard let k = $0["key"] as? String, let n = $0["name"] as? String else { return nil }
            return LinearPoller.LinearTeam(key: k, name: n)
        }
    }
    func projects(_ pid: UUID) async throws -> [LinearPoller.LinearProject] {
        ((try await items(pid, "projects")["items"] as? [[String: Any]]) ?? []).compactMap {
            guard let i = $0["id"] as? String, let n = $0["name"] as? String else { return nil }
            return LinearPoller.LinearProject(id: i, name: n)
        }
    }
}

struct AutomationEditorView: View {
    var store: ScheduledAutomationStore
    /// Snapshot of the delegate's profiles at presentation time.
    let profiles: [Profile]
    /// Which tokens a workspace holds, when `profiles` can't say (a fat
    /// client mirrors workspaces without their credentials). nil, or nil
    /// for a workspace: read the profile.
    let credentials: ((UUID) -> (github: Bool, linear: Bool)?)?
    /// The Bromure Sidecar Macs among `profiles`: schedule and chained
    /// triggers only (`TriggerKind.runsOnSidecar`).
    let sidecarIDs: Set<UUID>
    /// The agents a workspace can run (its Models settings and sign-ins
    /// included); nil: the workspace's own list.
    let toolSpecs: ((Profile) -> [Profile.ToolSpec])?
    /// Where the token-backed lists come from when `profiles` has no token
    /// (a fat client). nil: fetched here with the profile's token.
    let sources: AutomationSources?
    /// The workspace's folders, for "Choose…" by the folder field (the
    /// new-session browser's source): nil hides the button.
    let listFolders: ((UUID, String) async -> [String]?)?
    @State private var folderPicker = false
    let onSave: (ScheduledAutomation) -> Void
    let onRunNow: (ScheduledAutomation) -> Void
    let onDelete: (UUID) -> Void
    let onEditWorkspace: (UUID) -> Void
    /// Fires whenever the draft starts/stops differing from what's stored,
    /// so the AppKit host can warn before tearing down an edited draft.
    let onDirtyChange: (Bool) -> Void
    /// Back to where the editor was opened from (the Automations hub); nil
    /// hides the back button (a host with its own chrome).
    let onClose: (() -> Void)?
    /// Compact = iPhone portrait → trigger pills scroll horizontally.
    @Environment(\.horizontalSizeClass) private var hSize
    private var compact: Bool { hSize == .compact }

    @State private var draft: ScheduledAutomation
    /// The draft as presented — the baseline for the dirty check.
    private let original: ScheduledAutomation
    private let isNew: Bool

    /// Repo/team dropdown state: nil = loading, [] with error = fetch failed
    /// (fall back to the free-text field). Fetched with the workspace token,
    /// so a populated list is also proof the token works.
    @State private var repoChoices: [String]?
    @State private var repoLoadError: String?
    @State private var teamChoices: [LinearPoller.LinearTeam]?
    @State private var teamLoadError: String?
    @State private var projectChoices: [LinearPoller.LinearProject]?
    /// Branches / directories for the selected repo. nil = loading; a nil
    /// dirChoices with dirsUnavailable = the tree was too big, use free text.
    @State private var branchChoices: [String]?
    @State private var dirChoices: [String]?
    @State private var filtersExpanded = false

    /// A persistent caption above a control — TextFields only show their
    /// title as disappearing placeholder text, which left fields unlabeled.
    @ViewBuilder
    private func captioned(_ title: String,
                           @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            content()
        }
    }

    /// The workspace's usable github.com token, if any.
    private var githubToken: String? {
        selectedProfile?.gitHTTPSCredentials.first(where: { cred in
            guard cred.isUsable else { return false }
            let h = cred.host.lowercased()
            return h == "github.com" || h.hasSuffix(".github.com")
        })?.token
    }

    /// Branch dropdown (from the fetched list) with a free-text fallback.
    /// `anyLabel` names the empty option — "Any branch" vs "Default branch".
    @ViewBuilder
    private func branchField(_ caption: String, selection: Binding<String>,
                             anyLabel: String) -> some View {
        captioned(caption) {
            if let branches = branchChoices, !branches.isEmpty {
                Picker("", selection: selection) {
                    Text(anyLabel).tag("")
                    if !selection.wrappedValue.isEmpty,
                       !branches.contains(selection.wrappedValue) {
                        Text(selection.wrappedValue).tag(selection.wrappedValue)
                    }
                    ForEach(branches, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
            } else {
                TextField("", text: selection, prompt: Text(verbatim: "main"))
            }
        }
    }

    /// Subfolder dropdown (from the repo tree) with a free-text fallback for
    /// huge/truncated trees.
    @ViewBuilder
    private var subfolderField: some View {
        let caption = NSLocalizedString(
            "Subfolder — fire only for commits that touch this folder", comment: "")
        captioned(caption) {
            if let dirs = dirChoices, !dirs.isEmpty {
                Picker("", selection: $draft.filters.commitSubfolder) {
                    Text(NSLocalizedString("Whole repository", comment: "")).tag("")
                    if !draft.filters.commitSubfolder.isEmpty,
                       !dirs.contains(draft.filters.commitSubfolder) {
                        Text(draft.filters.commitSubfolder).tag(draft.filters.commitSubfolder)
                    }
                    ForEach(dirs, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
            } else {
                TextField("", text: $draft.filters.commitSubfolder,
                          prompt: Text(verbatim: "services/api"))
            }
        }
    }

    init(store: ScheduledAutomationStore,
         profiles: [Profile],
         credentials: ((UUID) -> (github: Bool, linear: Bool)?)? = nil,
         sidecarIDs: Set<UUID> = [],
         toolSpecs: ((Profile) -> [Profile.ToolSpec])? = nil,
         sources: AutomationSources? = nil,
         listFolders: ((UUID, String) async -> [String]?)? = nil,
         editing id: UUID?,
         prefill: AutomationPrefill? = nil,
         initialTrigger: ScheduledAutomation.TriggerKind? = nil,
         onSave: @escaping (ScheduledAutomation) -> Void,
         onRunNow: @escaping (ScheduledAutomation) -> Void,
         onDelete: @escaping (UUID) -> Void,
         onEditWorkspace: @escaping (UUID) -> Void,
         onDirtyChange: @escaping (Bool) -> Void = { _ in },
         onClose: (() -> Void)? = nil) {
        self.store = store
        self.profiles = profiles
        self.credentials = credentials
        self.sidecarIDs = sidecarIDs
        self.toolSpecs = toolSpecs
        self.sources = sources
        self.listFolders = listFolders
        self.onSave = onSave
        self.onRunNow = onRunNow
        self.onDelete = onDelete
        self.onEditWorkspace = onEditWorkspace
        self.onDirtyChange = onDirtyChange
        self.onClose = onClose
        if let id, let existing = store.automation(id) {
            _draft = State(initialValue: existing)
            original = existing
            _filtersExpanded = State(
                initialValue: existing.filters != ScheduledAutomation.TriggerFilters())
            isNew = false
        } else {
            var fresh = ScheduledAutomation(
                profileID: prefill?.profileID ?? profiles.first?.id ?? UUID())
            if let prefill {
                fresh.repoPath = Self.displayGuestPath(prefill.repoPath)
            }
            if let owner = profiles.first(where: { $0.id == fresh.profileID }) {
                fresh.tool = owner.tool
                // An event kind the workspace can't poll falls back to a schedule.
                if let t = initialTrigger {
                    let hasGH = owner.hasGitHubCredential
                    let hasLinear = !owner.linearToken.isEmpty
                    if t == .schedule || t == .afterAutomation
                        || (t.isGitHub && hasGH) || (t == .linearIssue && hasLinear) {
                        fresh.trigger = t
                    } else if t != .schedule {
                        fresh.trigger = hasGH ? .githubPullRequest : (hasLinear ? .linearIssue : .schedule)
                    }
                }
            }
            _draft = State(initialValue: fresh)
            original = fresh
            isNew = true
        }
    }

    /// "/home/ubuntu/foo" → "~/foo" for the repo-path field.
    private static func displayGuestPath(_ path: String) -> String {
        let home = "/home/ubuntu"
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    private var selectedProfile: Profile? {
        profiles.first { $0.id == draft.profileID }
    }

    /// Agents this workspace can run — set up in it, or through the Models
    /// settings or a shared sign-in, as a new session counts them.
    private var toolChoices: [Profile.ToolSpec] {
        guard let p = selectedProfile else { return [] }
        return toolSpecs?(p) ?? p.allToolSpecs
    }

    private var selectedSpec: Profile.ToolSpec? {
        toolChoices.first { $0.tool == draft.tool }
    }

    private var askLabels: [String] {
        selectedProfile?.askBeforeUseCredentialLabels ?? []
    }

    /// The chosen workspace is a Bromure Sidecar Mac.
    private var onSidecar: Bool { sidecarIDs.contains(draft.profileID) }

    private var hasGitHubToken: Bool {
        guard let p = selectedProfile, !onSidecar else { return false }
        return credentials?(p.id)?.github ?? p.hasGitHubCredential
    }

    private var hasLinearToken: Bool {
        guard let p = selectedProfile, !onSidecar else { return false }
        return credentials?(p.id)?.linear ?? !p.linearToken.isEmpty
    }

    /// Whether the workspace has the credential a trigger kind needs.
    private func triggerAvailable(_ kind: ScheduledAutomation.TriggerKind) -> Bool {
        switch kind {
        case .schedule:      return true
        case .linearIssue:   return hasLinearToken
        default:             return kind.isGitHub ? hasGitHubToken : true
        }
    }

    /// What still blocks saving, in the user's words. Shown next to the Save
    /// button — a disabled button with no reason reads as a bug.
    private var saveBlockers: [String] {
        var out: [String] = []
        if draft.name.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(NSLocalizedString("give it a name", comment: "save blocker"))
        }
        if draft.prompt.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(NSLocalizedString("write a prompt", comment: "save blocker"))
        }
        if selectedProfile == nil {
            out.append(NSLocalizedString("pick a workspace", comment: "save blocker"))
        }
        if onSidecar, !draft.trigger.runsOnSidecar {
            out.append(NSLocalizedString("pick a virtual machine workspace for a GitHub or Linear trigger",
                                         comment: "save blocker"))
            return out
        }
        switch draft.trigger {
        case .schedule:
            break
        case .githubPullRequest, .githubIssue, .githubCommit:
            if !GitHubPRPoller.isValidRepoSlug(draft.githubRepo) {
                out.append(NSLocalizedString("set the repository as owner/name",
                                             comment: "save blocker"))
            }
            if !hasGitHubToken {
                out.append(NSLocalizedString("add a GitHub token to the workspace",
                                             comment: "save blocker"))
            }
        case .linearIssue:
            if !hasLinearToken {
                out.append(NSLocalizedString("add a Linear API key to the workspace",
                                             comment: "save blocker"))
            }
        case .afterAutomation:
            if let up = draft.chainedAutomationID, store.automation(up) != nil {
                if chainWouldLoop {
                    out.append(NSLocalizedString("break the automation loop",
                                                 comment: "save blocker"))
                }
            } else {
                out.append(NSLocalizedString("pick the automation this one follows",
                                             comment: "save blocker"))
            }
        }
        return out
    }

    /// Would saving the draft's chain link close a loop (A → … → A)?
    /// Evaluated against the stored automations with the draft substituted in.
    private var chainWouldLoop: Bool {
        var all = store.automations.filter { $0.id != draft.id }
        all.append(draft)
        return ScheduledAutomation.chainCycles(from: draft.id, in: all)
    }

    private var canSave: Bool { saveBlockers.isEmpty }

    /// Live proof the schedule is evaluated: the next fire computed from the
    /// current draft, exactly as the engine will compute it on save.
    private var nextFirePreview: Date? {
        guard draft.trigger == .schedule, draft.enabled else { return nil }
        return AutomationSchedule.nextFire(for: draft, after: Date(), calendar: store.scheduleCalendar)
    }

    /// Comma-separated text ↔ the label list.
    private var labelsBinding: Binding<String> {
        Binding(
            get: { draft.filters.labels.joined(separator: ", ") },
            set: { text in
                draft.filters.labels = text.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            })
    }

    /// The shared filter block for both trigger families. Collapsed by
    /// default (assignment + repo/team cover the common case); auto-expanded
    /// when the automation already carries filters.
    @ViewBuilder
    private func filtersGroup(isPR: Bool, isLinear: Bool) -> some View {
        DisclosureGroup(isExpanded: $filtersExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if isLinear {
                    if let projects = projectChoices, !projects.isEmpty {
                        Picker(NSLocalizedString("Project", comment: ""),
                               selection: $draft.filters.linearProjectID) {
                            Text(NSLocalizedString("All projects", comment: "")).tag("")
                            ForEach(projects) { Text($0.name).tag($0.id) }
                        }
                        .onChange(of: draft.filters.linearProjectID) {
                            draft.filters.linearProjectName = projects
                                .first { $0.id == draft.filters.linearProjectID }?.name ?? ""
                        }
                    }
                    Picker(NSLocalizedString("Priority", comment: ""),
                           selection: $draft.filters.linearMinPriority) {
                        Text(NSLocalizedString("Any", comment: "priority")).tag(0)
                        Text(NSLocalizedString("Urgent only", comment: "priority")).tag(1)
                        Text(NSLocalizedString("High or higher", comment: "priority")).tag(2)
                        Text(NSLocalizedString("Normal or higher", comment: "priority")).tag(3)
                    }
                }
                captioned(NSLocalizedString(
                    "Labels — fire only if the item has any of these (comma-separated)",
                    comment: "")) {
                    TextField("", text: labelsBinding,
                              prompt: Text(verbatim: isLinear ? "Bug, Agent" : "bug, agent-ok"))
                }
                if isPR {
                    branchField(NSLocalizedString(
                        "Base branch — fire only for PRs targeting this branch", comment: ""),
                        selection: $draft.filters.baseBranch,
                        anyLabel: NSLocalizedString("Any branch", comment: ""))
                    Toggle(NSLocalizedString("Ignore draft PRs", comment: ""),
                           isOn: $draft.filters.excludeDrafts)
                }
                if !isLinear {
                    Toggle(NSLocalizedString("Ignore bot authors (dependabot, renovate, …)",
                                             comment: ""),
                           isOn: $draft.filters.ignoreBots)
                }
                captioned(NSLocalizedString(
                    "Title contains — fire only if the title includes this text", comment: "")) {
                    TextField("", text: $draft.filters.titleContains,
                              prompt: Text(verbatim: "security"))
                }
            }
            .padding(.top, 6)
        } label: {
            Text(NSLocalizedString("Filters", comment: "trigger filters"))
                .font(.system(size: 12, weight: .medium))
        }
    }

    private var timeBinding: Binding<Date> {
        Binding(
            // On the schedules' clock (the host's): the picker shows, and
            // sets, the time there.
            get: {
                store.scheduleCalendar.date(bySettingHour: draft.hour, minute: draft.minute,
                                            second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = store.scheduleCalendar.dateComponents([.hour, .minute], from: date)
                draft.hour = c.hour ?? 9
                draft.minute = c.minute ?? 0
            })
    }

    var body: some View {
        if profiles.isEmpty {
            ContentUnavailableView(
                NSLocalizedString("No workspaces yet", comment: ""),
                systemImage: "clock.badge.questionmark",
                description: Text(NSLocalizedString(
                    "Automations run inside a workspace. Create one first.",
                    comment: "")))
        } else {
            editor
        }
    }

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if draft.watchID != nil {
                    Label(NSLocalizedString(
                        "A repository watch manages this automation — edit the watch in the Automations hub's Repositories tab. Changes made here are replaced the next time the watch is saved.",
                        comment: "automation editor"), systemImage: "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                summaryStrip
                // The workspace first: the trigger's repositories, branches
                // and Linear teams are the ones its tokens can see.
                workspaceSection
                triggerSection
                taskSection
                finishSection
                if !askLabels.isEmpty { unattendedWarning }
                if !isNew { runsSection }
            }
            .padding(.horizontal, compact ? 16 : 30)
            .padding(.top, 20)
            .padding(.bottom, 16)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.platformWindowBackground)
        // Pinned action bar so Save/Run are always reachable without scrolling.
        .safeAreaInset(edge: .bottom, spacing: 0) { footerBar }
        // Reload the repo/team dropdowns whenever the workspace (and so the
        // tokens) changes. Doubles as a live token check.
        // Keyed on the tokens too: a fat client learns which the workspace
        // holds from the host's state, after this view is up — keyed on the
        // workspace alone, the first look (no token yet) never fetched again
        // and "loading repositories…" spun for good.
        .task(id: sourcesKey) { await loadTriggerSources() }
        .sheet(isPresented: $folderPicker) {
            GuestFolderPickerView(
                profileID: draft.profileID,
                machineName: selectedProfile?.name ?? "",
                start: draft.repoPath.trimmingCharacters(in: .whitespaces),
                listFolders: listFolders ?? { _, _ in nil },
                onPick: { draft.repoPath = $0 })
        }
        // Branches + directories depend on the chosen repo AND branch.
        .task(id: repoBranchKey) { await loadRepoDetails() }
        // Tell the host when the draft diverges from (or returns to) what's
        // stored, so navigating away can warn before discarding it.
        .onChange(of: draft) { onDirtyChange(draft != original) }
    }

    private var kindTint: Color {
        switch AutomationDescriber.kind(of: draft) {
        case .scheduled: return .blue
        case .event:     return .purple
        case .security:  return .green
        }
    }

    /// When → what → after, in words, live from the draft: the answer to
    /// "what will this actually do?" before any field is read.
    private var summaryStrip: some View {
        let upstream = draft.chainedAutomationID.flatMap { store.automation($0)?.name }
        let steps: [(String, String, String)] = [
            ("bolt.fill", NSLocalizedString("When", comment: "automation summary"),
             AutomationDescriber.when(draft, upstreamName: upstream, timeZone: store.scheduleTimeZone)),
            ("terminal.fill", NSLocalizedString("What", comment: "automation summary"),
             AutomationDescriber.what(draft, workspace: selectedProfile?.name ?? "?")),
            ("tray.full.fill", NSLocalizedString("Then", comment: "automation summary"),
             AutomationDescriber.after(draft)),
        ]
        return Group {
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(steps.indices, id: \.self) { i in summaryStep(steps[i]) }
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(steps.indices, id: \.self) { i in
                        summaryStep(steps[i])
                        if i < steps.count - 1 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 22)
                        }
                    }
                }
            }
        }
    }

    private func summaryStep(_ step: (String, String, String)) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(step.1, systemImage: step.0)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(kindTint)
                .textCase(.uppercase)
            Text(step.2)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        .background(kindTint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(kindTint.opacity(0.18)))
    }

    /// A titled card holding one editor section.
    private func editorCard<Content: View>(_ title: String, _ symbol: String, subtitle: String? = nil,
                                           @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(kindTint)
                    .frame(width: 22, height: 22)
                    .background(kindTint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    if let subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
    }

    /// Standardised secondary helper text under a control.
    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Refetch branches/dirs when the repo or the commit branch changes.
    private var repoBranchKey: String { draft.githubRepo + "\u{1}" + draft.filters.commitBranch }
    private var sourcesKey: String {
        "\(draft.profileID.uuidString)|\(hasGitHubToken)|\(hasLinearToken)|\(githubToken?.isEmpty == false)"
    }

    private func loadTriggerSources() async {
        repoChoices = nil; repoLoadError = nil
        teamChoices = nil; teamLoadError = nil
        guard let profile = selectedProfile else { return }
        // Every write waits for the lookup and is skipped once this task is
        // cancelled (another workspace picked): a late reply — a slow link,
        // a bigger account — filled the new workspace's lists with the old
        // one's, and could copy one of its repositories into the draft.
        let localToken = githubToken.flatMap { $0.isEmpty ? nil : $0 }
        if localToken == nil, sources == nil, hasGitHubToken {
            // Said to hold a token nothing here can use: say so, never spin.
            repoLoadError = NSLocalizedString(
                "This window can't read the workspace's GitHub token — type the repository as owner/repo.",
                comment: "automation editor")
        }
        if localToken != nil || (sources != nil && hasGitHubToken) {
            do {
                var repos: [String]?
                if let localToken {
                    repos = try await GitHubPRPoller.fetchRepos(token: localToken)
                } else if let sources {
                    repos = try await sources.repos(profile.id)
                }
                guard !Task.isCancelled else { return }
                repoChoices = repos
                // Prefilled from a terminal tab: if the folder name matches
                // one of the token's repos, preselect it.
                if draft.githubRepo.isEmpty {
                    let base = (draft.repoPath as NSString).lastPathComponent.lowercased()
                    if !base.isEmpty, base != "~",
                       let match = repoChoices?.first(where: {
                           $0.lowercased().hasSuffix("/" + base)
                       }) {
                        draft.githubRepo = match
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                repoLoadError = error.localizedDescription
            }
        }
        if !profile.linearToken.isEmpty {
            let teams: Result<[LinearPoller.LinearTeam], Error>
            do { teams = .success(try await LinearPoller.fetchTeams(token: profile.linearToken)) }
            catch { teams = .failure(error) }
            let projects = try? await LinearPoller.fetchProjects(token: profile.linearToken)
            guard !Task.isCancelled else { return }
            applyTeams(teams, projects)
        } else if let sources, hasLinearToken {
            let teams: Result<[LinearPoller.LinearTeam], Error>
            do { teams = .success(try await sources.teams(profile.id)) }
            catch { teams = .failure(error) }
            let projects = try? await sources.projects(profile.id)
            guard !Task.isCancelled else { return }
            applyTeams(teams, projects)
        }
    }

    private func applyTeams(_ teams: Result<[LinearPoller.LinearTeam], Error>,
                            _ projects: [LinearPoller.LinearProject]?) {
        switch teams {
        case .success(let t): teamChoices = t
        case .failure(let e): teamLoadError = e.localizedDescription
        }
        projectChoices = projects
    }

    /// Branch list (always) + directory list (commit trigger) for the current
    /// repo. Both degrade to free-text fields on any failure. Written only
    /// while this repo / branch is still the one asked about (a cancelled
    /// lookup's late reply was the previous repository's branches).
    private func loadRepoDetails() async {
        branchChoices = nil; dirChoices = nil
        guard draft.trigger.isGitHub,
              GitHubPRPoller.isValidRepoSlug(draft.githubRepo) else { return }
        let repo = draft.githubRepo, branch = draft.filters.commitBranch
        let wantDirs = draft.trigger == .githubCommit
        var branches: [String] = []
        var dirs: [String]?
        if let token = githubToken, !token.isEmpty {
            branches = (try? await GitHubPRPoller.fetchBranches(repo: repo, token: token)) ?? []
            if wantDirs {
                // nil result (tree truncated) or a throw → empty, which the
                // subfolder field reads as "fall back to free text".
                dirs = ((try? await GitHubPRPoller.fetchDirectories(
                    repo: repo, token: token, branch: branch)) ?? nil) ?? []
            }
        } else if let sources, hasGitHubToken, let pid = selectedProfile?.id {
            branches = (try? await sources.branches(pid, repo: repo)) ?? []
            if wantDirs {
                dirs = ((try? await sources.directories(pid, repo: repo, branch: branch)) ?? nil) ?? []
            }
        } else {
            return
        }
        guard !Task.isCancelled else { return }
        branchChoices = branches
        if wantDirs { dirChoices = dirs }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let onClose {
                Button(action: onClose) {
                    Label(NSLocalizedString("Automations", comment: "editor back button"),
                          systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless)
            }
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: headerIcon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(kindTint)
                    .frame(width: 46, height: 46)
                    .background(kindTint.opacity(0.13), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    TextField(NSLocalizedString("Name this automation", comment: ""), text: $draft.name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 22, weight: .bold))
                    Text(headerSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle(draft.enabled ? NSLocalizedString("Enabled", comment: "")
                                     : NSLocalizedString("Paused", comment: ""),
                       isOn: $draft.enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var headerIcon: String {
        switch AutomationDescriber.kind(of: draft) {
        case .scheduled: return "calendar.badge.clock"
        case .event:     return "arrow.triangle.pull"
        case .security:  return "doc.text.magnifyingglass"
        }
    }

    /// One-line context under the name: where it runs and what fires it.
    private var headerSubtitle: String {
        let ws = selectedProfile?.name ?? NSLocalizedString("no workspace", comment: "")
        let trigger: String
        switch draft.trigger {
        case .schedule:          trigger = NSLocalizedString("on a schedule", comment: "")
        case .githubPullRequest: trigger = NSLocalizedString("on new pull requests", comment: "")
        case .githubIssue:       trigger = NSLocalizedString("on new issues", comment: "")
        case .githubCommit:      trigger = NSLocalizedString("on new commits", comment: "")
        case .linearIssue:       trigger = NSLocalizedString("on new Linear issues", comment: "")
        case .afterAutomation:   trigger = NSLocalizedString("after another automation", comment: "")
        }
        return String(format: NSLocalizedString("Runs in %1$@ · %2$@", comment: "workspace · trigger"),
                      ws, trigger)
    }

    private var triggerSection: some View {
        editorCard(NSLocalizedString("When it runs", comment: "automation editor"), "bolt.fill",
                   subtitle: NSLocalizedString("A schedule, or something happening on GitHub or Linear.",
                                               comment: "automation editor")) {
            VStack(alignment: .leading, spacing: 13) {
                triggerKindControl
                Divider()
                switch draft.trigger {
                case .schedule:                        scheduleControls
                case .githubPullRequest, .githubIssue: githubControls
                case .githubCommit:                    commitControls
                case .linearIssue:                     linearControls
                case .afterAutomation:                 chainControls
                }
            }
        }
    }


    /// Segmented-style trigger switch. The GitHub option stays visible when
    /// the workspace has no github.com token — greyed, with the reason and a
    /// path to fix — so the capability is discoverable.
    private var triggerKindControl: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Six trigger pills don't fit a phone row, so they scroll
            // horizontally there; the desktop keeps the full inline row.
            if compact {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) { triggerButtons }.padding(.vertical, 1)
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6),
                          spacing: 8) {
                    triggerButtons
                }
            }
            if !hasGitHubToken || !hasLinearToken {
                HStack(spacing: 6) {
                    Text(missingTokenHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if !onSidecar {   // nothing to add on a Sidecar Mac
                        Button(NSLocalizedString("Add one…", comment: "")) {
                            onEditWorkspace(draft.profileID)
                        }
                        .platformLinkButtonStyle()
                        .font(.system(size: 11))
                    }
                }
            }
        }
    }

    private var missingTokenHint: String {
        if onSidecar, let why = ScheduledAutomation.TriggerKind.githubIssue.sidecarRefusal { return why }
        switch (hasGitHubToken, hasLinearToken) {
        case (false, false):
            return NSLocalizedString(
                "GitHub triggers need a GitHub token; Linear triggers need a Linear API key.",
                comment: "")
        case (false, true):
            return NSLocalizedString(
                "GitHub triggers need a GitHub token in this workspace.", comment: "")
        default:
            return NSLocalizedString(
                "Linear triggers need a Linear API key in this workspace.", comment: "")
        }
    }

    @ViewBuilder private var triggerButtons: some View {
        triggerTile(.schedule, NSLocalizedString("Schedule", comment: ""), "clock",
                    NSLocalizedString("At set times", comment: "trigger tile"), available: true)
        triggerTile(.githubPullRequest, NSLocalizedString("Pull request", comment: "trigger tile"),
                    "arrow.triangle.pull",
                    NSLocalizedString("Opened on GitHub", comment: "trigger tile"), available: hasGitHubToken)
        triggerTile(.githubIssue, NSLocalizedString("Issue", comment: "trigger tile"),
                    "exclamationmark.circle",
                    NSLocalizedString("Opened on GitHub", comment: "trigger tile"), available: hasGitHubToken)
        triggerTile(.githubCommit, NSLocalizedString("Commit", comment: "trigger tile"),
                    "point.topleft.down.to.point.bottomright.curvepath",
                    NSLocalizedString("Pushed to a branch", comment: "trigger tile"), available: hasGitHubToken)
        triggerTile(.linearIssue, NSLocalizedString("Linear", comment: ""),
                    "line.3.horizontal.decrease.circle",
                    NSLocalizedString("New issue", comment: "trigger tile"), available: hasLinearToken)
        triggerTile(.afterAutomation, NSLocalizedString("After automation", comment: ""), "link",
                    NSLocalizedString("Another one finishes", comment: "trigger tile"), available: true)
    }

    private func triggerTile(_ kind: ScheduledAutomation.TriggerKind, _ title: String,
                             _ icon: String, _ subtitle: String, available: Bool) -> some View {
        let selected = draft.trigger == kind
        return Button {
            draft.trigger = kind
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                // Six tiles share the editor's width: the title shrinks a
                // little rather than truncate ("After automa…"), and the
                // subtitle gets two lines — reserved on every tile so the
                // row stays even.
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(available ? subtitle
                               : NSLocalizedString("Needs a token", comment: "trigger tile"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(available ? .secondary : Color.orange)
                    .lineLimit(2, reservesSpace: !compact)
                    .multilineTextAlignment(.leading)
            }
            .padding(10)
            .frame(width: compact ? 128 : nil, alignment: .leading)
            .frame(maxWidth: compact ? nil : .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.03)))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.1),
                              lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.6)
        .help(title + " — " + (available ? subtitle
                                        : NSLocalizedString("Needs a token", comment: "trigger tile")))
    }

    private func intervalLabel(_ minutes: Int) -> String {
        if minutes % 60 == 0 {
            let h = minutes / 60
            return String(format: NSLocalizedString("%d hours", comment: ""), h)
        }
        return String(format: NSLocalizedString("%d minutes", comment: ""), minutes)
    }

    @ViewBuilder
    private var scheduleControls: some View {
        Picker(NSLocalizedString("Repeats", comment: ""), selection: $draft.frequency) {
            ForEach(ScheduledAutomation.Frequency.allCases, id: \.self) {
                Text($0.displayName).tag($0)
            }
        }
        .pickerStyle(.segmented)
        if draft.frequency == .interval {
            Picker(NSLocalizedString("Every", comment: "interval"),
                   selection: $draft.intervalMinutes) {
                Text(NSLocalizedString("5 minutes", comment: "")).tag(5)
                Text(NSLocalizedString("15 minutes", comment: "")).tag(15)
                Text(NSLocalizedString("30 minutes", comment: "")).tag(30)
                Text(NSLocalizedString("Hour", comment: "")).tag(60)
                Text(NSLocalizedString("2 hours", comment: "")).tag(120)
                Text(NSLocalizedString("4 hours", comment: "")).tag(240)
                Text(NSLocalizedString("12 hours", comment: "")).tag(720)
                if ![5, 15, 30, 60, 120, 240, 720].contains(draft.intervalMinutes) {
                    Text(intervalLabel(draft.intervalMinutes)).tag(draft.intervalMinutes)
                }
            }
        } else {
            if draft.frequency == .weekly {
                Picker(NSLocalizedString("On", comment: "weekday"), selection: $draft.weekday) {
                    ForEach(1...7, id: \.self) { day in
                        Text(Calendar.current.weekdaySymbols[day - 1]).tag(day)
                    }
                }
            }
            // Label + control paired by hand: the bare DatePicker sizes its
            // field to the bone and "9:00 AM" barely fits — give it room.
            HStack(spacing: 8) {
                Text(NSLocalizedString("At", comment: "time of day"))
                DatePicker("", selection: timeBinding,
                           displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .frame(width: 110)
                    .environment(\.timeZone, store.scheduleTimeZone)
                if AutomationDescriber.differs(store.scheduleTimeZone, .current, at: Date()) {
                    // The host's clock, named: "3:00" alone read as local.
                    Text(String(format: NSLocalizedString("%@ (the host's time)", comment: "automation editor: time zone"),
                                AutomationDescriber.zoneName(store.scheduleTimeZone, at: Date())))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        // An explicit caption so the question shows on iOS too (a bare Picker
        // there renders only the selected value, dropping its title label).
        captioned(NSLocalizedString("If the Mac is asleep at fire time", comment: "")) {
            Picker("", selection: $draft.missedRunPolicy) {
                ForEach(ScheduledAutomation.MissedRunPolicy.allCases, id: \.self) {
                    Text($0.displayName).tag($0)
                }
            }
            .labelsHidden()
        }
        if let next = nextFirePreview {
            Label(String(format: NSLocalizedString("Next run: %@", comment: ""),
                         AutomationDescriber.moment(next, scheduleTimeZone: store.scheduleTimeZone)),
                  systemImage: "clock")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        Text(NSLocalizedString(
            "Skipped runs stay visible in the run history — nothing fails silently.",
            comment: ""))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }

    /// "After automation" trigger: pick the upstream automation whose
    /// finished run fires this one. Loops are refused via saveBlockers.
    @ViewBuilder
    private var chainControls: some View {
        let others = store.automations.filter { $0.id != draft.id }
        if others.isEmpty {
            hint(NSLocalizedString(
                "No other automations yet — create the one this should follow first.",
                comment: ""))
        } else {
            Picker(NSLocalizedString("Runs after", comment: "chain trigger"),
                   selection: $draft.chainedAutomationID) {
                Text(NSLocalizedString("Choose…", comment: "")).tag(UUID?.none)
                ForEach(others) { other in
                    Text(other.name.isEmpty
                         ? NSLocalizedString("Untitled automation", comment: "")
                         : other.name).tag(Optional(other.id))
                }
            }
            if let upID = draft.chainedAutomationID, let up = store.automation(upID) {
                if chainWouldLoop {
                    Label(NSLocalizedString(
                        "This choice closes a loop — the chain would fire itself forever.",
                        comment: ""), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                } else if !up.tool.hasReliableDoneSignal {
                    Label(String(format: NSLocalizedString(
                        "“%@” runs %@, which doesn't report finishing, so this chain will never fire.",
                        comment: "upstream name, tool"),
                        up.name, up.tool.displayName),
                        systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
            hint(NSLocalizedString(
                "Fires when the chosen automation's run reports done, in this automation's own workspace and repository path. The prompt can use {{chain.automation}} and {{chain.branch}} (the upstream run's worktree branch — its work, if both automations share a repository); without them that context is appended automatically.",
                comment: ""))
        }
    }

    @ViewBuilder
    private var commitControls: some View {
        repoPicker
        branchField(NSLocalizedString("Branch to watch", comment: ""),
                    selection: $draft.filters.commitBranch,
                    anyLabel: NSLocalizedString("Default branch", comment: ""))
        subfolderField
        backlogToggle
        Text(NSLocalizedString(
            "Fires for each commit on the branch touching the subfolder (whole repo if blank), once each, checked every 3 minutes. The prompt can use {{commit.title}}, {{commit.body}}, {{commit.author}}, {{commit.url}}, {{commit.key}} (short SHA); without them the commit's details are appended automatically.",
            comment: ""))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text(NSLocalizedString(
            "A merged branch fires once, for its merge commit — not for each of its commits. Diff a commit against its first parent to see what it brought: git diff {{commit.key}}^1 {{commit.key}}.",
            comment: "commit trigger help: what fires for a merged branch"))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        pollStatusLine
    }

    @ViewBuilder
    private var linearControls: some View {
        Picker(NSLocalizedString("Issues", comment: "linear scope"),
               selection: $draft.assignmentFilter) {
            ForEach(ScheduledAutomation.AssignmentFilter.allCases, id: \.self) {
                Text($0.displayName).tag($0)
            }
        }
        .pickerStyle(.segmented)
        if let teams = teamChoices, !teams.isEmpty {
            Picker(NSLocalizedString("Team", comment: ""), selection: $draft.linearTeam) {
                Text(NSLocalizedString("All teams", comment: "")).tag("")
                ForEach(teams) { Text("\($0.name) (\($0.key))").tag($0.key) }
            }
        } else if teamLoadError == nil && hasLinearToken {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(NSLocalizedString("Checking the Linear key and loading teams…",
                                       comment: ""))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        if teamLoadError != nil || (teamChoices?.isEmpty ?? false) {
            if let teamLoadError {
                Label(teamLoadError, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
            captioned(NSLocalizedString("Team key (optional)", comment: "")) {
                TextField("", text: $draft.linearTeam, prompt: Text(verbatim: "ENG"))
            }
        }
        filtersGroup(isPR: false, isLinear: true)
        backlogToggle
        Text(NSLocalizedString(
            "Each issue runs once, checked every 3 minutes with the workspace's Linear API key — no webhooks.",
            comment: ""))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text(NSLocalizedString(
            "The prompt can use {{issue.key}}, {{issue.title}}, {{issue.body}}, {{issue.branch}}, {{issue.author}}, {{issue.url}}. Without them, the issue's details are appended automatically.",
            comment: ""))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        pollStatusLine
    }

    @ViewBuilder
    private var githubControls: some View {
        let isIssue = draft.trigger == .githubIssue
        let ns = isIssue ? "issue" : "pr"
        repoPicker
        if isIssue {
            Picker(NSLocalizedString("Issues", comment: "issue scope"),
                   selection: $draft.assignmentFilter) {
                ForEach(ScheduledAutomation.AssignmentFilter.allCases, id: \.self) {
                    Text($0.displayName).tag($0)
                }
            }
            .pickerStyle(.segmented)
        }
        filtersGroup(isPR: !isIssue, isLinear: false)
        backlogToggle
        if isIssue {
            Text(NSLocalizedString(
                "The issue's comments are included in the agent's context automatically (and screened for prompt injection).",
                comment: ""))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(String(format: NSLocalizedString(
            "Each event runs once, checked every 3 minutes with the workspace's GitHub token — no webhooks. The prompt can use {{%@.number}}, {{%@.title}}, {{%@.body}}, {{%@.author}}, {{%@.url}}; without them the details are appended automatically.",
            comment: "template namespace"), ns, ns, ns, ns, ns))
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        pollStatusLine
    }

    /// Shared across every event trigger. Default-on; the caption states what
    /// "off" does so the long explanation isn't needed.
    @ViewBuilder
    private var backlogToggle: some View {
        Toggle(NSLocalizedString("Ignore backlog", comment: ""),
               isOn: $draft.ignoreBacklog)
        hint(draft.ignoreBacklog
             ? NSLocalizedString(
                "Only items appearing after you save fire. The existing open items are skipped.",
                comment: "")
             : NSLocalizedString(
                "The existing open backlog is processed once, too, then new items as they appear.",
                comment: ""))
        Picker(NSLocalizedString("Runs at a time", comment: "automation editor: event triggers' parallelism"),
               selection: $draft.maxParallelRuns) {
            ForEach(ScheduledAutomation.parallelRunChoices, id: \.self) { n in
                Text(n == 0 ? NSLocalizedString("No limit", comment: "automation editor: runs at a time")
                            : String(n)).tag(n)
            }
        }
        .fixedSize()
        hint(NSLocalizedString(
            "A burst of events waits its turn, oldest first: the next one starts when a run finishes.",
            comment: "automation editor: runs at a time"))
    }

    @ViewBuilder
    private var repoPicker: some View {
        if let repos = repoChoices, !repos.isEmpty {
            Picker(NSLocalizedString("Repository", comment: ""),
                   selection: $draft.githubRepo) {
                if !repos.contains(draft.githubRepo) {
                    Text(draft.githubRepo.isEmpty
                         ? NSLocalizedString("Choose…", comment: "")
                         : draft.githubRepo).tag(draft.githubRepo)
                }
                ForEach(repos, id: \.self) { Text($0).tag($0) }
            }
        } else if repoLoadError == nil && hasGitHubToken {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(NSLocalizedString("Checking the GitHub token and loading repositories…",
                                       comment: ""))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        if repoLoadError != nil || (repoChoices?.isEmpty ?? false) {
            if let repoLoadError {
                Label(repoLoadError, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
            // Fetch failed or returned nothing — free-text entry still works.
            captioned(NSLocalizedString("Repository", comment: "")) {
                TextField("", text: $draft.githubRepo, prompt: Text(verbatim: "owner/repo"))
            }
        }
    }

    /// "Last checked 14:32 · 12 open · watching for new items" — or the
    /// poll's error. The direct answer to "is this even polling?".
    @ViewBuilder
    private var pollStatusLine: some View {
        if !isNew, let state = store.pollState(for: draft.id) {
            if let err = state.lastError {
                Label(String(format: NSLocalizedString("Last check failed: %@", comment: ""), err),
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            } else if let at = state.lastPolledAt {
                let count = state.lastOpenCount.map {
                    String(format: NSLocalizedString("%d open", comment: "poll status"), $0)
                }
                let base = state.highWater == nil
                    ? NSLocalizedString("baseline set", comment: "poll status")
                    : NSLocalizedString("watching for new items", comment: "poll status")
                Label([at.formatted(date: .omitted, time: .shortened), count, base]
                          .compactMap(\.self)
                          .joined(separator: " · "),
                      systemImage: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else if !isNew {
            Label(NSLocalizedString("First check runs within 30 seconds of saving.",
                                    comment: ""),
                  systemImage: "antenna.radiowaves.left.and.right")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    /// First section by design: the chosen workspace decides which triggers
    /// are available (its tokens) and which agents can run the task.
    private var workspaceSection: some View {
        editorCard(NSLocalizedString("Where it runs", comment: "automation editor"), "macwindow",
                   subtitle: NSLocalizedString("The workspace's credentials and guardrails apply to every run.",
                                               comment: "automation editor")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("", selection: $draft.profileID) {
                    ForEach(profiles) { p in
                        Text(p.name).tag(p.id)
                    }
                }
                .labelsHidden()
                .onChange(of: draft.profileID) {
                    // The new workspace may not have the previously chosen
                    // agent configured — snap to its primary.
                    if !toolChoices.contains(where: { $0.tool == draft.tool }),
                       let primary = selectedProfile?.tool {
                        draft.tool = primary
                    }
                    // And it may lack the credential the trigger needs.
                    if !triggerAvailable(draft.trigger) {
                        draft.trigger = .schedule
                    }
                }
                hint(NSLocalizedString(
                    "The workspace's credentials decide which triggers are available, and its agents run the task.",
                    comment: ""))
                Toggle(NSLocalizedString("Start the workspace if needed", comment: ""),
                       isOn: $draft.startWorkspaceIfNeeded)
                    .font(.system(size: 13))
                hint(draft.startWorkspaceIfNeeded
                     ? NSLocalizedString(
                        "A fire while the workspace is off or suspended boots it first.",
                        comment: "")
                     : NSLocalizedString(
                        "A fire while the workspace isn't running is recorded as skipped.",
                        comment: ""))
                Toggle(NSLocalizedString("Run in a disposable clone of the workspace",
                                         comment: ""),
                       isOn: $draft.cloneWorkspaceFirst)
                    .font(.system(size: 13))
                    .disabled(!draft.tool.hasReliableDoneSignal)
                hint(!draft.tool.hasReliableDoneSignal
                     ? NSLocalizedString(
                        "Clone runs need an agent that reports completion (Claude Code, Codex, Grok or Kimi Code) — that signal is what tears the clone down.",
                        comment: "")
                     : (draft.cloneWorkspaceFirst
                        ? NSLocalizedString(
                            "Each run copies this workspace (settings, credentials, home), boots the copy, and deletes it when the run finishes — have the prompt push results to a remote. With “Close the tab…” off, the clone is kept for inspection instead.",
                            comment: "")
                        : NSLocalizedString(
                            "The run executes in this workspace itself, as a worktree tab.",
                            comment: "")))
            }
        }
    }

    private var taskSection: some View {
        editorCard(NSLocalizedString("What the agent does", comment: "automation editor"), "terminal.fill",
                   subtitle: NSLocalizedString("Each run starts this agent with your prompt, on a fresh branch.",
                                               comment: "automation editor")) {
            VStack(alignment: .leading, spacing: 13) {
                Picker(NSLocalizedString("Agent", comment: ""), selection: $draft.tool) {
                    ForEach(toolChoices) { spec in
                        Text("\(spec.tool.displayName) — \(spec.authMode.displayName)")
                            .tag(spec.tool)
                    }
                }
                if selectedSpec?.authMode == .subscription {
                    Label(NSLocalizedString(
                        "This agent signs in interactively — an expired login can stall an unattended run.",
                        comment: ""), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                captioned(NSLocalizedString(
                    "Start the agent in — a folder inside the workspace (\"~\" is home)",
                    comment: "automation editor")) {
                    HStack(spacing: 6) {
                        TextField("", text: $draft.repoPath, prompt: Text(verbatim: "~/my-repo"))
                        if listFolders != nil {
                            Button(NSLocalizedString("Choose…", comment: "automation editor: pick the folder")) {
                                folderPicker = true
                            }
                        }
                    }
                }
                if draft.trigger.isGitHub {
                    // Which checkout the run works in: this folder — the
                    // repository it watches is only what fires it.
                    hint(draft.githubRepo.isEmpty
                         ? NSLocalizedString(
                            "Each run starts here, on a fresh branch: pick the workspace's clone of the repository the trigger watches.",
                            comment: "automation editor")
                         : String(format: NSLocalizedString(
                            "Each run starts here, on a fresh branch: pick the workspace's clone of %@.",
                            comment: "automation editor: %@ is owner/repo"), draft.githubRepo))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(NSLocalizedString("Prompt", comment: ""))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $draft.prompt)
                        .font(.system(size: 13))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(minHeight: 150)
                        .background(Color.platformWindowBackground, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.14)))
                    if !promptVariables.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 5) {
                                Text(NSLocalizedString("Insert:", comment: "prompt variables"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                ForEach(promptVariables, id: \.self) { v in
                                    Button {
                                        draft.prompt += (draft.prompt.isEmpty || draft.prompt.hasSuffix(" ")
                                                         || draft.prompt.hasSuffix("\n") ? "" : " ") + v
                                    } label: {
                                        Text(v).font(.system(size: 11).monospaced())
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(kindTint.opacity(0.12), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    hint(NSLocalizedString(
                        "Each run starts the agent with this prompt — in a fresh worktree when the path is a git repo, in a plain tab at that path otherwise.",
                        comment: ""))
                }
            }
        }
    }

    /// Template variables the trigger fills in, for the prompt's chips.
    private var promptVariables: [String] {
        let fields: [String]
        let ns: String
        switch draft.trigger {
        case .schedule: return []
        case .afterAutomation: return ["{{chain.automation}}", "{{chain.branch}}"]
        case .githubPullRequest: ns = "pr"; fields = ["number", "title", "body", "author", "url", "branch"]
        case .githubIssue: ns = "issue"; fields = ["number", "title", "body", "author", "url"]
        case .githubCommit: ns = "commit"; fields = ["key", "title", "body", "author", "url"]
        case .linearIssue: ns = "issue"; fields = ["key", "title", "body", "author", "url", "branch"]
        }
        return fields.map { "{{\(ns).\($0)}}" }
    }

    private var finishSection: some View {
        editorCard(NSLocalizedString("When it finishes", comment: "automation editor"),
                   "checkmark.circle.fill") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(NSLocalizedString(
                    "Close the tab when the agent finishes", comment: ""),
                       isOn: $draft.closeWhenDone)
                    .disabled(!draft.tool.hasReliableDoneSignal)
                hint(draft.tool.hasReliableDoneSignal
                     ? NSLocalizedString(
                        "The transcript is saved first — readable any time from the run's card on the automation board. Turn off to leave the session up for inspection.",
                        comment: "")
                     : NSLocalizedString(
                        "Only agents that report completion through a hook (Claude Code, Codex, Grok, Kimi Code) can close their tab; other agents' tabs stay open.",
                        comment: ""))
            }
        }
    }

    /// The amber banner from the design: named credentials, stated
    /// consequence, and a one-click path to fix — never a save blocker.
    private var unattendedWarning: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("Won't run fully unattended", comment: ""))
                    .font(.system(size: 12, weight: .semibold))
                Text(String(format: NSLocalizedString(
                    "%@ %@ set to Ask before use. A run that needs %@ will pause in the consent dialog until you approve it on this Mac.",
                    comment: "list of credentials, is/are, it/them"),
                    askLabels.joined(separator: ", "),
                    askLabels.count == 1
                        ? NSLocalizedString("is", comment: "") : NSLocalizedString("are", comment: ""),
                    askLabels.count == 1
                        ? NSLocalizedString("it", comment: "") : NSLocalizedString("them", comment: "")))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(NSLocalizedString("Open Workspace Settings…", comment: "")) {
                    onEditWorkspace(draft.profileID)
                }
                .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(Color.orange.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.orange.opacity(0.35)))
    }

    private var runsSection: some View {
        editorCard(NSLocalizedString("Recent runs", comment: "automation editor"),
                   "clock.arrow.circlepath") {
            let recent = Array(store.runs(for: draft.id).filter { !$0.isBacklogSeed }.prefix(8))
            VStack(alignment: .leading, spacing: 7) {
                if recent.isEmpty {
                    hint(NSLocalizedString("No runs yet.", comment: ""))
                }
                ForEach(recent) { run in
                    HStack(spacing: 8) {
                        Image(systemName: run.outcome.glyph)
                            .font(.system(size: 11))
                            .foregroundStyle(run.outcome.tint)
                            .frame(width: 14)
                        Text(run.firedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(run.detail)
                            .font(.system(size: 11))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    /// Pinned action bar at the bottom of the editor.
    private var footerBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if !isNew {
                    Button(NSLocalizedString("Delete…", comment: ""), role: .destructive) {
                        onDelete(draft.id)
                    }
                    .controlSize(.large)
                }
                if !canSave {
                    Label(String(format: NSLocalizedString("To save: %@", comment: ""),
                                 saveBlockers.joined(separator: ", ")),
                          systemImage: "exclamationmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                if let onClose {
                    Button(NSLocalizedString("Cancel", comment: ""), action: onClose)
                        .controlSize(.large)
                }
                Button(NSLocalizedString("Run Now", comment: "")) {
                    onRunNow(draft)
                }
                .controlSize(.large)
                .disabled(!canSave)
                .help(NSLocalizedString("Saves, then fires immediately — the schedule is untouched.",
                                        comment: ""))
                Button(NSLocalizedString("Save", comment: "")) {
                    onSave(draft)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 12)
        }
        // Opaque: over a translucent bar the scrolled-under section text
        // showed through and collided with "To save: …".
        .background(Color.platformWindowBackground)
    }
}
