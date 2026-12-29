import SwiftUI
import UniformTypeIdentifiers
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Lightweight markdown rendering

/// Block-level markdown for task descriptions: headings, bullets, fenced
/// code, paragraphs — with inline markdown (bold/italic/`code`) per line.
/// Dependency-free on purpose; task briefs don't need a full CommonMark
/// engine to be legible.
struct MarkdownBlocks: View {
    let text: String
    var compact = false

    private enum Block: Identifiable {
        case heading(Int, String)
        case bullet([String])
        case code([String])
        case paragraph(String)
        var id: String {
            switch self {
            case .heading(let l, let s): return "h\(l):\(s)"
            case .bullet(let items):     return "b:" + items.joined(separator: "\u{1}")
            case .code(let lines):       return "c:" + lines.joined(separator: "\u{1}")
            case .paragraph(let s):      return "p:" + s
            }
        }
    }

    private var blocks: [Block] {
        var out: [Block] = []
        var bullets: [String] = []
        var code: [String] = []
        var inCode = false
        var paragraph: [String] = []

        func flushBullets() {
            if !bullets.isEmpty { out.append(.bullet(bullets)); bullets = [] }
        }
        func flushParagraph() {
            if !paragraph.isEmpty {
                out.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode { out.append(.code(code)); code = [] }
                else { flushBullets(); flushParagraph() }
                inCode.toggle()
                continue
            }
            if inCode { code.append(line); continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { flushBullets(); flushParagraph(); continue }
            if trimmed.hasPrefix("#") {
                flushBullets(); flushParagraph()
                let level = trimmed.prefix(while: { $0 == "#" }).count
                let body = trimmed.drop(while: { $0 == "#" })
                    .trimmingCharacters(in: .whitespaces)
                out.append(.heading(min(level, 3), body))
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                bullets.append(String(trimmed.dropFirst(2)))
                continue
            }
            flushBullets()
            paragraph.append(trimmed)
        }
        if inCode, !code.isEmpty { out.append(.code(code)) }
        flushBullets()
        flushParagraph()
        return out
    }

    /// Inline markdown (bold, italic, `code`, links) via Foundation.
    private func inline(_ s: String) -> Text {
        if let attr = try? AttributedString(
            markdown: s,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr)
        }
        return Text(s)
    }

    /// Compact (kanban cards) renders a step smaller than the editor
    /// preview — card descriptions are a glance, not a reading surface.
    private var bodySize: CGFloat { compact ? 11 : 12 }
    private var codeSize: CGFloat { compact ? 10 : 11 }
    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1:  return compact ? 12.5 : 15
        case 2:  return compact ? 12 : 13.5
        default: return compact ? 11.5 : 12.5
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 7) {
            ForEach(blocks) { block in
                switch block {
                case .heading(let level, let s):
                    inline(s)
                        .font(.system(size: headingSize(level), weight: .bold))
                        .padding(.top, compact ? 0 : 2)
                case .bullet(let items):
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•").font(.system(size: bodySize))
                                inline(item)
                                    .font(.system(size: bodySize))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                case .code(let lines):
                    Text(lines.joined(separator: "\n"))
                        .font(.system(size: codeSize, design: .monospaced))
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(Color.primary.opacity(0.05)))
                case .paragraph(let s):
                    inline(s)
                        .font(.system(size: bodySize))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }
}

// MARK: - Plurals

/// Counted phrases with a real singular (no "comment(s)"): one key for 1,
/// one for the rest — the languages shipped have at most that split for
/// the counts shown here (never 0).
enum TaskPlurals {
    static func comments(_ n: Int) -> String {
        n == 1 ? NSLocalizedString("1 comment", comment: "task card: one unsent review comment")
               : String(format: NSLocalizedString("%d comments", comment: "task card: unsent review comments, 2 or more"), n)
    }

    static func commentsDrafted(_ n: Int) -> String {
        n == 1 ? NSLocalizedString("1 comment drafted", comment: "diff pane")
               : String(format: NSLocalizedString("%d comments drafted", comment: "diff pane: 2 or more"), n)
    }

    /// Unsent review comments a Done / Discard drops.
    static func undeliveredDropped(_ n: Int) -> String {
        n == 1 ? NSLocalizedString("1 review comment that never reached the agent will be discarded.",
                                   comment: "review")
               : String(format: NSLocalizedString(
                    "%d review comments that never reached the agent will be discarded.",
                    comment: "review: 2 or more"), n)
    }

    static func undeliveredBanner(_ n: Int) -> String {
        n == 1 ? NSLocalizedString(
                    "1 comment didn't reach the agent before it handed the task back. Send it back again?",
                    comment: "review")
               : String(format: NSLocalizedString(
                    "%d comments didn't reach the agent before it handed the task back. Send them back again?",
                    comment: "review: 2 or more"), n)
    }

    /// Landing while review comments are still pending: they never reached
    /// the agent, so what lands doesn't address them.
    static func pendingAtLanding(_ n: Int) -> String {
        n == 1 ? NSLocalizedString(
                    "1 review comment hasn't reached the agent yet — landing now merges without it.",
                    comment: "landing confirm")
               : String(format: NSLocalizedString(
                    "%d review comments haven't reached the agent yet — landing now merges without them.",
                    comment: "landing confirm: 2 or more"), n)
    }

    /// "\n\n<dropped comments>" when a task has unsent comments, else "".
    static func droppedSuffix(_ task: CodingTask) -> String {
        let n = task.comments.filter { $0.sentAt == nil }.count
        return n == 0 ? "" : "\n\n" + undeliveredDropped(n)
    }
}

// MARK: - Live state

/// A started task's agent, read the way the sidebar reads the session that
/// runs it — the one source for the card's pill, the board's "need you"
/// count and the sidebar badge, so a card never spins "Working" beside a
/// session row that says "Ready".
@MainActor
enum TaskLiveState {
    /// The task's session bucket; nil when no tab or session is found for
    /// it (starting, or gone).
    static func bucket(of task: CodingTask, in model: SessionListModel,
                       sessions: AgentSessionStore?) -> SessionBucket? {
        // Demo fixture (doc/video captures): in-progress cards run, no VM behind them.
        #if os(macOS)
        if DemoMode.isOn, task.stage == .inProgress { return .working }
        #endif
        // The session the launch was bound to (see CodingTaskEngine.bindSession)
        // first: it holds even when nothing carries the worktree branch.
        // Only while it holds a tab: a relaunch opens a new session.
        let (session, tab) = find(task, in: model, sessions: sessions)
        if let session { return SessionHome.bucket(for: session, in: model) }
        // No session record (an older mirror): the tab's own status.
        guard let tab else { return nil }
        switch tab.agentStatus {
        case .needsInput: return .needsYou
        case .working:    return .working
        case .done:       return .idle
        }
    }

    /// The task's session (and its tab), as `bucket` reads them.
    private static func find(_ task: CodingTask, in model: SessionListModel,
                             sessions: AgentSessionStore?) -> (AgentSession?, TabsModel.Tab?) {
        if let sessions, let id = task.sessionID, let s = sessions.session(id), !s.isDeleted,
           !s.isArchived, s.windowIndex != nil, s.profileID == task.profileID {
            return (s, nil)
        }
        let slugs = [task.branchSlug, task.branch.map { String($0.dropFirst(3)) }].compactMap { $0 }
        guard !slugs.isEmpty else { return (nil, nil) }
        func matches(_ branch: String?) -> Bool {
            slugs.contains { AutomationBoard.branchMatches(branch, slug: $0) }
        }
        let tabs = model.entries.first { $0.id == task.profileID }?.model.tabs ?? []
        // By branch, else by the checkout the tab runs in (a tab whose
        // @worktree tag didn't make it).
        let tab = tabs.first { matches($0.worktreeBranch) }
            ?? tabs.first { t in
                guard let cwd = t.cwd, !cwd.isEmpty else { return false }
                if let dir = task.worktreeDir, !dir.isEmpty, cwd == dir { return true }
                return slugs.contains { cwd.hasSuffix("/" + $0) }
            }
        if let sessions {
            let session = tab.flatMap { sessions.session(profileID: task.profileID, windowIndex: $0.index) }
                ?? sessions.sessions.first {
                    $0.profileID == task.profileID && !$0.isDeleted && matches($0.worktreeBranch)
                }
            if let session { return (session, tab) }
        }
        return (nil, tab)
    }

    /// The task's agent couldn't start — said "Couldn't start" on the card
    /// as on its session's sidebar row and stage: its session carries the
    /// launch failure, or (no session to carry it) the card does.
    static func couldntStart(_ task: CodingTask, in model: SessionListModel,
                             sessions: AgentSessionStore?) -> Bool {
        guard task.stage == .inProgress else { return false }
        #if os(macOS)
        if DemoMode.isOn { return false }
        #endif
        let (session, tab) = find(task, in: model, sessions: sessions)
        if let session {
            return !session.isLaunching && !(session.lastError ?? "").isEmpty
        }
        return tab == nil && task.lastError != nil
    }

    /// What the board's "need you" counts: a running task waiting on the
    /// user, or one whose agent couldn't start — every card with a red chip.
    static func needsAttention(_ task: CodingTask, in model: SessionListModel,
                               sessions: AgentSessionStore?) -> Bool {
        bucket(of: task, in: model, sessions: sessions) == .needsYou
            || (task.stage == .inProgress && task.budget?.isStopped == true)
            || couldntStart(task, in: model, sessions: sessions)
    }
}

// MARK: - Sidebar section

/// "Tasks" — the sidebar entry for the coding board: a header with the
/// board button and a one-line status row ("2 in progress · 1 to review")
/// that opens the board.
struct CodingTasksSection: View {
    var store: CodingTaskStore
    @Bindable var model: SessionListModel
    let onShowBoard: () -> Void
    /// "+": the board with a blank task's editor open.
    var onNew: () -> Void = {}
    /// The sessions behind running tasks (see `TaskLiveState`).
    var sessionStore: AgentSessionStore? = nil

    /// Everything not done — the header's count.
    private var openCount: Int {
        store.backlogTasks().count + store.tasks(in: .planning).count
            + store.tasks(in: .inProgress).count + store.tasks(in: .testing).count
    }

    private var statusLine: String {
        let planning = store.tasks(in: .planning).count
        let running = store.tasks(in: .inProgress).count
        let review = store.tasks(in: .testing).count
        let backlog = store.backlogTasks().count
        var parts: [String] = []
        if planning > 0 {
            parts.append(String(format: NSLocalizedString("%d planned", comment: ""), planning))
        }
        if running > 0 {
            parts.append(String(format: NSLocalizedString("%d in progress", comment: ""), running))
        }
        if review > 0 {
            parts.append(String(format: NSLocalizedString("%d to review", comment: ""), review))
        }
        if parts.isEmpty {
            parts.append(backlog > 0
                ? String(format: NSLocalizedString("%d in backlog", comment: ""), backlog)
                : NSLocalizedString("No open tasks", comment: "tasks sidebar"))
        }
        return parts.joined(separator: " · ")
    }

    /// Finished agent runs waiting on a human review — the orange badge.
    private var reviewCount: Int { store.tasks(in: .testing).count }

    /// What the badge counts: running tasks whose agent is waiting on the
    /// user right now.
    private var attentionCount: Int {
        store.tasks(in: .inProgress).filter {
            TaskLiveState.needsAttention($0, in: model, sessions: sessionStore)
        }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            SidebarSectionHeader(title: NSLocalizedString("Coding Tasks", comment: "sidebar section"),
                                 selected: model.taskBoardSelected,
                                 badges: [(attentionCount, .red), (reviewCount, .orange)],
                                 count: openCount,
                                 help: NSLocalizedString("Open Coding Tasks (⇧⌘T)", comment: ""),
                                 onTitle: onShowBoard,
                                 onAdd: onNew,
                                 addHelp: NSLocalizedString("New Task", comment: ""))

            Button(action: onShowBoard) {
                HStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 11))
                        .foregroundStyle(attentionCount > 0 ? .red : .secondary)
                    Text(statusLine)
                        .font(.system(size: 12))
                        .foregroundStyle(model.taskBoardSelected ? .primary : .secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(model.taskBoardSelected ? Color.accentColor.opacity(0.16) : .clear))
        }
    }
}

// MARK: - Coding board

/// The coding kanban: Backlog → In Progress → Review → Done. Backlog cards
/// carry a markdown brief written in the editor sheet; Start launches the
/// agent in a fresh worktree; the agent's done signal lands the card in
/// Review, where the review window shows the branch diff; landing closes it.
struct CodingKanbanView: View {
    struct Actions {
        var start: (UUID) -> Void = { _ in }
        /// Decompose the brief into ordered phase cards in the Plan column
        /// (headless planner agent; dependencies included).
        var plan: (UUID) -> Void = { _ in }
        var openReview: (UUID) -> Void = { _ in }
        var jumpToRun: (CodingTask) -> Void = { _ in }
        var moveToTesting: (UUID) -> Void = { _ in }
        var backToInProgress: (UUID) -> Void = { _ in }
        /// Merge from a card: opens the review on its Merge confirmation
        /// (where a review window exists), else lands it — after the
        /// board's own confirm when `mergeNeedsConfirm`.
        var merge: (UUID) -> Void = { _ in }
        /// Merge several Review cards at once (`push`: and push the
        /// target): one agent for what Bromure can't merge itself. nil:
        /// not offered.
        var mergeBatch: (([UUID], _ push: Bool) -> Void)? = nil
        /// Discard: Done without merging, the branch and its checkout deleted.
        var closeNoMerge: (UUID) -> Void = { _ in }
        /// Review / In Progress → Done as it stands (no merge, branch kept).
        var markDone: (UUID) -> Void = { _ in }
        /// Stop the agent, back to the Backlog (worktree and branch kept).
        var stop: (UUID) -> Void = { _ in }
        /// A fresh run on a new branch, when there's nothing left to resume
        /// into (repository or branch gone).
        var startOver: (UUID) -> Void = { _ in }
        /// A Backlog card dragged to a new place: its new rank (the queue's
        /// order too). nil: the board can't reorder.
        var reorder: ((UUID, Double) -> Void)? = nil
        /// No review window here (iOS): the board confirms a Merge itself.
        var mergeNeedsConfirm = false
        var delete: (UUID) -> Void = { _ in }
        var save: (CodingTask) -> Void = { _ in }
        /// Whether the board's host takes attachments now (a remote host
        /// from before them doesn't): read as the editor opens.
        var takesAttachments: () -> Bool = { true }
        /// Save a task with attachment changes (files to attach, attachments
        /// to take off), then call back with why something didn't go (nil:
        /// all went). nil: attaching files isn't offered.
        var saveWithAttachments: ((CodingTask, [DroppedFile], [UUID],
                                   _ done: @escaping @MainActor (String?) -> Void) -> Void)? = nil
        /// Persist the draft, then run the plan-validation agent; the
        /// result lands on the stored task (editor watches the store).
        var validate: (CodingTask) -> Void = { _ in }
        /// Open the native planning-conversation window for a card whose
        /// planning session is live.
        var openPlanSession: (UUID) -> Void = { _ in }
        /// Remove the card AND kill its agent + delete its worktree/branch.
        var destroy: (UUID) -> Void = { _ in }
        /// Re-launch a lost session on the task's existing worktree.
        var resume: (UUID) -> Void = { _ in }
        /// Open a finished task's session transcript (read from the
        /// workspace's persistent home).
        var openTranscript: (UUID) -> Void = { _ in }
        /// Who a task can be handed to instead of a new worktree agent.
        var assignees: () -> TaskAssigneeChoices = { TaskAssigneeChoices() }
        /// Queue a task for new agents, a session or a room (nil = take it
        /// off its queue). nil closure = queues aren't available here.
        var assign: ((UUID, TaskAssignment?) -> Void)?
        /// Answer the assignee's question: task, the ask the answer was
        /// written for (`pendingAskID`), text. True once the board handed it
        /// to the agent; false when it was refused (the agent asked again,
        /// the question is gone) or couldn't be sent — the sheet then keeps
        /// the text.
        var answer: (UUID, UUID?, String, [DroppedFile]) async -> Bool = { _, _, _, _ in false }
        /// Most bytes of files an answer can carry from here (nil: no limit
        /// of the board's own). A fat client's request has a size cap.
        var answerAttachmentLimit: Int? = nil
        /// Take a handed-off task back to the backlog: from the run (its
        /// branchSlug) the user confirmed taking it from -- the host refuses
        /// when the task went to another run since.
        var recall: (UUID, String?) -> Void = { _, _ in }
        /// Show the session (or room) working on a handed-off task.
        var openAssignee: (CodingTask) -> Void = { _ in }
        /// Retry a landing that needs the user, with the same choices.
        var retryLanding: ((UUID) -> Void)? = nil
        /// Have a second agent check a Review task's work (true), or stop
        /// waiting for the check under way (false).
        var check: ((_ id: UUID, _ run: Bool) -> Void)? = nil
        /// Set what a saved task may spend, in dollars (nil: no limit).
        /// `size`: and go on with that size's model (nil: as it was).
        var setBudget: ((_ id: UUID, _ dollars: Double?, _ size: TaskSize?) -> Void)? = nil
        /// Set a saved task's size (nil: its agent's own model); `sendBack`:
        /// and send a reviewed one back to the agent on it. `model`: one of
        /// another source instead (`TaskRoute`).
        var setSize: ((_ id: UUID, _ size: TaskSize?, _ model: String?, _ sendBack: Bool) -> Void)? = nil
        /// The other sources' models a workspace's tasks can run on.
        /// nil: its host is older, and knows neither those nor planners.
        var modelGroups: (Profile) -> [TaskModelGroup]? = { $0.taskModelGroups }
        /// Whether this board's host has sizes (a remote one may be older).
        var offersSizes: () -> Bool = { true }
        /// Whether this board's host has budgets (a remote one may be older).
        var offersBudgets: () -> Bool = { true }
        /// Whether this board's host can (a remote one may be older).
        var offersChecks: () -> Bool = { true }
    }

    var store: CodingTaskStore
    @Bindable var model: SessionListModel
    /// Fresh profile snapshot for the editor sheet's pickers.
    let profilesProvider: () -> [Profile]
    /// The agents a workspace can run (its Models settings and sign-ins
    /// included); nil: the workspace's own list.
    var toolSpecs: ((Profile) -> [Profile.ToolSpec])? = nil
    let actions: Actions
    /// The sessions behind the cards: a running card reads its agent's
    /// state exactly as the sidebar row does. nil: the tab roster alone.
    var sessionStore: AgentSessionStore? = nil

    /// The editor sheet's subject: an existing task or a fresh draft.
    @State private var editing: CodingTask?
    /// A task under way whose model is being changed.
    @State private var changingModel: CodingTask?
    /// The "who picks this up" sheet's subject.
    @State private var assigning: CodingTask?
    /// Why a save's attachment changes didn't all go.
    @State private var attachmentError: String?
    /// Where new backlog items go (TaskAssignment.autoAssign, mirrored here
    /// so the header redraws).
    @State private var autoAssign: TaskAssignment? = TaskAssignment.autoAssign
    @State private var finishWithPR = TaskAssignment.finishWithPullRequest
    /// Plan-column multi-selection (batch start).
    @State private var selectedPhases: Set<UUID> = []
    /// Review cards picked for one batch merge.
    @State private var selectedReview: Set<UUID> = []
    @State private var confirmingBatchMerge = false
    @State private var confirmingBatchDelete = false
    /// Card actions that ask first: Mark Done on a task with code (its
    /// branch is kept), Discard, and Merge where no review window confirms.
    @State private var confirmingDone: CodingTask?
    @State private var confirmingDiscard: CodingTask?
    @State private var confirmingMerge: CodingTask?
    /// Compact = iPhone portrait → columns stack in one vertical scroll.
    @Environment(\.horizontalSizeClass) private var hSize
    private var compact: Bool { hSize == .compact }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(macOS)
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
            #endif
            if compact {
                // Phone: one vertical scroll with the columns stacked.
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        backlogColumn
                        planColumn
                        inProgressColumn
                        testingColumn
                        doneColumn
                    }
                    .padding(14)
                }
            } else {
                // Five columns rarely fit (an iPad in portrait, a Mac window
                // with the sidebar and Files pane open), so the board pans
                // horizontally. Columns fill the width when there's room and
                // never shrink below a readable minimum — beyond that the
                // strip scrolls. (On the Mac the board used to overflow its
                // stage and spill over the sidebar.)
                GeometryReader { geo in
                    // An empty Plan column is left out: most boards have no
                    // phases, and four columns then fit where five didn't.
                    let planEmpty = store.tasks(in: .planning).isEmpty
                    let w = Self.columnWidth(count: planEmpty ? 4 : 5,
                                             available: geo.size.width)
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 14) {
                            backlogColumn.frame(width: w)
                            // No phases: no Plan column at all (a folded rail
                            // with rotated text read as a broken column). It
                            // appears as soon as a backlog card's Plan files one.
                            if !planEmpty {
                                planColumn.frame(width: w)
                            }
                            inProgressColumn.frame(width: w)
                            testingColumn.frame(width: w)
                            doneColumn.frame(width: w)
                        }
                        .padding(16)
                    }
                }
            }
        }
        .background(Color.platformWindowBackground)
        // iOS puts the board inside a NavigationStack, which already has a bar
        // across the top — so the in-board header would be the SECOND title on
        // screen. Hand the same icon + title + New action to that bar instead
        // and give the columns the space back.
        #if os(iOS) || os(visionOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                // .titleAndIcon is not the default in a navigation bar — a bare
                // Label renders icon-only there.
                Label(NSLocalizedString("Coding Tasks", comment: "coding kanban title"),
                      systemImage: "checklist")
                    .labelStyle(.titleAndIcon)
                    .font(.headline)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { editing = newDraft() } label: { Image(systemName: "plus") }
                    .accessibilityLabel(NSLocalizedString("New Task", comment: ""))
            }
        }
        #endif
        // The sidebar's "+" asked for a blank task: open its editor whether
        // the board was just mounted for it or already on stage.
        .onAppear { consumeNewTaskRequest() }
        .onChange(of: model.newTaskRequested) { _, _ in consumeNewTaskRequest() }
        .sheet(item: $changingModel) { task in
            let p = profilesProvider().first { $0.id == task.profileID }
            TaskModelSheet(task: task, models: p?.models ?? .appDefault, groups: p.flatMap(actions.modelGroups) ?? [],
                           onCancel: { changingModel = nil },
                           onUse: { size, model in
                               actions.setSize?(task.id, size, model, false)
                               changingModel = nil
                           })
        }
        .sheet(item: $editing) { task in
            TaskEditorSheet(
                task: task,
                profiles: profilesProvider(),
                toolSpecs: toolSpecs,
                siblings: task.parentTaskID.map { parent in
                    store.tasks.filter { $0.parentTaskID == parent && $0.id != task.id }
                        .sorted { $0.createdAt < $1.createdAt }
                } ?? [],
                isNew: store.task(task.id) == nil,
                onSave: { saved in
                    TaskDraftDefaults.remember(saved)
                    actions.save(saved)
                    saveBudget(of: saved, opened: task); saveSize(of: saved, opened: task)
                    // A queued task (or a new one under the board's standing
                    // choice) goes to its assignee's queue now.
                    if saved.stage == .backlog, let a = saved.assignment, let assign = actions.assign {
                        assign(saved.id, a)
                    }
                    editing = nil
                },
                onPlan: { draft in
                    actions.save(draft)
                    saveBudget(of: draft, opened: task); saveSize(of: draft, opened: task)
                    actions.plan(draft.id)
                    editing = nil
                },
                onDelete: { id in actions.delete(id); editing = nil },
                onCancel: { editing = nil },
                assignees: actions.assign == nil ? TaskAssigneeChoices() : actions.assignees(),
                canAssign: actions.assign != nil,
                offersChecks: actions.offersChecks(),
                offersBudgets: actions.offersBudgets(),
                offersSizes: actions.offersSizes(),
                modelGroups: actions.modelGroups,
                onSaveAttachments: (actions.takesAttachments() ? actions.saveWithAttachments : nil).map { saveFiles in
                    { saved, add, remove, then in
                        TaskDraftDefaults.remember(saved)
                        editing = nil
                        saveBudget(of: saved, opened: task); saveSize(of: saved, opened: task)
                        saveFiles(saved, add, remove) { why in
                            if let why { attachmentError = why }
                            // Queued only once its files are there: the
                            // hand-over copies them. A send that failed
                            // leaves it unassigned -- queued, it could start
                            // with only the pieces that made it.
                            if why == nil, saved.stage == .backlog, let a = saved.assignment, let assign = actions.assign {
                                assign(saved.id, a)
                            }
                            // Plan First's follow-up, likewise: not on a
                            // failed send.
                            if why == nil { then() }
                        }
                    }
                })
        }
        .alert(NSLocalizedString("Some files weren't attached", comment: "task attachments: alert title"),
               isPresented: Binding(get: { attachmentError != nil }, set: { if !$0 { attachmentError = nil } })) {
            Button(NSLocalizedString("OK", comment: ""), role: .cancel) {}
        } message: {
            Text(attachmentError ?? "")
        }
        .sheet(item: $assigning) { task in
            AssignTaskSheet(
                task: task,
                choices: actions.assignees(),
                onPick: { a in
                    actions.assign?(task.id, a)
                    assigning = nil
                },
                onStartNow: {
                    actions.start(task.id)
                    assigning = nil
                },
                onCancel: { assigning = nil })
        }
        .confirmationDialog(
            NSLocalizedString("Mark done without merging?", comment: "review"),
            isPresented: Binding(get: { confirmingDone != nil }, set: { if !$0 { confirmingDone = nil } }),
            titleVisibility: .visible, presenting: confirmingDone) { t in
            Button(NSLocalizedString("Mark Done", comment: "review")) { actions.markDone(t.id) }
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
        } message: { t in
            Text((t.stage == .inProgress
                 ? String(format: NSLocalizedString("The agent is stopped. Nothing is merged; the branch %@ and its checkout are kept in the workspace.", comment: "task card"),
                          t.branch ?? t.branchSlug.map { "wt/" + $0 } ?? "")
                 : String(format: NSLocalizedString("Nothing is merged. The branch %@ and its checkout are kept in the workspace.", comment: "review"),
                          t.branch ?? "")) + TaskPlurals.droppedSuffix(t))
        }
        .confirmationDialog(
            NSLocalizedString("Discard this branch?", comment: "review"),
            isPresented: Binding(get: { confirmingDiscard != nil }, set: { if !$0 { confirmingDiscard = nil } }),
            titleVisibility: .visible, presenting: confirmingDiscard) { t in
            Button(NSLocalizedString("Discard Branch", comment: "review"), role: .destructive) { actions.closeNoMerge(t.id) }
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
        } message: { t in
            Text(String(format: NSLocalizedString(
                "The branch %@ and its checkout are deleted and the agent's session is put away. The task goes to Done as closed without merging; its transcript is kept.",
                comment: "review"), t.branch ?? t.branchSlug.map { "wt/" + $0 } ?? "")
                 + TaskPlurals.droppedSuffix(t))
        }
        .confirmationDialog(
            String(format: NSLocalizedString("Merge into %@?", comment: "landing confirm"),
                   confirmingMerge?.landingTarget ?? NSLocalizedString("parent", comment: "kanban menu")),
            isPresented: Binding(get: { confirmingMerge != nil }, set: { if !$0 { confirmingMerge = nil } }),
            titleVisibility: .visible, presenting: confirmingMerge) { t in
            Button(NSLocalizedString("Merge", comment: "landing confirm")) { actions.merge(t.id) }
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
        } message: { t in
            Text(String(format: NSLocalizedString(
                "Bromure merges it directly when it can; otherwise %1$@, the agent that wrote it, rebases onto %2$@, fixes conflicts, runs the tests and merges. Afterwards the branch is removed and the session archived.",
                comment: "landing confirm"), t.workerName, t.landingTarget ?? ""))
        }
    }

    /// Mark Done from a card: straight away for a task with nothing to
    /// merge, after a confirm for one with code (its branch is kept).
    private func requestMarkDone(_ t: CodingTask) {
        if t.stage == .testing && t.isNoCode { actions.markDone(t.id) } else { confirmingDone = t }
    }

    private func requestMerge(_ t: CodingTask) {
        if actions.mergeNeedsConfirm { confirmingMerge = t } else { actions.merge(t.id) }
    }

    private func consumeNewTaskRequest() {
        guard model.newTaskRequested, editing == nil else { return }
        model.newTaskRequested = false
        editing = newDraft()
    }

    /// A blank task on the first workspace — the "New Task" subject —
    /// queued for the board's standing choice, if it has one.
    private func newDraft() -> CodingTask {
        let profiles = profilesProvider()
        // The workspace (and its folder) the last task was written for —
        // the first workspace in the list is rarely the one being worked on.
        let last = TaskDraftDefaults.lastWorkspace.flatMap { id in profiles.first { $0.id == id } }
        let profile = last ?? profiles.first
        var t = CodingTask(profileID: profile?.id ?? UUID(),
                           repoPath: profile.flatMap { TaskDraftDefaults.lastFolder(for: $0.id) } ?? "~",
                           tool: profile?.tool ?? .claude)
        if actions.assign != nil { t.assignment = autoAssign }
        return t
    }

    private var header: some View {
        // A narrow window drops the pills, then the labels — never wraps the
        // title or the button one letter per line.
        ViewThatFits(in: .horizontal) {
            headerRow(compact: false)
            headerRow(compact: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .modifier(BoardPanel())
    }

    private func headerRow(compact: Bool) -> some View {
        // Each task counted once: one that needs you (couldn't start, asks
        // something, a landing waiting on you) isn't also "in progress".
        let inProgress = store.tasks(in: .inProgress)
        let testing = store.tasks(in: .testing)
        let stuck = inProgress.filter { TaskLiveState.needsAttention($0, in: model, sessions: sessionStore) }.count
        let landingStuck = testing.filter { $0.landing?.phase == .needsYou }.count
        let needsYou = stuck + landingStuck
        let running = inProgress.count - stuck
        let review = testing.count - landingStuck
        return HStack(spacing: 12) {
            Image(systemName: "checklist")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.tint)
            Text(NSLocalizedString("Coding Tasks", comment: "coding kanban title"))
                .font(.system(size: 16, weight: .bold))
                .lineLimit(1)
                .fixedSize()
            if !compact {
                HStack(spacing: 6) {
                    if needsYou > 0 {
                        CardStatusPill(text: String(format: NSLocalizedString("%d need you", comment: "task board"), needsYou),
                                       tint: .red)
                    }
                    if running > 0 {
                        CardStatusPill(text: String(format: NSLocalizedString("%d in progress", comment: ""), running),
                                       tint: .blue)
                    }
                    if review > 0 {
                        CardStatusPill(text: String(format: NSLocalizedString("%d to review", comment: "task board"), review),
                                       tint: .purple)
                    }
                }
                .fixedSize()
            }
            Spacer(minLength: 8)
            if actions.assign != nil {
                autoAssignMenu(compact: compact)
            }
            Button { editing = newDraft() } label: {
                if compact {
                    Image(systemName: "plus")
                } else {
                    Label(NSLocalizedString("New Task", comment: ""), systemImage: "plus")
                        .fixedSize()
                }
            }
            .modifier(ProminentGlassButton())
            .accessibilityLabel(NSLocalizedString("New Task", comment: ""))
            .help(NSLocalizedString("New task — or ⇧⌥Space from any app for a quick one", comment: "task board"))
        }
    }

    /// "New items go to: …" — the board's standing choice for new backlog
    /// items, so they're picked up without assigning each one.
    private func autoAssignMenu(compact: Bool) -> some View {
        let choices = actions.assignees()
        return Menu {
            Section(NSLocalizedString("Assign new tasks to", comment: "auto assign")) {
                Button {
                    setAutoAssign(nil)
                } label: {
                    Label(NSLocalizedString("Unassigned — I'll start it", comment: "task editor"),
                          systemImage: autoAssign == nil ? "checkmark" : "hand.raised")
                }
                Button {
                    setAutoAssign(.switchboard)
                } label: {
                    Label(NSLocalizedString("The Switchboard — it picks a session", comment: "quick task"),
                          systemImage: autoAssign?.kind == .switchboard ? "checkmark" : "switch.2")
                }
                Button {
                    setAutoAssign(.newAgent)
                } label: {
                    Label(String(format: NSLocalizedString("A new agent each (%d at a time)", comment: "auto assign"),
                                 TaskAssignment.newAgentConcurrency),
                          systemImage: autoAssign?.kind == .worktree ? "checkmark" : "arrow.triangle.branch")
                }
            }
            if !choices.sessions.isEmpty {
                Section(NSLocalizedString("A session", comment: "auto assign")) {
                    ForEach(choices.byName.sessions) { s in
                        Button {
                            setAutoAssign(TaskAssignment(kind: .session, id: s.id, label: s.label))
                        } label: {
                            Label(s.label + (s.workspace.isEmpty ? "" : "  ·  " + s.workspace),
                                  systemImage: autoAssign?.kind == .session && autoAssign?.id == s.id
                                    ? "checkmark" : "person.crop.circle")
                        }
                    }
                }
            }
            if !choices.rooms.isEmpty {
                Section(NSLocalizedString("A room", comment: "auto assign")) {
                    ForEach(choices.byName.rooms) { r in
                        Button {
                            setAutoAssign(TaskAssignment(kind: .room, id: r.id, label: "#" + r.name))
                        } label: {
                            Label("#" + r.name,
                                  systemImage: autoAssign?.kind == .room && autoAssign?.id == r.id
                                    ? "checkmark" : "square.grid.2x2")
                        }
                    }
                }
            }
            Divider()
            Toggle(NSLocalizedString("Sessions and rooms open a pull request at delivery (skips review)", comment: "auto assign"),
                   isOn: Binding(get: { finishWithPR }, set: { finishWithPR = $0; TaskAssignment.finishWithPullRequest = $0 }))
        } label: {
            let title = autoAssign.map {
                String(format: NSLocalizedString("New tasks: assigned to %@", comment: "auto assign"), $0.label)
            } ?? NSLocalizedString("New tasks: Unassigned", comment: "auto assign")
            if compact {
                Image(systemName: autoAssign == nil ? "tray.and.arrow.down" : "bolt.fill")
            } else {
                Label(title, systemImage: autoAssign == nil ? "tray.and.arrow.down" : "bolt.fill")
                    .lineLimit(1)
            }
        }
        .fixedSize()
        .help(NSLocalizedString(
            "Who new tasks are queued for when you create them — they pick them up on their own and take them to Review. Each task can still be assigned by hand.",
            comment: "auto assign"))
    }

    private func setAutoAssign(_ a: TaskAssignment?) {
        autoAssign = a
        TaskAssignment.autoAssign = a
    }

    #if os(iOS) || os(visionOS)
    /// Kanban column width for the horizontally-panning iPad board: split the
    /// viewport when it's wide enough, floor at 300pt (then the strip scrolls),
    /// cap at the column's own 400pt max so wide boards don't balloon.
    #endif
    static func columnWidth(count: Int, available: CGFloat) -> CGFloat {
        let spacing: CGFloat = 14, inset: CGFloat = 36
        let split = (available - inset - spacing * CGFloat(count - 1)) / CGFloat(count)
        #if os(macOS)
        return min(400, max(205, split))
        #else
        return min(400, max(300, split))
        #endif
    }

    private func accentHex(for profileID: UUID) -> String {
        model.profileRows.first { $0.id == profileID }?.accentHex ?? "#888888"
    }

    private func workspaceName(for profileID: UUID) -> String {
        // A task whose workspace was deleted (or isn't known on this host)
        // still says so — an empty chip read as a rendering bug.
        model.profileRows.first { $0.id == profileID }?.name
            ?? NSLocalizedString("Deleted workspace", comment: "task card workspace chip")
    }

    /// A started task's agent, as the sidebar reads its session (observable
    /// — status changes redraw the board).
    private func liveStatus(of task: CodingTask) -> SessionBucket? {
        TaskLiveState.bucket(of: task, in: model, sessions: sessionStore)
    }

    // MARK: Columns

    private var backlogColumn: some View {
        let tasks = store.backlogTasks()
        return KanbanColumn(title: NSLocalizedString("Backlog", comment: "kanban column"),
                            systemImage: "tray",
                            count: tasks.count,
                            emptyText: NSLocalizedString("No tasks yet — write one.",
                                                         comment: "kanban"),
                            subtitle: NSLocalizedString("Tasks waiting to start", comment: "kanban column")) {
            ForEach(tasks) { task in
                BacklogTaskCard(
                    task: task,
                    accentHex: accentHex(for: task.profileID),
                    workspaceName: workspaceName(for: task.profileID),
                    parentTitle: task.parentTaskID.flatMap { store.task($0)?.title },
                    onEdit: { editing = task },
                    onOpenSession: { actions.openPlanSession(task.id) },
                    onStart: { actions.start(task.id) },
                    onPlan: { actions.plan(task.id) },
                    onDelete: { actions.delete(task.id) },
                    queuePosition: TaskAssignment.queuePosition(of: task, in: store.tasks),
                    onAssign: actions.assign == nil ? nil : { assigning = task },
                    onUnassign: actions.assign.map { assign in { assign(task.id, nil) } })
                    .draggable(task.id.uuidString)
                    // Dropped on another card: just above it.
                    .dropDestination(for: String.self) { items, _ in
                        reorderBacklog(items, before: task.id, in: tasks)
                    }
                    .modifier(RemovableCard(title: task.title, stage: task.stage) {
                        actions.delete(task.id)
                    })
            }
            // Dropped below the cards: to the bottom. Only there — on the
            // whole column, a drop on the header (aimed at the top) or in a
            // gap sent the card to the end of its assignee's queue.
            if !tasks.isEmpty {
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: Self.backlogTailHeight)
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self) { items, _ in
                        reorderBacklog(items, before: nil, in: tasks)
                    }
            }
        }
    }

    /// The drop zone under the Backlog's last card ("to the bottom").
    static let backlogTailHeight: CGFloat = 120

    /// Backlog cards dragged to a new place in the column (top runs first —
    /// the order their assignees' queues follow). Cards from elsewhere
    /// aren't the Backlog's to take.
    private func reorderBacklog(_ items: [String], before target: UUID?, in column: [CodingTask]) -> Bool {
        guard let reorder = actions.reorder else { return false }
        var column = column
        var moved = false
        for id in items.compactMap(UUID.init(uuidString:)) where id != target {
            guard let t = store.task(id), t.stage == .backlog else { continue }
            let rank = CodingTask.rank(dropping: id, before: target, in: column)
            // No room left between the two neighbours: respace that gap,
            // with every task the queue sorts on (not just this column).
            let changes = CodingTask.fits(rank, dropping: id, in: column) ? [(id, rank)]
                : CodingTask.respaced(dropping: id, before: target, in: column, all: store.tasks)
            for (cid, r) in changes {
                reorder(cid, r)
                // The next dragged card goes after this one, in the same spot.
                if let i = column.firstIndex(where: { $0.id == cid }) { column[i].queueRank = r }
            }
            column.sort(by: CodingTask.backlogOrder)
            moved = true
        }
        return moved
    }

    private var planColumn: some View {
        // Phase cards in plan order (creation order = the planner's order).
        let tasks = store.tasks(in: .planning)
            .sorted { $0.createdAt < $1.createdAt }
        let selected = selectedPhases.intersection(tasks.map(\.id))
        return KanbanColumn(title: NSLocalizedString("Plan", comment: "kanban column"),
                            systemImage: "list.number",
                            count: tasks.count,
                            tint: .blue,
                            emptyText: NSLocalizedString(
                                "No phases yet — click Plan First on a Backlog task.",
                                comment: "kanban"),
                            subtitle: NSLocalizedString("Phases, in order", comment: "kanban column")) {
            if !selected.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        for id in tasks.map(\.id) where selected.contains(id) {
                            actions.start(id)
                        }
                        selectedPhases.removeAll()
                    } label: {
                        Label(String(format: NSLocalizedString(
                            "Start %d Selected", comment: "plan column"), selected.count),
                              systemImage: "play.fill")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .help(NSLocalizedString(
                        "Starts every selected phase. Phases whose dependencies aren't Done queue and start automatically when they are.",
                        comment: "plan column"))
                    Button(NSLocalizedString("Clear", comment: "plan column")) {
                        selectedPhases.removeAll()
                    }
                    .controlSize(.small)
                    Spacer(minLength: 0)
                    Button(role: .destructive) {
                        confirmingBatchDelete = true
                    } label: {
                        Label(NSLocalizedString("Remove", comment: "plan column"),
                              systemImage: "trash")
                    }
                    .controlSize(.small)
                    .help(NSLocalizedString("Remove every selected phase from the board",
                                            comment: "plan column"))
                    .confirmationDialog(
                        String(format: NSLocalizedString(
                            "Remove %d selected phase(s)?", comment: "plan column"),
                            selected.count),
                        isPresented: $confirmingBatchDelete, titleVisibility: .visible
                    ) {
                        Button(NSLocalizedString("Remove", comment: "plan column"),
                               role: .destructive) {
                            for id in tasks.map(\.id) where selected.contains(id) {
                                actions.delete(id)
                            }
                            selectedPhases.removeAll()
                        }
                        Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
                    } message: {
                        Text(NSLocalizedString("This can't be undone.", comment: "remove card"))
                    }
                }
                .padding(.bottom, 2)
            }
            ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                PlanPhaseCard(
                    task: task,
                    number: index + 1,
                    accentHex: accentHex(for: task.profileID),
                    workspaceName: workspaceName(for: task.profileID),
                    parentTitle: task.parentTaskID.flatMap { store.task($0)?.title },
                    dependsOnNumbers: (task.dependsOn ?? []).compactMap { depID in
                        tasks.firstIndex { $0.id == depID }.map { $0 + 1 }
                    },
                    depsMet: task.unmetDependencies(in: store.tasks).isEmpty,
                    isSelected: selectedPhases.contains(task.id),
                    onToggleSelect: {
                        if selectedPhases.contains(task.id) { selectedPhases.remove(task.id) }
                        else { selectedPhases.insert(task.id) }
                    },
                    onEdit: { editing = task },
                    menu: CardMenuItem.list([
                        .init(title: NSLocalizedString("Start", comment: "")) { actions.start(task.id) },
                        .init(title: NSLocalizedString("Edit…", comment: "")) { editing = task },
                        .init(title: selectedPhases.contains(task.id)
                              ? NSLocalizedString("Deselect", comment: "plan card menu")
                              : NSLocalizedString("Select", comment: "plan card menu")) {
                            if selectedPhases.contains(task.id) { selectedPhases.remove(task.id) }
                            else { selectedPhases.insert(task.id) }
                        },
                        .divider,
                        .init(title: NSLocalizedString("Remove Task", comment: "task card"),
                              role: .destructive) { actions.delete(task.id) },
                    ]))
                    .draggable(task.id.uuidString)
                    .modifier(RemovableCard(title: task.title, stage: task.stage) {
                        actions.delete(task.id)
                    })
            }
        }
    }

    /// A budget changed in the editor goes on its own: a saved task's save
    /// leaves it alone (a new one's carries it).
    private func saveBudget(of saved: CodingTask, opened: CodingTask) {
        guard saved.budget?.dollars != opened.budget?.dollars, store.task(saved.id) != nil else { return }
        actions.setBudget?(saved.id, saved.budget?.dollars, nil)
    }

    /// Likewise its size.
    private func saveSize(of saved: CodingTask, opened: CodingTask) {
        guard saved.size != opened.size || saved.model != opened.model, store.task(saved.id) != nil else { return }
        actions.setSize?(saved.id, saved.size, saved.model, false)
    }

    /// "Change Model…" for a task under way; nil: its agent has no choice.
    private func changeModelItem(_ task: CodingTask) -> [CardMenuItem.Draft] {
        guard TaskModels.routed.contains(task.tool), models(for: task) != nil else { return [] }
        return [.init(title: NSLocalizedString("Change Model…", comment: "task card menu")) { changingModel = task }]
    }

    /// The models that cost nothing a task out of budget could go on with.
    private func freeModels(for task: CodingTask) -> [TaskRoute] {
        guard task.budget?.isStopped == true, TaskModels.routed.contains(task.tool), models(for: task) != nil,
              let p = profilesProvider().first(where: { $0.id == task.profileID }) else { return [] }
        return (actions.modelGroups(p) ?? []).filter(\.isFree).flatMap { g in g.models.compactMap { TaskRoute(place: g.place, model: $0) } }
    }

    /// The sizes' models where a task runs; nil: its host has no sizes.
    private func models(for task: CodingTask) -> TaskModels? {
        guard actions.offersSizes(), actions.setSize != nil, task.delegationID == nil else { return nil }
        return profilesProvider().first { $0.id == task.profileID }?.models
    }

    private var inProgressColumn: some View {
        let tasks = store.tasks(in: .inProgress)
        return KanbanColumn(title: NSLocalizedString("In Progress", comment: "kanban column"),
                            systemImage: "play.circle",
                            count: tasks.count,
                            tint: .blue,
                            emptyText: NSLocalizedString("Nothing running", comment: "kanban"),
                            subtitle: NSLocalizedString("Agents at work", comment: "kanban column")) {
            ForEach(tasks) { task in
                if let a = task.assignment, a.kind != .worktree {
                    AssignedTaskCard(
                        task: task,
                        accentHex: accentHex(for: task.profileID),
                        workspaceName: workspaceName(for: task.profileID),
                        onOpen: { actions.openAssignee(task) },
                        onAnswer: { await actions.answer(task.id, $0, $1, $2) },
                        attachmentLimit: actions.answerAttachmentLimit,
                        onRecall: { actions.recall(task.id, $0) })
                } else {
                InProgressTaskCard(
                    task: task,
                    accentHex: accentHex(for: task.profileID),
                    workspaceName: workspaceName(for: task.profileID),
                    status: liveStatus(of: task),
                    couldntStart: TaskLiveState.couldntStart(task, in: model, sessions: sessionStore),
                    onOpen: { actions.jumpToRun(task) },
                    onResume: { actions.resume(task.id) },
                    onStartOver: { actions.startOver(task.id) },
                    onMarkDone: { requestMarkDone(task) },
                    onMoveToReview: { actions.moveToTesting(task.id) },
                    onRaiseBudget: actions.setBudget.map { set in { set(task.id, $0, $1) } },
                    cheaper: models(for: task)?.cheaper(for: task),
                    freeModels: freeModels(for: task),
                    onFreeModel: { actions.setSize?(task.id, nil, $0.text, false) },
                    onStop: { actions.stop(task.id) },
                    menu: CardMenuItem.list([
                        .init(title: NSLocalizedString("Open Session", comment: "task card")) {
                            actions.jumpToRun(task)
                        },
                    ] + changeModelItem(task) + [
                        task.restartNeeded == true
                            ? .init(title: NSLocalizedString("Start Over", comment: "task card")) {
                                actions.startOver(task.id)
                            }
                            : .init(title: NSLocalizedString("Restart Session", comment: "")) {
                                actions.resume(task.id)
                            },
                        .init(title: NSLocalizedString("Move to Review", comment: "")) {
                            actions.moveToTesting(task.id)
                        },
                        .init(title: NSLocalizedString("Mark Done", comment: "review")) {
                            requestMarkDone(task)
                        },
                        .init(title: NSLocalizedString("Stop & Return to Backlog", comment: "task card")) {
                            actions.stop(task.id)
                        },
                        .divider,
                        .init(title: NSLocalizedString("Stop & Discard Branch", comment: ""),
                              role: .destructive) { actions.destroy(task.id) },
                        .init(title: NSLocalizedString("Remove Task Only", comment: ""),
                              role: .destructive) { actions.delete(task.id) },
                    ]))
                    .modifier(RemovableCard(title: task.title, stage: task.stage,
                                            onRemove: { actions.delete(task.id) },
                                            onDestroy: { actions.destroy(task.id) }))
                }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            // Backlog → In Progress: start it (a new agent in a worktree).
            var took = false
            for id in items.compactMap(UUID.init(uuidString:)) {
                guard let t = store.task(id), t.stage == .backlog || t.stage == .planning,
                      !t.title.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                actions.start(id)
                took = true
            }
            return took
        }
    }

    /// A Review card that can go in a batch merge: something to merge, not
    /// landing already.
    private func batchable(_ t: CodingTask) -> Bool {
        !t.isNoCode && !t.isLocating && t.branch != nil && (t.landing == nil || t.landing?.phase == .needsYou)
    }

    private func toggleReview(_ id: UUID) {
        if selectedReview.contains(id) { selectedReview.remove(id) } else { selectedReview.insert(id) }
    }

    private var testingColumn: some View {
        let tasks = store.tasks(in: .testing)
        let selected = tasks.filter { selectedReview.contains($0.id) && batchable($0) }
        return KanbanColumn(title: NSLocalizedString("Review", comment: "kanban column"),
                            systemImage: "eye",
                            count: tasks.count,
                            tint: .purple,
                            emptyText: NSLocalizedString("Nothing to review", comment: "kanban"),
                            subtitle: NSLocalizedString("Waiting for your review", comment: "kanban column")) {
            if let mergeBatch = actions.mergeBatch, !selected.isEmpty {
                HStack(spacing: 8) {
                    Button { confirmingBatchMerge = true } label: {
                        Label(String(format: NSLocalizedString("Merge %d Selected…", comment: "review column"),
                                     selected.count),
                              systemImage: "arrow.triangle.merge")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .help(NSLocalizedString(
                        "Merges every selected task into its target in one go: Bromure merges the clean ones itself; the rest go to one agent, which merges them all, fixes conflicts and runs the checks once.",
                        comment: "review column"))
                    .sheet(isPresented: $confirmingBatchMerge) {
                        BatchMergeSheet(
                            titles: selected.map(\.title),
                            targets: Set(selected.compactMap(\.landingTarget)).sorted(),
                            agentName: selected.first?.workerName ?? "",
                            onCancel: { confirmingBatchMerge = false },
                            onConfirm: { push in
                                confirmingBatchMerge = false
                                mergeBatch(selected.map(\.id), push)
                                selectedReview.removeAll()
                            })
                    }
                    Button(NSLocalizedString("Clear", comment: "plan column")) { selectedReview.removeAll() }
                        .controlSize(.small)
                    Spacer(minLength: 0)
                }
                .padding(.bottom, 2)
            }
            ForEach(tasks) { task in
                TestingTaskCard(
                    task: task,
                    accentHex: accentHex(for: task.profileID),
                    workspaceName: workspaceName(for: task.profileID),
                    onOpen: { actions.openReview(task.id) },
                    onOpenSession: { task.delegationID != nil ? actions.openAssignee(task) : actions.jumpToRun(task) },
                    onMarkDone: { requestMarkDone(task) },
                    onRetry: actions.retryLanding.map { retry in { retry(task.id) } },
                    isSelected: actions.mergeBatch != nil && batchable(task) ? selectedReview.contains(task.id) : nil,
                    onToggleSelect: { toggleReview(task.id) },
                    onAnswer: { await actions.answer(task.id, $0, $1, $2) },
                    attachmentLimit: actions.answerAttachmentLimit,
                    stronger: models(for: task)?.stronger(for: task),
                    onStronger: actions.setSize.map { set in { set(task.id, $0, nil, true) } },
                    menu: testingMenu(task))
                    .draggable(task.id.uuidString)
                    .modifier(RemovableCard(title: task.title, stage: task.stage,
                                            onRemove: { actions.delete(task.id) },
                                            onDestroy: { confirmingDiscard = task }))
            }
        }
    }

    /// A Review card's menu: right-click, AXShowMenu and VoiceOver actions.
    private func testingMenu(_ task: CodingTask) -> [CardMenuItem] {
        let landable = task.landing == nil || task.landing?.phase == .needsYou
        var d: [CardMenuItem.Draft] = [
            .init(title: task.isNoCode ? NSLocalizedString("Read Report", comment: "task card")
                                       : NSLocalizedString("Review Changes", comment: "task card")) {
                actions.openReview(task.id)
            },
            .init(title: NSLocalizedString("Open Session", comment: "task card")) {
                task.delegationID != nil ? actions.openAssignee(task) : actions.jumpToRun(task)
            },
        ]
        if task.landing?.phase == .needsYou, let retry = actions.retryLanding {
            d.append(.init(title: NSLocalizedString("Retry Landing", comment: "task card")) {
                retry(task.id)
            })
        }
        if let check = actions.check, actions.offersChecks(), task.landing == nil, !task.isNoCode, !task.isLocating {
            d.append(task.isBeingChecked
                ? .init(title: NSLocalizedString("Skip the Check", comment: "review card menu")) { check(task.id, false) }
                : .init(title: task.check == nil
                        ? NSLocalizedString("Check the Work", comment: "review card menu: have a second agent check it")
                        : NSLocalizedString("Check Again", comment: "review card menu")) { check(task.id, true) })
        }
        if landable {
            d += changeModelItem(task)
            d.append(.init(title: NSLocalizedString("Mark Done", comment: "review")) { requestMarkDone(task) })
        }
        if actions.mergeBatch != nil, batchable(task) {
            d.append(.init(title: selectedReview.contains(task.id)
                           ? NSLocalizedString("Deselect", comment: "plan card menu")
                           : NSLocalizedString("Select for a Batch Merge", comment: "review card menu")) {
                toggleReview(task.id)
            })
        }
        if !task.isNoCode, !task.isLocating, landable {
            d.append(.init(title: String(format: NSLocalizedString("Merge into %@…", comment: "kanban menu"),
                                         task.landingTarget ?? NSLocalizedString("parent", comment: "kanban menu"))) {
                requestMerge(task)
            })
        }
        d.append(.init(title: NSLocalizedString("Back to In Progress", comment: "")) {
            actions.backToInProgress(task.id)
        })
        d.append(.divider)
        if task.branch != nil {
            d.append(.init(title: NSLocalizedString("Discard Branch…", comment: "review"),
                           role: .destructive) { confirmingDiscard = task })
        }
        d.append(.init(title: NSLocalizedString("Remove Task Only", comment: ""),
                       role: .destructive) { actions.delete(task.id) })
        return CardMenuItem.list(d)
    }

    /// A Done card's menu: the transcript, the pull request, the session
    /// while it's still alive, removal.
    private func doneMenu(_ task: CodingTask) -> [CardMenuItem] {
        var d: [CardMenuItem.Draft] = [
            .init(title: NSLocalizedString("Read Transcript", comment: "task card menu")) {
                actions.openTranscript(task.id)
            },
        ]
        if let status = liveStatus(of: task), status != .ended, status != .asleep {
            d.append(.init(title: NSLocalizedString("Open Session", comment: "task card")) {
                actions.jumpToRun(task)
            })
        }
        if let pr = task.pullRequestURL, let url = URL(string: pr) {
            d.append(.link(NSLocalizedString("Open Pull Request", comment: "review"), url))
        }
        d.append(.divider)
        d.append(.init(title: NSLocalizedString("Remove Task", comment: ""), role: .destructive) {
            actions.delete(task.id)
        })
        return CardMenuItem.list(d)
    }

    private var doneColumn: some View {
        let tasks = store.tasks(in: .done)
        return KanbanColumn(title: NSLocalizedString("Done", comment: "kanban column"),
                            systemImage: "checkmark.circle",
                            count: tasks.count,
                            tint: .green,
                            emptyText: NSLocalizedString("Nothing done yet", comment: "kanban"),
                            subtitle: NSLocalizedString("Landed or closed", comment: "kanban column: Done subtitle")) {
            ForEach(tasks) { task in
                DoneTaskCard(task: task,
                             accentHex: accentHex(for: task.profileID),
                             workspaceName: workspaceName(for: task.profileID),
                             onOpen: { actions.openTranscript(task.id) },
                             menu: doneMenu(task))
                    .modifier(RemovableCard(title: task.title, stage: task.stage) {
                        actions.delete(task.id)
                    })
            }
        }
        .dropDestination(for: String.self) { items, _ in
            // Review → Done: Mark Done (asks first when there's code).
            for id in items.compactMap(UUID.init(uuidString:)) {
                guard let t = store.task(id), t.stage == .testing else { continue }
                requestMarkDone(t)
                return true
            }
            return false
        }
    }
}

// MARK: - Cards

/// Hover-revealed ✕ on a kanban card, behind a confirmation so a stray
/// click can't nuke a task. Removal deletes the card only — a running
/// agent session, its branch, and its worktree are untouched.
/// "Merge N tasks?" — a sheet, not a confirmation dialog: every approved
/// title is listed, and a long batch grew the alert past the screen, its
/// buttons out of reach. The list scrolls; the buttons stay put.
struct BatchMergeSheet: View {
    let titles: [String]
    let targets: [String]
    let agentName: String
    let onCancel: () -> Void
    let onConfirm: (_ push: Bool) -> Void
    /// Button titles: Cancel, Merge, Merge & Push (a test passes others).
    var labels = (cancel: NSLocalizedString("Cancel", comment: ""),
                  merge: NSLocalizedString("Merge", comment: "landing confirm"),
                  push: NSLocalizedString("Merge & Push", comment: "landing confirm"))
    /// iPhone: the sheet fills the screen, no fixed width.
    @Environment(\.horizontalSizeClass) private var hSize

    @ViewBuilder private var buttons: some View {
        Button(labels.cancel, action: onCancel)
            .keyboardShortcut(.cancelAction)
        Button(labels.merge) { onConfirm(false) }
            .keyboardShortcut(.defaultAction)
        // ⌘↩: the one that also pushes.
        Button(labels.push) { onConfirm(true) }
            .keyboardShortcut(.return, modifiers: .command)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(format: NSLocalizedString("Merge %d tasks?", comment: "review column"), titles.count))
                .font(.system(size: 15, weight: .semibold))
            Text(String(format: NSLocalizedString(
                "Into %1$@. Bromure merges each one directly when it can; the others go to one agent — %2$@ — which merges them all, fixes conflicts and runs the tests once. Afterwards the branches are removed and the sessions archived.",
                comment: "review column: batch merge"),
                targets.joined(separator: ", "), agentName))
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
            // What's approved, in full: a card shows three lines of its title.
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(titles.enumerated()), id: \.offset) { _, title in
                        Text("• \(title)")
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
            }
            .frame(minHeight: min(CGFloat(titles.count) * 20 + 16, 260), maxHeight: 260)
            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
            // Three buttons side by side don't fit every language (German
            // runs past the width): then they stack, Merge & Push still on
            // screen.
            ViewThatFits(in: .horizontal) {
                HStack {
                    Spacer()
                    buttons
                }
                VStack(alignment: .trailing, spacing: 8) {
                    buttons
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(20)
        .frame(width: hSize == .compact ? nil : 460)
    }
}

private struct RemovableCard: ViewModifier {
    let title: String
    let stage: CodingTask.Stage
    let onRemove: () -> Void
    /// Kill the agent + delete the worktree/branch too. Offered for cards
    /// that have (or may have) a session or checkout behind them.
    var onDestroy: (() -> Void)?

    @State private var hovering = false
    @State private var confirming = false

    private var hasBackingWork: Bool {
        onDestroy != nil && (stage == .inProgress || stage == .testing)
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if hovering {
                    Button {
                        confirming = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color.white, Color.secondary)
                    }
                    .buttonStyle(.plain)
                    // Just outside the card's corner: inside it, it sat on
                    // the card's own top-right controls (Assign).
                    .offset(x: 7, y: -7)
                    .help(NSLocalizedString("Remove Task", comment: ""))
                }
            }
            .onHover { hovering = $0 }
            .confirmationDialog(
                String(format: NSLocalizedString("Remove “%@”?",
                                                 comment: "remove card"), title),
                isPresented: $confirming, titleVisibility: .visible
            ) {
                if hasBackingWork {
                    Button(stage == .inProgress
                           ? NSLocalizedString("Stop & Discard Branch",
                                               comment: "remove card")
                           : NSLocalizedString("Discard Branch",
                                               comment: "remove card"),
                           role: .destructive) {
                        onDestroy?()
                    }
                    Button(NSLocalizedString("Remove Task Only", comment: "remove card")) {
                        onRemove()
                    }
                } else {
                    Button(NSLocalizedString("Remove", comment: ""), role: .destructive) {
                        onRemove()
                    }
                }
                Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
            } message: {
                Text(hasBackingWork
                     ? NSLocalizedString(
                        "Discarding ends the agent's session and deletes its branch and worktree, with any uncommitted or unmerged work. “Remove Task Only” leaves them in the workspace.",
                        comment: "remove card")
                     : NSLocalizedString("This can't be undone.", comment: "remove card"))
            }
    }
}


/// One decomposed phase in the Plan column: numbered, selectable for batch
/// start, with dependency and queue state. Clicking the body edits; the
/// checkbox selects; starting happens from the selection bar or the
/// context menu — phases run fully autonomously.
private struct PlanPhaseCard: View {
    let task: CodingTask
    let number: Int
    let accentHex: String
    var workspaceName: String = ""
    let parentTitle: String?
    let dependsOnNumbers: [Int]
    let depsMet: Bool
    let isSelected: Bool
    let onToggleSelect: () -> Void
    let onEdit: () -> Void
    /// The card's menu (built by the column).
    var menu: [CardMenuItem] = []

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onToggleSelect) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor)
                                                : AnyShapeStyle(.tertiary))
            }
            .buttonStyle(.plain)
            .padding(.top, 1)
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("\(number)")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Color(hex: accentHex)))
                        Text(task.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                    }
                    let excerpt = plainExcerpt(task.details)
                    if !excerpt.isEmpty {
                        Text(excerpt)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    HStack(spacing: 6) {
                        if let parentTitle {
                            Label(parentTitle, systemImage: "arrow.turn.down.right")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if task.isStarting {
                            CardStatusPill(text: NSLocalizedString("Starting…", comment: "task card"),
                                           tint: .blue, spinning: true)
                        } else if task.queuedAt != nil {
                            Text(NSLocalizedString("queued", comment: "plan card"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .help(NSLocalizedString(
                                    "Starts automatically when its dependencies are Done.",
                                    comment: "plan card"))
                        }
                        if !dependsOnNumbers.isEmpty {
                            Label(dependsOnNumbers.map(String.init).joined(separator: ","),
                                  systemImage: depsMet ? "lock.open" : "lock")
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(depsMet ? AnyShapeStyle(.secondary)
                                                         : AnyShapeStyle(Color.orange))
                                .help(NSLocalizedString(
                                    "Phases that must be Done before this one starts.",
                                    comment: "plan card"))
                        }
                    }
                    if let err = task.lastError {
                        CardErrorLine(text: err)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .modifier(CardChrome(borderTint: isSelected ? .accentColor : .clear))
        .modifier(CardAccessibility(
            label: [String(format: NSLocalizedString("Phase %d", comment: "plan card: accessibility"), number),
                    task.title,
                    workspaceName.isEmpty ? nil : workspaceName,
                    isSelected ? NSLocalizedString("Selected", comment: "plan card: accessibility") : nil,
                    task.isStarting ? NSLocalizedString("Starting…", comment: "task card")
                        : task.queuedAt != nil ? NSLocalizedString("queued", comment: "plan card") : nil,
                    task.lastError].compactMap { $0 }.joined(separator: ", "),
            hint: NSLocalizedString("Edit…", comment: ""),
            onPress: onEdit,
            menu: menu))
    }
}

/// A brief's markdown as one line of plain prose, for card excerpts:
/// headings, list markers, emphasis and code fences dropped.
func plainExcerpt(_ markdown: String) -> String {
    var out: [String] = []
    var inFence = false
    for raw in markdown.split(whereSeparator: \.isNewline) {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("```") { inFence.toggle(); continue }
        if inFence || line.isEmpty { continue }
        while let f = line.first, "#>-*+".contains(f) {
            line.removeFirst()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty {
            line = String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
        }
        line = line.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        if !line.isEmpty { out.append(line) }
        if out.joined(separator: " ").count > 400 { break }
    }
    return out.joined(separator: " ")
}

/// A card's error: two lines, full text on hover — and a click on it
/// unfolds the rest (a tooltip alone was easy to miss, and the card's own
/// click opens the editor, not the error).
private struct CardErrorLine: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9.5))
                Text(text)
                    .lineLimit(expanded ? nil : 2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(text)
        .accessibilityHint(expanded
            ? NSLocalizedString("Click to fold the error", comment: "task card")
            : NSLocalizedString("Click to read the whole error", comment: "task card"))
    }
}

/// A running/review card's header: the workspace chip, its date and the
/// card's pill on one line when they fit; else the date goes; else the pill
/// takes a row of its own — the chip is never squeezed to "…" (or
/// "QA-…rity") by the pill beside it.
struct CardHeader<Trailing: View>: View {
    let workspaceName: String
    let accentHex: String
    let task: CodingTask
    @ViewBuilder var trailing: Trailing

    private var chip: some View { WorkspaceChip(name: workspaceName, accentHex: accentHex) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                chip.fixedSize()
                TaskDateLabel(task: task).fixedSize()
                Spacer(minLength: 4)
                trailing.fixedSize()
            }
            HStack(spacing: 6) {
                chip.fixedSize()
                Spacer(minLength: 4)
                trailing.fixedSize()
            }
            VStack(alignment: .leading, spacing: 5) {
                chip
                HStack(spacing: 0) {
                    trailing.fixedSize()
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// A card header's date: shown whole when it fits next to the workspace
/// chip and the card's controls, dropped otherwise (the chip and the
/// controls matter more; the editor shows both dates).
struct CardDateSlot: View {
    let task: CodingTask

    var body: some View {
        ViewThatFits(in: .horizontal) {
            TaskDateLabel(task: task)
            Color.clear.frame(width: 0, height: 0)
        }
        .layoutPriority(-1)
    }
}

private struct BacklogTaskCard: View {
    let task: CodingTask
    let accentHex: String
    let workspaceName: String
    /// Set when this card is an agent-filed subtask of another task.
    let parentTitle: String?
    let onEdit: () -> Void
    /// Jump to the live planning session (while one is running).
    let onOpenSession: () -> Void
    let onStart: () -> Void
    let onPlan: () -> Void
    let onDelete: () -> Void
    /// Its place in its assignee's queue (1 = next), when queued.
    var queuePosition: Int? = nil
    /// Open the "who picks this up" sheet; nil = queues aren't available.
    var onAssign: (() -> Void)? = nil
    var onUnassign: (() -> Void)? = nil

    /// While the planning session runs, the card IS the door to it.
    private var planningLive: Bool {
        task.validationInFlight && task.branchSlug != nil
    }

    private var untitled: Bool { task.title.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        Button(action: { planningLive ? onOpenSession() : onEdit() }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    WorkspaceChip(name: workspaceName, accentHex: accentHex)
                        .layoutPriority(1)
                    CardDateSlot(task: task)
                    Spacer(minLength: 4)
                    if let files = task.attachments, !files.isEmpty {
                        Label("\(files.count)", systemImage: "paperclip")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .help(files.map(\.name).joined(separator: "\n"))
                            .accessibilityLabel(String(format: NSLocalizedString("%d attached files", comment: "task card: attachment count"), files.count))
                    }
                    if let onAssign, !planningLive {
                        Button(action: onAssign) {
                            if let a = task.assignment {
                                Label(a.label, systemImage: a.kind == .switchboard ? "switch.2" : a.kind == .room ? "square.grid.2x2"
                                      : a.kind == .worktree ? "arrow.triangle.branch" : "person.crop.circle")
                                    .lineLimit(1)
                            } else {
                                Label(NSLocalizedString("Assign", comment: "task card"),
                                      systemImage: "person.crop.circle.badge.plus")
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(task.assignment == nil ? Color.secondary : Color.indigo)
                        // One line, always: squeezed, the label wrapped one
                        // syllable per line ("As/sig/n"). An assignee name
                        // may truncate, capped so the chip keeps its room.
                        .lineLimit(1)
                        .fixedSize(horizontal: task.assignment == nil, vertical: false)
                        .frame(maxWidth: task.assignment == nil ? nil : 120, alignment: .trailing)
                        .layoutPriority(2)
                        .help(task.assignment.map { a in
                            String(format: NSLocalizedString("Assigned to %@ — click to change", comment: "task card"), a.label)
                        } ?? NSLocalizedString("Who picks this task up", comment: "task card"))
                    }
                    if planningLive {
                        CardStatusPill(text: NSLocalizedString("Planning", comment: "task card"),
                                       tint: .blue, spinning: true)
                            .fixedSize()
                            .layoutPriority(3)
                            .help(NSLocalizedString(
                                "A visible planning session is running — click the task to open it; phases appear in the Plan column as it files them.",
                                comment: ""))
                    } else if task.validation != nil {
                        Image(systemName: "person.fill.checkmark")
                            .font(.system(size: 10))
                            .foregroundStyle(.purple)
                            .help(NSLocalizedString("Plan reviewed by the agent", comment: ""))
                    }
                }
                Text(untitled ? NSLocalizedString("Untitled task", comment: "") : task.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                let excerpt = plainExcerpt(task.details)
                if !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if task.interruptedAt != nil {
                    let from = task.interruptedFrom ?? ""
                    Label(from.isEmpty
                          ? NSLocalizedString("Interrupted", comment: "backlog card: taken back from its assignee")
                          : String(format: NSLocalizedString("Interrupted — taken back from %@", comment: "backlog card"), from),
                          systemImage: "pause.circle")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .help(NSLocalizedString("Assign it to someone else, or start it", comment: "backlog card: interrupted"))
                }
                if let parentTitle {
                    Label(String(format: NSLocalizedString("part of “%@”", comment: ""),
                                 parentTitle),
                          systemImage: "arrow.turn.down.right")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let err = task.lastError {
                    CardErrorLine(text: err)
                }
                if task.isStarting {
                    // Checks run before the card moves (workspace up, folder
                    // there, a repository of its own): an In Progress card
                    // is a task that really started.
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        CardStatusPill(text: NSLocalizedString("Starting…", comment: "task card"),
                                       tint: .blue, spinning: true)
                            .help(NSLocalizedString(
                                "Checking the workspace and the folder — the task moves to In Progress once its agent can start.",
                                comment: "task card"))
                    }
                } else if let a = task.assignment, let pos = queuePosition, task.lastError == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "hourglass")
                        Text(pos == 1
                             ? String(format: NSLocalizedString("Next for %@", comment: "task card"), a.label)
                             : String(format: NSLocalizedString("#%1$d in %2$@'s queue", comment: "task card"), pos, a.label))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let onUnassign {
                            Button(NSLocalizedString("Unassign", comment: "task card"), action: onUnassign)
                                .buttonStyle(.borderless)
                                .font(.system(size: 10.5))
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.indigo)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                } else {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        Button(NSLocalizedString("Plan First", comment: "task card")) { onPlan() }
                            .controlSize(.small)
                            .disabled(untitled || task.validationInFlight)
                            .help(NSLocalizedString(
                                "A planner agent reads the task and the repository, then files ordered phases (with dependencies) in the Plan column.",
                                comment: "task card"))
                        Button {
                            onStart()
                        } label: {
                            Label(NSLocalizedString("Start", comment: "task card"), systemImage: "play.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        // Not while it's being planned: that would run the
                        // whole task in parallel with its own planning.
                        .disabled(untitled || planningLive)
                        .help(NSLocalizedString(
                            "Straight to In Progress: a new agent does the whole task in a fresh worktree and hands you the diff in Review. To give it to a session or a room, use Assign.",
                            comment: "task card"))
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(CardChrome(borderTint: task.lastError != nil ? .red : .clear))
        .modifier(CardAccessibility(
            label: [untitled ? NSLocalizedString("Untitled task", comment: "task card") : task.title,
                    workspaceName.isEmpty ? nil : workspaceName,
                    planningLive ? NSLocalizedString("Planning", comment: "task card")
                        : task.isStarting ? NSLocalizedString("Starting…", comment: "task card")
                        : NSLocalizedString("In backlog", comment: "task card: accessibility state"),
                    task.lastError].compactMap { $0 }.joined(separator: ", "),
            hint: planningLive ? NSLocalizedString("Open Session", comment: "task card")
                               : NSLocalizedString("Edit…", comment: ""),
            onPress: { planningLive ? onOpenSession() : onEdit() },
            menu: menu))
    }

    /// Right-click, AXShowMenu and VoiceOver actions (see CardMenuItem).
    private var menu: [CardMenuItem] {
        var d: [CardMenuItem.Draft] = []
        if planningLive {
            d.append(.init(title: NSLocalizedString("Open Session", comment: "task card"), action: onOpenSession))
        }
        d.append(.init(title: NSLocalizedString("Edit…", comment: ""), action: onEdit))
        if !untitled && !planningLive {
            d.append(.init(title: NSLocalizedString("Start", comment: "task card"), action: onStart))
            if !task.validationInFlight {
                d.append(.init(title: NSLocalizedString("Plan First", comment: "task card"), action: onPlan))
            }
        }
        if let onAssign {
            d.append(.init(title: NSLocalizedString("Assign…", comment: "task card"), action: onAssign))
        }
        if task.assignment != nil, let onUnassign {
            d.append(.init(title: NSLocalizedString("Unassign", comment: "task card"), action: onUnassign))
        }
        d.append(.divider)
        d.append(.init(title: NSLocalizedString("Remove Task", comment: "task card"),
                       role: .destructive, action: onDelete))
        return CardMenuItem.list(d)
    }
}

/// "Who picks this up?": search sessions by @nickname, rooms by #name, or
/// hand it to a new agent.
struct AssignTaskSheet: View {
    let task: CodingTask
    let choices: TaskAssigneeChoices
    var onPick: (TaskAssignment?) -> Void
    var onStartNow: () -> Void
    var onCancel: () -> Void
    @State private var query = ""
    @State private var prWhenDone = TaskAssignment.finishWithPullRequest
    @FocusState private var searchFocused: Bool

    private var q: String {
        query.trimmingCharacters(in: .whitespaces).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "@#"))
    }

    private var sessions: [TaskAssigneeChoices.Session] {
        let all = choices.byName.sessions
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.label.lowercased().contains(q) || $0.workspace.lowercased().contains(q)
        }
    }

    private var rooms: [TaskAssigneeChoices.Room] {
        let all = choices.byName.rooms
        guard !q.isEmpty else { return all }
        return all.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("Who picks this up?", comment: "assign sheet"))
                    .font(.system(size: 16, weight: .semibold))
                Text(task.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding([.horizontal, .top], 18)
            .padding(.bottom, 10)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(NSLocalizedString("@nickname or #room", comment: "assign sheet"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if let s = sessions.first {
                            onPick(TaskAssignment(kind: .session, id: s.id, label: s.label))
                        } else if let r = rooms.first {
                            onPick(TaskAssignment(kind: .room, id: r.id, label: "#" + r.name))
                        }
                    }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if q.isEmpty {
                        row(icon: "arrow.triangle.branch", tint: .blue,
                            title: NSLocalizedString("A new agent", comment: "assign sheet"),
                            subtitle: NSLocalizedString("In its own fresh worktree — queued with the other new-agent tasks", comment: "assign sheet"),
                            selected: task.assignment?.kind == .worktree) { onPick(.newAgent) }
                    }
                    if q.isEmpty || "switchboard".hasPrefix(q) {
                        row(icon: "switch.2", tint: .orange,
                            title: NSLocalizedString("@switchboard", comment: "assign sheet"),
                            subtitle: NSLocalizedString("The app's Switchboard picks the session best placed for it", comment: "assign sheet"),
                            selected: task.assignment?.kind == .switchboard) { onPick(.switchboard) }
                    }
                    if !sessions.isEmpty {
                        header(NSLocalizedString("Sessions", comment: "assign sheet"))
                        ForEach(sessions) { s in
                            row(icon: "person.crop.circle.fill", tint: .indigo, title: s.label,
                                subtitle: [s.workspace, s.busy ? NSLocalizedString("busy — it takes this after its current work", comment: "assign sheet") : ""]
                                    .filter { !$0.isEmpty }.joined(separator: " · "),
                                selected: task.assignment?.kind == .session && task.assignment?.id == s.id) {
                                onPick(TaskAssignment(kind: .session, id: s.id, label: s.label))
                            }
                        }
                    }
                    if !rooms.isEmpty {
                        header(NSLocalizedString("Rooms", comment: "assign sheet"))
                        ForEach(rooms) { r in
                            row(icon: "square.grid.2x2.fill", tint: .teal, title: "#" + r.name,
                                subtitle: NSLocalizedString("The room's Switchboard picks a member", comment: "assign sheet"),
                                selected: task.assignment?.kind == .room && task.assignment?.id == r.id) {
                                onPick(TaskAssignment(kind: .room, id: r.id, label: "#" + r.name))
                            }
                        }
                    }
                    if sessions.isEmpty && rooms.isEmpty && !q.isEmpty {
                        Text(NSLocalizedString("No session or room matches.", comment: "assign sheet"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                    if choices.sessions.isEmpty && q.isEmpty {
                        Text(NSLocalizedString("No sessions yet — start one, give it a @nickname, and it can take tasks from the board.", comment: "assign sheet"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.top, 8)
                    }
                }
                .padding(10)
            }
            Divider()
            HStack {
                Toggle(NSLocalizedString("Open a pull request at delivery (skips review)", comment: "assign sheet"),
                       isOn: Binding(get: { prWhenDone }, set: { prWhenDone = $0; TaskAssignment.finishWithPullRequest = $0 }))
                    .platformCheckboxToggle()
                    .font(.system(size: 11.5))
                    .help(NSLocalizedString("Off: the session or room hands its branch back for your review, and lands it once you approve. On: it pushes and opens a pull request before the task moves to Review.", comment: "assign sheet"))
                Spacer()
                if task.assignment != nil {
                    Button(NSLocalizedString("Unassign", comment: "task card")) { onPick(nil) }
                }
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), action: onCancel)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 440, height: 480)
        .onAppear { searchFocused = true }
    }

    private func header(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 8)
            .padding(.top, 8)
    }

    private func row(icon: String, tint: Color, title: String, subtitle: String, selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundStyle(tint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.1) : .clear))
    }
}

/// An In Progress card for a task handed to a session or a room: who has
/// it, what they last said, and their question when they're blocked.
private struct AssignedTaskCard: View {
    let task: CodingTask
    let accentHex: String
    var workspaceName: String = ""
    var onOpen: () -> Void
    var onAnswer: (UUID?, String, [DroppedFile]) async -> Bool
    var attachmentLimit: Int? = nil
    /// Take it back from the run (branchSlug) the confirmation was for.
    var onRecall: (String?) -> Void
    @State private var answering = false
    @State private var confirmingCancel = false
    /// The run the open confirmation names: handed to someone else while
    /// it's up, Cancel Task asks again rather than take it from them
    /// (Finding CWE-367).
    @State private var cancelRun: String?

    private func askCancel() {
        cancelRun = task.branchSlug
        confirmingCancel = true
    }

    private func confirmCancel() {
        guard task.stage == .inProgress, task.branchSlug != cancelRun else { return onRecall(cancelRun) }
        // Another run on the card now: confirm again, naming its assignee.
        DispatchQueue.main.async { askCancel() }
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Image(systemName: task.assignment?.systemImage ?? "person.crop.circle")
                        Text(task.assignment?.label ?? "")
                            .lineLimit(1)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.indigo)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.indigo.opacity(0.12)))
                    TaskDateLabel(task: task)
                    Spacer(minLength: 4)
                    if task.pendingQuestion != nil {
                        CardStatusPill(text: NSLocalizedString("Question", comment: "task card"),
                                       tint: .red, systemImage: "questionmark")
                    } else if task.delegationID == nil {
                        CardStatusPill(text: NSLocalizedString("Handing over", comment: "task card"),
                                       tint: .secondary, spinning: true)
                    } else {
                        CardStatusPill(text: NSLocalizedString("Working", comment: "task card"),
                                       tint: .blue, spinning: true)
                    }
                }
                Text(task.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if let q = task.pendingQuestion {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(q)
                            .font(.system(size: 11.5))
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            answering = true
                        } label: {
                            Label(NSLocalizedString("Answer…", comment: "task card"),
                                  systemImage: "arrowshape.turn.up.left.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                    }
                    .padding(8)
                    .background(Color.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                } else if let note = task.assigneeNote {
                    Label(note, systemImage: "text.bubble")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                if let err = task.lastError {
                    Text(err).font(.system(size: 10.5)).foregroundStyle(.red).lineLimit(2).help(err)
                }
                // Assigned by mistake, or to the wrong one: taken back, to
                // give to someone else.
                HStack {
                    Spacer(minLength: 0)
                    Button(role: .destructive) { askCancel() } label: {
                        Label(NSLocalizedString("Cancel…", comment: "assigned task card: take the task back"),
                              systemImage: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(.system(size: 10.5, weight: .semibold))
                    .help(NSLocalizedString("Take the task back from its assignee, to assign it to someone else",
                                            comment: "assigned task card"))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .confirmationDialog(
            String(format: NSLocalizedString("Take “%@” back from %@?", comment: "assigned task card: cancel confirmation"),
                   task.title, task.assignment?.label ?? ""),
            isPresented: $confirmingCancel
        ) {
            Button(NSLocalizedString("Cancel Task", comment: "assigned task card: cancel confirmation"),
                   role: .destructive, action: confirmCancel)
            Button(NSLocalizedString("Keep Working", comment: "assigned task card: cancel confirmation"),
                   role: .cancel) {}
        } message: {
            Text(String(format: NSLocalizedString(
                "%@ is told to stop and to disregard the work it did. The card goes back to the Backlog, marked Interrupted, to assign to someone else.",
                comment: "assigned task card: cancel confirmation"), task.assignment?.label ?? ""))
        }
        .modifier(CardChrome(borderTint: task.pendingQuestion != nil ? .red : .indigo))
        .help(NSLocalizedString("Show the session working on it", comment: "task card"))
        .modifier(CardAccessibility(
            label: [task.title, workspaceName.isEmpty ? nil : workspaceName,
                    task.assignment?.label,
                    task.pendingQuestion != nil ? NSLocalizedString("Needs you", comment: "task card: accessibility state")
                        : NSLocalizedString("In progress", comment: "task card: accessibility state"),
                    task.pendingQuestion, task.lastError]
                .compactMap { $0 }.joined(separator: ", "),
            hint: NSLocalizedString("Show the session working on it", comment: "task card"),
            onPress: onOpen,
            menu: CardMenuItem.list(
                [.init(title: NSLocalizedString("Open Session", comment: "task card"), action: onOpen)]
                + (task.pendingQuestion != nil
                   ? [.init(title: NSLocalizedString("Answer…", comment: "task card"),
                            action: { answering = true })] : [])
                + [.divider,
                   .init(title: NSLocalizedString("Cancel…", comment: "assigned task card: take the task back"),
                         role: .destructive, action: { askCancel() })])))
        .modifier(TaskAnswering(task: task, isPresented: $answering,
                                attachmentLimit: attachmentLimit, onAnswer: onAnswer))
    }
}

/// The answer sheet for an assignee's question, from any card that shows
/// it (In Progress, or Review while it lands): the draft, its sending and
/// why a Send didn't go.
private struct TaskAnswering: ViewModifier {
    let task: CodingTask
    @Binding var isPresented: Bool
    var attachmentLimit: Int?
    var onAnswer: (UUID?, String, [DroppedFile]) async -> Bool
    @State private var draft = TaskAnswerDraft()
    @State private var sending = false
    /// The last Send was refused or didn't go (the sheet says why from the
    /// task's current `lastError`).
    @State private var sendFailed = false

    func body(content: Content) -> some View {
        content
        // A sheet, not an alert: a question runs to paragraphs (lists, code)
        // and an answer to a few lines — the alert showed both in a sliver.
        .sheet(isPresented: $isPresented) {
            TaskAnswerSheet(task: task,
                            reply: Binding(get: { draft.text }, set: { draft.edit($0, for: task.pendingAskID) }),
                            stale: draft.isStale(for: task.pendingAskID),
                            sending: sending,
                            error: sendFailed ? (task.lastError ?? NSLocalizedString(
                                "The answer couldn't be sent.", comment: "coding task: answer refused")) : nil,
                            attachments: draft.files,
                            attachmentLimit: attachmentLimit,
                            onAttach: { draft.attach($0, for: task.pendingAskID) },
                            onRemoveAttachment: { draft.removeFile(at: $0, for: task.pendingAskID) },
                            onSend: { text in
                                guard !sending, draft.canSend(to: task.pendingAskID) else { return }
                                sending = true
                                sendFailed = false
                                // The words the sheet took at Send: the
                                // editor may have moved on while a drop loaded.
                                let sent = draft.submitting(text)
                                Task { @MainActor in
                                    let ok = await onAnswer(sent.askID, text, sent.files)
                                    sending = false
                                    // Gone only once the board took it: a
                                    // refused answer stays, with why.
                                    draft = draft.afterSend(sent, accepted: ok)
                                    if ok {
                                        isPresented = false
                                    } else {
                                        sendFailed = true
                                    }
                                }
                            },
                            onCancel: { isPresented = false })   // the draft stays for next time
        }
    }
}

/// An answer being written, and the ask it was written for. The agent can
/// ask again while a draft waits (an ask returns after `waitCap`, and the
/// next replaces the card's question): a draft for an earlier question is
/// never sent to the new one until the user has edited it with the new
/// question on screen.
struct TaskAnswerDraft: Equatable {
    private(set) var text = ""
    private(set) var askID: UUID?
    /// Files dropped on the answer, sent with it (an answer can be files alone).
    private(set) var files: [DroppedFile] = []

    /// Every edit is made with `ask` on screen.
    mutating func edit(_ text: String, for ask: UUID?) {
        self.text = text
        askID = ask
    }

    /// A drop is an edit too: made with `ask` on screen.
    mutating func attach(_ new: [DroppedFile], for ask: UUID?) {
        guard !new.isEmpty else { return }
        files += new
        askID = ask
    }

    mutating func removeFile(at index: Int, for ask: UUID?) {
        guard files.indices.contains(index) else { return }
        files.remove(at: index)
        askID = ask
    }

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty
    }

    /// Written for another question than the one asked now.
    func isStale(for ask: UUID?) -> Bool {
        hasContent && askID != ask
    }

    func canSend(to ask: UUID?) -> Bool {
        ask != nil && askID == ask && hasContent
    }

    /// What a Send hands over: `text` as the sheet took it when Send was
    /// pressed, with the ask and files as they go (a send waiting on a drop
    /// goes later, and the draft may have been edited since).
    func submitting(_ text: String) -> TaskAnswerDraft {
        var d = self
        d.text = text
        return d
    }

    /// The draft once a Send of `sent` came back: gone only when the board
    /// took it and it is still what went (the words as sent, give or take
    /// surrounding space; the same ask and files) — an edit made meanwhile,
    /// even while the send waited on a drop, stays. A refused answer keeps
    /// its text for the user to send again (or rewrite for the new question).
    func afterSend(_ sent: TaskAnswerDraft, accepted: Bool) -> TaskAnswerDraft {
        let same = askID == sent.askID && files == sent.files
            && text.trimmingCharacters(in: .whitespacesAndNewlines)
                == sent.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return accepted && same ? TaskAnswerDraft() : self
    }
}

/// Answer a task's question: the whole question, readable and selectable,
/// above room to write the reply. ⌘↩ sends, Esc closes (the draft is kept).
struct TaskAnswerSheet: View {
    let task: CodingTask
    @Binding var reply: String
    /// The draft was written for an earlier question.
    var stale = false
    /// On its way to the agent: Send waits.
    var sending = false
    /// Why the last Send didn't go (the text is still here).
    var error: String? = nil
    /// Files dropped on the sheet, sent with the answer.
    var attachments: [DroppedFile] = []
    /// Most bytes they may add up to from here (nil: no limit).
    var attachmentLimit: Int? = nil
    /// nil: this sheet takes no files.
    var onAttach: (([DroppedFile]) -> Void)? = nil
    var onRemoveAttachment: (Int) -> Void = { _ in }
    var onSend: (String) -> Void
    var onCancel: () -> Void
    @FocusState private var editorFocused: Bool
    @State private var dropTargeted = false
    @State private var drops = DropLoads()
    @Environment(\.horizontalSizeClass) private var hSize

    private var trimmed: String { reply.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The attachments are more than can go from here.
    var overLimit: Bool {
        guard let attachmentLimit else { return false }
        return attachments.reduce(0) { $0 + $1.data.count } > attachmentLimit
    }

    /// "Drop files here": where files are taken and none are yet.
    var showsAttachHint: Bool { onAttach != nil && attachments.isEmpty }

    /// Send can go: something to say (words or files), and nothing in the way.
    var canSend: Bool {
        (!trimmed.isEmpty || !attachments.isEmpty || drops.isLoading) && !stale && !sending && !overLimit
            && !drops.sendQueued
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Label(String(format: NSLocalizedString("%@ asks", comment: "task answer sheet"),
                             task.assignment?.label ?? NSLocalizedString("The agent", comment: "task answer sheet")),
                      systemImage: "questionmark.bubble.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(task.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            ScrollView {
                MarkdownBlocks(text: task.pendingQuestion ?? "")
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(minHeight: 120, maxHeight: .infinity)
            .layoutPriority(1)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.06)))
            VStack(alignment: .leading, spacing: 6) {
                Text(NSLocalizedString("Your answer", comment: "task card"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $reply)
                    .font(.system(size: 13.5))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 140)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(editorFocused ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1.5))
                    .focused($editorFocused)
                    .disabled(drops.sendQueued)   // sent as it was at Send
                if onAttach != nil {
                    if showsAttachHint {
                        Label(NSLocalizedString("Drop files here to send them with your answer", comment: "task answer sheet: attachment hint"),
                              systemImage: "paperclip")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        PendingAttachmentChips(files: attachments, onRemove: onRemoveAttachment)
                    }
                    if overLimit, let attachmentLimit {
                        Label(String(format: NSLocalizedString("Too large to send from here: up to %@ of files.", comment: "task answer sheet: attachments over the remote limit"),
                                     ByteCountFormatter.string(fromByteCount: Int64(attachmentLimit), countStyle: .file)),
                              systemImage: "exclamationmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                    }
                }
                if stale {
                    Label(NSLocalizedString("The agent asked a new question since you wrote this. Change your answer to send it.", comment: "task answer sheet: the draft was for an earlier question"),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let error {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Text(NSLocalizedString("⌘↩ to send", comment: "task answer sheet"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                Spacer()
                if sending || drops.sendQueued { ProgressView().controlSize(.small) }
                Button(NSLocalizedString("Cancel", comment: ""), role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                // A drop still loading goes with the answer.
                Button(NSLocalizedString("Send", comment: "")) {
                    let text = trimmed
                    drops.whenSettled { onSend(text) }
                }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
            }
        }
        .padding(20)
        .frame(minWidth: hSize == .compact ? nil : 560, idealWidth: 640,
               minHeight: hSize == .compact ? nil : 480, idealHeight: 560)
        // Cancelled while a drop loaded: the queued answer doesn't go.
        .onDisappear { drops.cancelWaiting() }
        // Files dropped anywhere on the sheet go with the answer.
        .onDrop(of: onAttach == nil ? [] : [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            guard let onAttach else { return false }
            return drops.load(providers) { onAttach($0) }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.06))
                    .allowsHitTesting(false)
            }
        }
        .onAppear { editorFocused = true }
    }
}

private struct InProgressTaskCard: View {
    let task: CodingTask
    let accentHex: String
    var workspaceName: String = ""
    /// The task's session, as the sidebar shows it (`TaskLiveState`).
    let status: SessionBucket?
    /// Its agent couldn't start (`TaskLiveState.couldntStart`): the chip
    /// says so, in the words the sidebar row and the stage use.
    var couldntStart = false
    let onOpen: () -> Void
    var onResume: () -> Void = {}
    var onStartOver: () -> Void = {}
    var onMarkDone: () -> Void = {}
    var onMoveToReview: () -> Void = {}
    /// Its budget is used up: more dollars, or stop it.
    var onRaiseBudget: ((Double, TaskSize?) -> Void)? = nil
    /// A size down it could go on with.
    var cheaper: TaskModels.Choice? = nil
    /// Models that cost nothing it could go on with.
    var freeModels: [TaskRoute] = []
    var onFreeModel: (TaskRoute) -> Void = { _ in }
    var onStop: (() -> Void)? = nil
    /// The card's menu (built by the column: it knows every action).
    var menu: [CardMenuItem] = []
    @State private var hovering = false

    /// The sidebar row's and the stage's word for an agent that died at launch.
    static var couldntStartTitle: String { NSLocalizedString("Couldn't start", comment: "session status") }

    /// The agent's turn ended without handing the task in (a provider crash
    /// ends one too) and it isn't back at work or asking something: the
    /// card says so and offers Move to Review.
    private var stoppedWithoutHandIn: Bool {
        task.turnEndedAt != nil && !couldntStart && status != .working && status != .needsYou
    }

    /// No live agent to open: its session is paused, or no tab turned up
    /// within the boot window.
    private func sessionLost(at now: Date) -> Bool {
        switch status {
        case .asleep, .ended: return true
        case nil:
            // A launch that failed (its reason on the card) isn't starting.
            if task.lastError != nil { return true }
            guard let started = task.startedAt else { return true }
            return now.timeIntervalSince(started) >= 300
        default: return false
        }
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                // TimelineView so the whole card re-evaluates on a timer:
                // the relative time ticks, and "starting…" ages into
                // "session gone" even when nothing else redraws the board.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    CardHeader(workspaceName: workspaceName, accentHex: accentHex, task: task) {
                        // The same words, tints and spinner as the session's
                        // sidebar row (SessionBucket).
                        if couldntStart {
                            CardStatusPill(text: Self.couldntStartTitle, tint: .red,
                                           systemImage: "exclamationmark.triangle.fill")
                                .layoutPriority(2)
                        } else if task.budget?.isStopped == true, status != .working {
                            // Never a green "Ready": it waits for the user.
                            CardStatusPill(text: NSLocalizedString("Budget used up", comment: "task budget"), tint: .red,
                                           systemImage: "pause.fill")
                                .layoutPriority(2)
                        } else if let status, status != .asleep, status != .ended {
                            CardStatusPill(text: status.title, tint: status.tint,
                                           spinning: status == .working,
                                           systemImage: status == .needsYou ? "hand.raised.fill" : nil)
                                .layoutPriority(2)
                                .help(status == .idle
                                      ? NSLocalizedString("The agent is waiting at its prompt without having handed the task over — open its session to see where it is.", comment: "task card")
                                      : "")
                        } else if status != nil {
                            CardStatusPill(text: SessionBucket.asleep.title, tint: .secondary,
                                           systemImage: "pause.fill")
                        } else if task.lastError != nil {
                            // The error line below says what went wrong —
                            // never "Starting…" beside it.
                            EmptyView()
                        } else if let started = task.startedAt,
                                  context.date.timeIntervalSince(started) < 300 {
                            // No tab yet: within the boot/attach window that's
                            // normal startup, not a lost session.
                            CardStatusPill(text: NSLocalizedString("Starting…", comment: "task card"),
                                           tint: .secondary, spinning: true)
                        } else {
                            CardStatusPill(text: NSLocalizedString("Session gone", comment: "task card"),
                                           tint: .orange, systemImage: "exclamationmark")
                        }
                    }
                }
                Text(task.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(alignment: .leading, spacing: 8) {
                        if let started = task.startedAt {
                            Label {
                                RelativeTimeText(
                                    format: NSLocalizedString("started %@", comment: ""),
                                    date: started)
                                    .lineLimit(1)
                            } icon: {
                                Image(systemName: "clock")
                            }
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        }
                        if let err = task.lastError {
                            CardErrorLine(text: err)
                        }
                        if let budget = task.budget {
                            TaskBudgetLine(budget: budget, onRaise: onRaiseBudget, cheaper: cheaper,
                                           freeModels: freeModels, onFreeModel: onFreeModel, onStop: onStop)
                        }
                        if stoppedWithoutHandIn, task.budget?.isStopped != true {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Label(NSLocalizedString("Stopped without handing in", comment: "task card"),
                                      systemImage: "hand.raised.slash")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                                    .help(NSLocalizedString(
                                        "The agent's turn ended but it didn't hand the task in. If the work is finished, move it to review.",
                                        comment: "task card"))
                                Spacer(minLength: 0)
                                Button(NSLocalizedString("Move to Review", comment: ""), action: onMoveToReview)
                                    .controlSize(.small)
                            }
                        }
                        HStack(spacing: 6) {
                        if task.restartNeeded == true {
                            // Nothing left to resume into: a fresh run.
                            Button {
                                onStartOver()
                            } label: {
                                Label(NSLocalizedString("Start Over", comment: "task card"),
                                      systemImage: "arrow.counterclockwise")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            .help(NSLocalizedString(
                                "Runs the task again from scratch on a new branch.",
                                comment: "task card"))
                        } else if sessionLost(at: context.date) {
                            // A lost session isn't a dead end: reboot the
                            // workspace and re-launch the agent on the
                            // existing worktree.
                            Button {
                                onResume()
                            } label: {
                                Label(NSLocalizedString("Restart Session", comment: ""),
                                      systemImage: "arrow.clockwise")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            .help(NSLocalizedString(
                                "The session is gone — boot the workspace if needed and relaunch the agent on this task's worktree.",
                                comment: "task card"))
                        } else {
                            HStack(spacing: 3) {
                                Text(NSLocalizedString("Open Session", comment: "task card"))
                                    .lineLimit(1)
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.tint)
                            Spacer(minLength: 0)
                        }
                        // In the card's action row, beside the action —
                        // never on top of a control.
                        if hovering { QuickDoneButton(action: onMarkDone) }
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(CardChrome(borderTint: status == .needsYou || task.lastError != nil || task.budget?.isStopped == true ? .red : .blue))
        .onHover { hovering = $0 }
        .help(NSLocalizedString("Open the task's live session", comment: ""))
        .modifier(CardAccessibility(
            label: [task.title, workspaceName.isEmpty ? nil : workspaceName,
                    couldntStart ? Self.couldntStartTitle : status?.title
                        ?? (task.lastError == nil ? NSLocalizedString("Starting…", comment: "task card") : nil),
                    task.budget?.isStopped == true ? NSLocalizedString("Budget used up", comment: "task budget") : nil,
                    task.budget?.text, task.lastError].compactMap { $0 }.joined(separator: ", "),
            hint: NSLocalizedString("Open the task's live session", comment: ""),
            onPress: onOpen,
            menu: menu))
    }
}

/// The models a task can run on, as the items of a menu: its agent's own, a
/// size's, or another source's.
struct TaskModelItems: View {
    let tool: Profile.Tool
    let models: TaskModels
    let groups: [TaskModelGroup]
    @Binding var size: TaskSize?
    @Binding var model: String?
    /// The source whose model is to be typed in (`TypedTaskModel`).
    @Binding var typing: TaskModelGroup?
    /// The agent these are for is the one chosen (a planner's menu has one
    /// list per agent).
    var isChosen = true
    var onOther: () -> Void = {}

    var body: some View {
        item(NSLocalizedString("Agent's own model", comment: "task size preference"), nil, nil)
        if TaskModels.tools.contains(tool) {
            Section(NSLocalizedString("By size", comment: "task editor: models by the task's size")) {
                ForEach(TaskSize.allCases, id: \.self) { item(models.label(tool, $0), $0, nil) }
            }
        }
        ForEach(groups, id: \.place) { g in
            Section(g.name) {
                ForEach(g.models, id: \.self) { m in item(m, nil, TaskRoute(place: g.place, model: m)) }
                if g.takesAny {
                    Button(NSLocalizedString("Other…", comment: "task editor: type a model's name")) {
                        onOther()
                        typing = g
                    }
                }
            }
        }
    }

    private func item(_ name: String, _ s: TaskSize?, _ route: TaskRoute?) -> some View {
        let now = TaskRoute(model)
        return Toggle(name, isOn: Binding(get: { isChosen && now == route && (now != nil || size == s) }, set: { _ in
            size = s
            model = route?.text
        }))
    }

    /// What a chip says is chosen.
    static func value(_ size: TaskSize?, _ model: String?, tool: Profile.Tool, models: TaskModels) -> String {
        TaskRoute(model)?.model ?? size.map { models.label(tool, $0) }
            ?? NSLocalizedString("Agent's own", comment: "task editor chip: the agent's own model")
    }
}

/// Asks for a model's name when the menu doesn't have it.
struct TypedTaskModel: ViewModifier {
    @Binding var source: TaskModelGroup?
    @Binding var size: TaskSize?
    @Binding var model: String?
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: source) { _, g in
                if let g { name = TaskRoute(model).flatMap { $0.place == g.place ? $0.model : nil } ?? "" }
            }
            .alert(source?.name ?? "", isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } }),
                   presenting: source) { g in
                TextField(NSLocalizedString("Model", comment: "task editor chip"), text: $name)
                Button(NSLocalizedString("Use", comment: "task editor: use the typed model")) {
                    guard let r = TaskRoute(place: g.place, model: name.trimmingCharacters(in: .whitespaces)) else { return }
                    size = nil
                    model = r.text
                }
                Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
            } message: { _ in
                Text(NSLocalizedString("The model's name, exactly as its source spells it.", comment: "task editor"))
            }
    }
}

/// "Change Model…" on the card of a task already under way.
struct TaskModelSheet: View {
    let task: CodingTask
    let models: TaskModels
    let groups: [TaskModelGroup]
    var onCancel: () -> Void
    var onUse: (TaskSize?, String?) -> Void
    @State private var size: TaskSize?
    @State private var model: String?
    @State private var typing: TaskModelGroup?

    init(task: CodingTask, models: TaskModels, groups: [TaskModelGroup],
         onCancel: @escaping () -> Void, onUse: @escaping (TaskSize?, String?) -> Void) {
        self.task = task; self.models = models; self.groups = groups
        self.onCancel = onCancel; self.onUse = onUse
        _size = State(initialValue: task.size)
        _model = State(initialValue: task.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(task.title).font(.headline).lineLimit(2)
            Menu(TaskModelItems.value(size, model, tool: task.tool, models: models)) {
                TaskModelItems(tool: task.tool, models: models, groups: groups, size: $size, model: $model, typing: $typing)
            }
            Text(NSLocalizedString("The agent keeps the conversation. It changes model the next time it's given something to do.", comment: "task card: change model"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), action: onCancel).keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Change Model", comment: "task card: button")) { onUse(size, model) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(size == task.size && model == task.model)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 380)
        #else
        .presentationDetents([.medium])
        #endif
        .modifier(TypedTaskModel(source: $typing, size: $size, model: $model))
    }
}

/// A task's budget on its card: how much of it is used, and, once it's used
/// up, the two ways on.
struct TaskBudgetLine: View {
    let budget: TaskBudget
    /// Raise the limit to this many dollars; nil: can't from here.
    var onRaise: ((Double, TaskSize?) -> Void)? = nil
    /// ... and go on with a smaller model, when there's one.
    var cheaper: TaskModels.Choice? = nil
    var freeModels: [TaskRoute] = []
    var onFreeModel: (TaskRoute) -> Void = { _ in }
    var onStop: (() -> Void)? = nil

    private var tint: Color {
        budget.isStopped ? .red : budget.uncounted != true && budget.isNearlyUsed ? .orange : .accentColor
    }

    /// One more of the same: past what was spent, whatever that was.
    static func raised(_ b: TaskBudget) -> Double { max(b.dollars, b.spend.dollars) + b.step }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if budget.uncounted != true {
                GeometryReader { g in
                    Capsule().fill(Color.primary.opacity(0.10))
                        .overlay(alignment: .leading) {
                            Capsule().fill(tint).frame(width: max(3, g.size.width * budget.fraction))
                        }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
            }
            Text(budget.text)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let w = budget.unpricedText {
                Text(w).font(.system(size: 10.5)).foregroundStyle(.orange)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if budget.isStopped, onRaise != nil || onStop != nil {
                HStack(spacing: 6) {
                    if let onRaise {
                        Button(String(format: NSLocalizedString("Add %@", comment: "task budget: button; %@ = dollars"),
                                      ModelSpend.dollarText(budget.step))) { onRaise(Self.raised(budget), nil) }
                            .buttonStyle(.borderedProminent)
                    }
                    if let onStop {
                        Button(NSLocalizedString("Stop", comment: "task budget: button"), action: onStop)
                    }
                }
                .controlSize(.small)
                if let onRaise, let cheaper {
                    // Its own row: a model's name doesn't fit beside the others.
                    Button(String(format: NSLocalizedString("Add %1$@ on %2$@", comment: "task budget: button; dollars, then a model's name"),
                                  ModelSpend.dollarText(budget.step), TaskRoute.name(cheaper.model))) {
                        onRaise(Self.raised(budget), cheaper.size)
                    }
                    .lineLimit(1)
                    .controlSize(.small)
                    .help(NSLocalizedString("Go on with a smaller model, which costs less.", comment: "task budget"))
                }
                if freeModels.count == 1, let m = freeModels.first {
                    Button(String(format: NSLocalizedString("Go on free on %@", comment: "task budget: button; %@ = a model's name"), m.model)) { onFreeModel(m) }
                        .lineLimit(1)
                        .controlSize(.small)
                        .help(NSLocalizedString("Go on with a model of your own server or this machine, which costs nothing.", comment: "task budget"))
                } else if !freeModels.isEmpty {
                    Menu(NSLocalizedString("Go On for Free", comment: "task budget: menu of the user's own models")) {
                        ForEach(freeModels, id: \.self) { m in Button(m.model) { onFreeModel(m) } }
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .fixedSize()
                    .help(NSLocalizedString("Go on with a model of your own server or this machine, which costs nothing.", comment: "task budget"))
                }
            }
        }
        .help(NSLocalizedString("Counted at the models' list prices. On a subscription this isn't a bill: it's a yardstick.", comment: "task budget"))
    }
}

/// One entry of a card's menu. The same list feeds the right-click menu,
/// AXShowMenu and VoiceOver's actions, so all three always agree.
struct CardMenuItem: Identifiable {
    enum Role { case normal, destructive, divider }
    let id: Int
    let title: String
    var role: Role = .normal
    var url: URL? = nil
    var action: () -> Void = {}

    /// Items with ids by position (stable while the menu reads the same).
    static func list(_ items: [CardMenuItem.Draft]) -> [CardMenuItem] {
        items.enumerated().map { i, d in
            CardMenuItem(id: i, title: d.title, role: d.role, url: d.url, action: d.action)
        }
    }

    /// `items` first, then `menu`: every id renumbered by position.
    static func prepending(_ items: [CardMenuItem.Draft], to menu: [CardMenuItem]) -> [CardMenuItem] {
        list(items + menu.map { Draft(title: $0.title, role: $0.role, url: $0.url, action: $0.action) })
    }

    /// An entry before it gets its position.
    struct Draft {
        let title: String
        var role: Role = .normal
        var url: URL? = nil
        var action: () -> Void = {}
        static var divider: Draft { Draft(title: "", role: .divider) }
        static func link(_ title: String, _ url: URL) -> Draft { Draft(title: title, url: url) }
    }
}

/// A card's right-click menu from its `CardMenuItem`s.
private struct CardMenuContent: View {
    let items: [CardMenuItem]
    var body: some View {
        ForEach(items) { item in
            switch item.role {
            case .divider: Divider()
            case .destructive:
                Button(item.title, role: .destructive, action: item.action)
            case .normal:
                if let url = item.url {
                    Link(item.title, destination: url)
                } else {
                    Button(item.title, action: item.action)
                }
            }
        }
    }
}

#if os(macOS)
/// Pops a card's menu for AXShowMenu (VoiceOver's "show menu"), at the
/// pointer — the same entries as its right-click menu.
@MainActor
private final class CardMenuPopper: NSObject {
    private let items: [CardMenuItem]
    private let openURL: (URL) -> Void
    init(items: [CardMenuItem], openURL: @escaping (URL) -> Void) {
        self.items = items
        self.openURL = openURL
    }

    /// At the pointer, or under `view` (an assistive client's "show menu"
    /// has no pointer to speak of).
    func popUp(in view: NSView? = nil) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.role == .divider { menu.addItem(.separator()); continue }
            let m = NSMenuItem(title: item.title, action: #selector(run(_:)), keyEquivalent: "")
            m.target = self
            m.tag = item.id
            menu.addItem(m)
        }
        // Synchronous: the menu tracks until dismissed, `self` alive throughout.
        if let view {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.height : 0), in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @objc private func run(_ sender: NSMenuItem) {
        guard let item = items.first(where: { $0.id == sender.tag }) else { return }
        if let url = item.url { openURL(url) } else { item.action() }
    }
}

/// The card's accessibility element, in AppKit: a plain NSView that IS the
/// element — role button, its label as AXDescription, its hint as AXHelp,
/// AXPress to open the card, AXShowMenu for its menu, the menu's entries as
/// named actions. SwiftUI's own element for a card only ever exposed the
/// label as AXAttributedDescription (no AXDescription / AXTitle) to tools
/// reading plain attributes, whatever modifiers it was given. Laid over the
/// card, clicks pass through it (`hitTest` → nil): only assistive clients
/// see it.
final class CardAXView: NSView {
    // Set (not just overridden): stored, they answer the attribute API
    // (AXDescription, AXRole, AXHelp) as well as the NSAccessibility one.
    var label = "" { didSet { setAccessibilityLabel(label) } }
    var hint = "" { didSet { setAccessibilityHelp(hint.isEmpty ? nil : hint) } }
    var onPress: () -> Void = {}
    /// A disabled control: AXEnabled false, AXPress does nothing.
    var enabled = true { didSet { setAccessibilityEnabled(enabled) } }
    var axIdentifier: String? { didSet { setAccessibilityIdentifier(axIdentifier) } }
    var menuItems: [CardMenuItem] = []
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityEnabled(true)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityPerformPress() -> Bool {
        guard enabled else { return false }
        onPress(); return true
    }
    override func accessibilityPerformShowMenu() -> Bool {
        guard !menuItems.isEmpty else { return false }
        CardMenuPopper(items: menuItems, openURL: openURL).popUp(in: self)
        return true
    }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let items = menuItems.filter { $0.role != .divider }
        guard !items.isEmpty else { return nil }
        return items.map { item in
            NSAccessibilityCustomAction(name: item.title) { [weak self] in
                if let url = item.url { self?.openURL(url) } else { item.action() }
                return true
            }
        }
    }
}

struct CardAXElement: NSViewRepresentable {
    let label: String
    let hint: String
    let onPress: () -> Void
    let menu: [CardMenuItem]
    let openURL: (URL) -> Void
    var enabled = true
    var identifier: String? = nil

    func makeNSView(context: Context) -> CardAXView { update(CardAXView()) }
    func updateNSView(_ v: CardAXView, context: Context) { _ = update(v) }
    private func update(_ v: CardAXView) -> CardAXView {
        v.label = label
        v.hint = hint
        v.onPress = onPress
        if v.enabled != enabled { v.enabled = enabled }
        if v.axIdentifier != identifier { v.axIdentifier = identifier }
        v.menuItems = menu
        v.openURL = openURL
        return v
    }
}
#endif

#if os(macOS)
extension View {
    /// This button as assistive tools that read PLAIN attributes see it — a
    /// button whose AXDescription is `title` (System Events' "description",
    /// what UI scripts match on). SwiftUI's own element for a Button, even
    /// one labelled by a plain `Text`, carries the name only as
    /// AXAttributedDescription out of process: System Events read the
    /// editor's Save/Cancel as name "missing value", description "button"
    /// (its role description). `.accessibilityLabel` and `Text(verbatim:)`
    /// change only that attributed copy. The control itself is unchanged
    /// (clicks, keyboard shortcut); an AppKit element laid over it
    /// (`CardAXView`, no hit-testing) stands in for it.
    func appKitAccessibleButton(_ title: String, hint: String = "", identifier: String? = nil,
                                enabled: Bool = true, action: @escaping () -> Void) -> some View {
        accessibilityHidden(true)
            .overlay(CardAXElement(label: title, hint: hint, onPress: action, menu: [],
                                   openURL: { NSWorkspace.shared.open($0) },
                                   enabled: enabled, identifier: identifier)
                        .allowsHitTesting(false))
    }
}
#endif

extension View {
    /// Stand a plain text-titled button in for this control in the
    /// accessibility tree: an icon (or icon + label) button exposed its name
    /// only as AXAttributedDescription — AXTitle/AXDescription were empty
    /// for tools that read the plain attributes. The visual control is
    /// unchanged; modifiers after this (hint, value) apply to the stand-in.
    func plainAccessibilityButton(_ title: String, action: @escaping () -> Void) -> some View {
        accessibilityRepresentation { Button(title, action: action) }
    }
}

/// A board card as one accessible control: named by its title and state
/// (VoiceOver reads the label — a `.contain` container dropped it), pressed
/// (AXPress) to open it, its menu on AXShowMenu and as named actions —
/// which is also how its inner buttons stay reachable.
struct CardAccessibility: ViewModifier {
    let label: String
    let hint: String
    let onPress: () -> Void
    var menu: [CardMenuItem] = []
    @Environment(\.openURL) private var openURL

    private func run(_ item: CardMenuItem) {
        if let url = item.url { openURL(url) } else { item.action() }
    }

    /// The menu's actions in the order `accessibilityActions` needs to show
    /// them as the menu does (it lists them in reverse).
    static func actionOrder(_ menu: [CardMenuItem]) -> [CardMenuItem] {
        Array(menu.filter { $0.role != .divider }.reversed())
    }

    func body(content: Content) -> some View {
        #if os(macOS)
        // The card's visible pieces stay out of the tree; the AppKit
        // element laid over it is the card (`CardAXView`).
        content
            .contextMenu { CardMenuContent(items: menu) }
            .accessibilityHidden(true)
            .overlay(CardAXElement(label: label, hint: hint, onPress: onPress, menu: menu,
                                   openURL: { openURL($0) })
                        .allowsHitTesting(false))
        #else
        swiftUIElement(content)
        #endif
    }

    private func swiftUIElement(_ content: Content) -> some View {
        content
            .contextMenu { CardMenuContent(items: menu) }
            // One element for the whole card — a button named by `label`,
            // verbatim (never looked up as a localization key). No stand-in
            // representation: the substituted button carried its own
            // attributed text and the card's label reached assistive tools
            // only as AXAttributedDescription, with no plain description.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityHint(Text(verbatim: hint))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { onPress() }
            .accessibilityActions {
                // Named actions come out last-first; fed reversed they list
                // in the context menu's order.
                ForEach(Self.actionOrder(menu)) { item in
                    Button(item.title) { run(item) }
                }
            }
            #if os(macOS)
            .accessibilityAction(.showMenu) {
                guard !menu.isEmpty else { return }
                CardMenuPopper(items: menu, openURL: { openURL($0) }).popUp()
            }
            #endif
    }
}

/// The hover ✓ on In Progress and Review cards: Mark Done.
private struct QuickDoneButton: View {
    let action: () -> Void
    var body: some View {
        // Icon only: a word here wrapped a letter or two per line beside
        // the card's own action at the narrowest column width.
        Button(action: action) {
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .frame(width: 22, height: 20)
                .background(Circle().fill(Color.green.opacity(0.16)))
                .foregroundStyle(.green)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(NSLocalizedString("Mark Done", comment: "review"))
        .accessibilityLabel(NSLocalizedString("Mark Done", comment: "review"))
    }
}

/// Where a task's check stands, in a line: on its card and in its review.
struct TaskCheckLine: View {
    let check: TaskCheck
    /// The review window has room for what the checker said.
    var detailed = false

    static func text(_ c: TaskCheck) -> String {
        switch c.phase {
        case .running:
            return String(format: NSLocalizedString("%@ is checking the work…", comment: "task check; %@ = agent name"), c.checkerName)
        case .passed:
            return String(format: NSLocalizedString("Checked by %@", comment: "task check: passed; %@ = agent name"), c.checkerName)
        case .failed:
            return String(format: NSLocalizedString("%@ found problems", comment: "task check: failed; %@ = agent name"), c.checkerName)
        case .unfinished:
            return NSLocalizedString("Not checked", comment: "task check: no verdict")
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            switch check.phase {
            case .running: ProgressView().controlSize(.mini)
            case .passed: Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .unfinished: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.text(check))
                    .fontWeight(.medium)
                    .foregroundStyle(detailed ? .primary : .secondary)
                    .lineLimit(1)
                if detailed, let s = check.summary, !s.isEmpty {
                    Text(s).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled)
                }
            }
        }
        .font(.system(size: detailed ? 11.5 : 10.5))
        .help(check.summary ?? "")
    }
}

private struct TestingTaskCard: View {
    let task: CodingTask
    let accentHex: String
    var workspaceName: String = ""
    let onOpen: () -> Void
    var onOpenSession: () -> Void = {}
    var onMarkDone: () -> Void = {}
    /// Retry a landing that needs the user (nil: not offered here).
    var onRetry: (() -> Void)? = nil
    /// Picked for a batch merge (nil: it can't be).
    var isSelected: Bool? = nil
    var onToggleSelect: () -> Void = {}
    /// Answer the question its assignee asked while landing it.
    var onAnswer: (UUID?, String, [DroppedFile]) async -> Bool = { _, _, _ in false }
    var attachmentLimit: Int? = nil
    /// Checks sent it back as often as they may: a size up to try it on.
    var stronger: TaskModels.Choice? = nil
    var onStronger: ((TaskSize) -> Void)? = nil
    /// The card's menu (built by the column).
    var menu: [CardMenuItem] = []
    @State private var hovering = false
    @State private var answering = false

    private var unsent: Int { task.comments.filter { $0.sentAt == nil }.count }
    private var needsYou: Bool { task.landing?.phase == .needsYou }
    /// Its assignee asked while landing: answered here, as on In Progress
    /// (its session may be on another machine, with nothing to type into).
    private var asks: Bool { needsYou && task.pendingQuestion != nil && task.pendingAskID != nil }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                CardHeader(workspaceName: workspaceName, accentHex: accentHex, task: task) {
                    if unsent > 0 {
                        CardStatusPill(text: TaskPlurals.comments(unsent),
                                       tint: .purple, systemImage: "text.bubble.fill")
                            .help(NSLocalizedString("Draft review comments", comment: ""))
                    }
                    if let isSelected, isSelected || hovering {
                        Button(action: onToggleSelect) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14))
                                .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor)
                                                            : AnyShapeStyle(.tertiary))
                        }
                        .buttonStyle(.plain)
                        .help(isSelected ? NSLocalizedString("Deselect", comment: "plan card menu")
                                         : NSLocalizedString("Select for a batch merge", comment: "review card"))
                    }
                }
                Text(task.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if let branch = task.branch, !task.isNoCode {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let pr = task.pullRequestURL, let url = URL(string: pr) {
                    Link(destination: url) {
                        Label(String(format: NSLocalizedString("Pull request #%@", comment: "task card"),
                                     url.lastPathComponent),
                              systemImage: "arrow.triangle.pull")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .help(pr)
                }
                if let summary = task.deliverySummary {
                    VStack(alignment: .leading, spacing: 2) {
                        if let who = task.assignment?.label {
                            Text(String(format: NSLocalizedString("%@ says:", comment: "task card"), who))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.indigo)
                        }
                        Text(plainExcerpt(summary))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                stateLine
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(CardChrome(borderTint: needsYou ? .red : isSelected == true ? .accentColor : .purple))
        .onHover { hovering = $0 }
        .modifier(CardAccessibility(
            label: [task.title, workspaceName.isEmpty ? nil : workspaceName,
                    TaskLandingText.line(for: task) ?? task.check.map(TaskCheckLine.text)
                        ?? (task.isLocating ? CodingTask.locatingText
                            : task.isNoCode ? NSLocalizedString("No code changes", comment: "task card")
                                          : NSLocalizedString("Ready to land", comment: "task card")),
                    unsent > 0 ? TaskPlurals.comments(unsent) : nil,
                    task.lastError].compactMap { $0 }.joined(separator: ", "),
            hint: task.isNoCode ? NSLocalizedString("Read Report", comment: "task card")
                                : NSLocalizedString("Review Changes", comment: "task card"),
            onPress: onOpen,
            menu: asks ? CardMenuItem.prepending([.init(title: NSLocalizedString("Answer…", comment: "task card"),
                                                        action: { answering = true }), .divider], to: menu)
                       : menu))
        .modifier(TaskAnswering(task: task, isPresented: $answering,
                                attachmentLimit: attachmentLimit, onAnswer: onAnswer))
    }

    /// The hover ✓, in the action row next to the card's own control —
    /// an overlay sat on top of the Review pill.
    @ViewBuilder private var quickDone: some View {
        if hovering, task.landing == nil || needsYou {
            QuickDoneButton(action: onMarkDone)
        }
    }

    /// "Review Changes" (or "Read Report") — the card's own action, never
    /// wrapped: the short form when the full one doesn't fit.
    private func reviewPill(short: Bool) -> some View {
        let title = task.isNoCode
            ? (short ? NSLocalizedString("Report", comment: "task card: short Read Report")
                     : NSLocalizedString("Read Report", comment: "task card"))
            : (short ? NSLocalizedString("Review", comment: "task card: short Review Changes")
                     : NSLocalizedString("Review Changes", comment: "task card"))
        return Label(title, systemImage: task.isNoCode ? "doc.text" : "eye")
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.purple))
    }

    @ViewBuilder private var stateLine: some View {
        if let l = task.landing, l.phase != .needsYou {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(TaskLandingText.line(for: task) ?? "")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let line = l.agentLine, !line.isEmpty {
                    Text(line)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(line)
                }
            }
        } else if needsYou {
            VStack(alignment: .leading, spacing: 6) {
                // The reason, two lines on the card, all of it on hover.
                let reason = TaskLandingText.line(for: task) ?? ""
                Text(reason)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.red)
                    // The agent's question: enough of it to answer from.
                    .lineLimit(asks ? 5 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(task.landing?.detail ?? reason)
                HStack(spacing: 6) {
                    if asks {
                        Button {
                            answering = true
                        } label: {
                            Label(NSLocalizedString("Answer…", comment: "task card"),
                                  systemImage: "arrowshape.turn.up.left.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                    } else if let onRetry {
                        Button(NSLocalizedString("Retry", comment: ""), action: onRetry)
                            .controlSize(.small)
                            .help(NSLocalizedString("Land it again with the same choices", comment: "task card"))
                    }
                    Button(NSLocalizedString("Open Session", comment: "task landing"), action: onOpenSession)
                        .controlSize(.small)
                    Spacer(minLength: 0)
                    quickDone
                }
            }
        } else if let err = task.lastError, !task.isLocating {
            // (While the look runs, its "no worktree" error is out of date.)
            HStack(alignment: .top, spacing: 6) {
                CardErrorLine(text: err)
                Spacer(minLength: 0)
                quickDone
            }
        } else {
            // The state on its own row, the actions below it: side by side
            // at the narrowest column they wrapped mid-word.
            VStack(alignment: .leading, spacing: 6) {
                if let check = task.check {
                    TaskCheckLine(check: check)
                } else {
                    Text(task.isLocating ? CodingTask.locatingText
                         : task.isNoCode ? NSLocalizedString("No code changes", comment: "task card")
                                       : NSLocalizedString("Ready to land", comment: "task card"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let stronger, let onStronger {
                    Button(String(format: NSLocalizedString("Try on %@", comment: "task card: send it back to the agent on this model"),
                                  TaskRoute.name(stronger.model))) { onStronger(stronger.size) }
                        .controlSize(.small)
                        .help(NSLocalizedString("Send what the check found back to the agent, on a stronger model.", comment: "task card"))
                }
                if let budget = task.budget { TaskBudgetLine(budget: budget) }
                HStack(spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        reviewPill(short: false)
                        reviewPill(short: true)
                    }
                    Spacer(minLength: 0)
                    quickDone
                }
            }
        }
    }
}

private struct DoneTaskCard: View {
    let task: CodingTask
    let accentHex: String
    var workspaceName: String = ""
    var onOpen: () -> Void = {}
    /// The card's menu (built by the column).
    var menu: [CardMenuItem] = []

    private var outcomeGlyph: (name: String, tint: Color) {
        switch task.effectiveCompletion {
        case .merged?: return ("arrow.triangle.merge", .green)
        case .prOpened?: return ("arrow.triangle.pull", .blue)
        case .markedDone?: return ("checkmark.circle", .green)
        case .closedWithoutMerge?, nil: return ("xmark.circle", .secondary)
        }
    }

    private var closed: Bool {
        if case .closedWithoutMerge? = task.effectiveCompletion { return true }
        return false
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: outcomeGlyph.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(outcomeGlyph.tint)
                    .frame(width: 18)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(closed ? .secondary : .primary)
                        .help(task.title)
                    Text(TaskLandingText.done(task))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if let done = task.completedAt {
                        Text(done.formatted(.relative(presentation: .named)))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    if !workspaceName.isEmpty {
                        WorkspaceChip(name: workspaceName, accentHex: accentHex)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString("Read the agent's full session transcript",
                                comment: "task transcript"))
        .modifier(CardChrome())
        .modifier(CardAccessibility(
            label: [task.title, workspaceName.isEmpty ? nil : workspaceName,
                    TaskLandingText.done(task)].compactMap { $0 }.joined(separator: ", "),
            hint: NSLocalizedString("Read Transcript", comment: "task card menu"),
            onPress: onOpen,
            menu: menu))
    }
}

// MARK: - Backlog editor sheet

/// The task brief editor: a large markdown text editor with a live preview
/// toggle — backlog items are supposed to be written with care, they become
/// the agent's prompt verbatim.
/// The task editor — the board's New / Edit sheet, and the Quick Task
/// panel grown full size (`glass`). Title first, the who / where as chips,
/// a roomy description, ⌘↩ to save.
struct TaskEditorSheet: View {
    @State var task: CodingTask
    let profiles: [Profile]
    /// The agents a workspace can run (its Models settings and sign-ins
    /// included); nil: the workspace's own list.
    var toolSpecs: ((Profile) -> [Profile.ToolSpec])? = nil
    /// Fellow phases of the same plan (any stage), in plan order — the
    /// pool a phase's dependencies are picked from. Empty for plain tasks.
    let siblings: [CodingTask]
    let isNew: Bool
    let onSave: (CodingTask) -> Void
    /// Save the draft and run the planner: ordered phase cards (with
    /// dependencies) land in the Plan column.
    let onPlan: (CodingTask) -> Void
    let onDelete: (UUID) -> Void
    let onCancel: () -> Void
    /// Sessions and rooms the task can be queued for.
    var assignees: TaskAssigneeChoices = TaskAssigneeChoices()
    /// Queues are available (the host runs a dispatcher).
    var canAssign = false
    /// Drawn on Liquid Glass (inside the Quick Task panel) instead of as a
    /// plain sheet.
    var glass = false
    /// The tasks' host can check finished ones (an older remote one can't).
    var offersChecks = true
    /// ... and has budgets.
    var offersBudgets = true
    /// ... and sizes.
    var offersSizes = true
    /// The other sources' models a workspace's tasks can run on.
    var modelGroups: (Profile) -> [TaskModelGroup]? = { $0.taskModelGroups }
    /// Save with attachment changes — the task, files to attach, attachments
    /// to take off, and what to do once they're saved — instead of `onSave`,
    /// when there are any. nil: attaching isn't offered here (the files
    /// already attached are listed).
    var onSaveAttachments: ((CodingTask, [DroppedFile], [UUID], _ then: @escaping @MainActor () -> Void) -> Void)? = nil

    @State private var preview = false
    /// Files picked or dropped, attached on save.
    @State private var pendingFiles: [DroppedFile] = []
    /// Attached files the user took off, removed on save.
    @State private var removedAttachments: Set<UUID> = []
    @State private var attachRefusal: String?
    @State private var dropTargeted = false
    #if !os(macOS)
    @State private var importing = false
    #endif
    @State private var editingFolder = false
    /// The source whose model is being typed in.
    @State private var typingModelOf: TaskModelGroup?
    @State private var typingLeadModelOf: TaskModelGroup?
    @State private var typingLeadTool = Profile.Tool.claude
    @State private var assigneeQuery = ""
    @FocusState private var titleFocused: Bool

    private var selectedProfile: Profile? {
        profiles.first { $0.id == task.profileID }
    }

    private var toolChoices: [Profile.ToolSpec] {
        guard let p = selectedProfile else { return [] }
        return toolSpecs?(p) ?? p.allToolSpecs
    }

    /// A title, or a description to take one from — not every task
    /// deserves one of its own.
    private var canSave: Bool {
        selectedProfile != nil && !Self.titled(task).title.isEmpty
    }

    /// The task as saved: with no title of its own, it's named after its
    /// description, the way a session is named after its first message.
    static func titled(_ task: CodingTask) -> CodingTask {
        var t = task
        if t.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            t.title = AgentSession.title(fromMessage: t.details.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return t
    }

    private func dependencyBinding(_ sibling: CodingTask) -> Binding<Bool> {
        Binding(
            get: { task.dependsOn?.contains(sibling.id) ?? false },
            set: { on in
                var deps = task.dependsOn ?? []
                deps.removeAll { $0 == sibling.id }
                if on { deps.append(sibling.id) }
                // Keep plan order so the card badges read naturally.
                let order = Dictionary(uniqueKeysWithValues:
                    siblings.enumerated().map { ($1.id, $0) })
                deps.sort { (order[$0] ?? .max) < (order[$1] ?? .max) }
                task.dependsOn = deps.isEmpty ? nil : deps
            })
    }

    /// Compact = iPhone portrait → the sheet fills the screen and scrolls.
    @Environment(\.horizontalSizeClass) private var hSize
    private var compact: Bool { hSize == .compact }

    var body: some View {
        Group {
            if compact {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        fields
                        footer
                    }
                    .padding(18)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // The fields fill the room between the header and the
                // buttons, and scroll when they need more of it.
                VStack(alignment: .leading, spacing: 14) {
                    header.padding(.horizontal, 26)
                    GeometryReader { room in
                        ScrollView {
                            FillHeight(height: room.size.height) {
                                fields.padding(.horizontal, 26)
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    footer.padding(.horizontal, 26)
                }
                .padding(.top, 22)
                .padding(.bottom, 18)
                .frame(width: glass ? 760 : 720)
                .frame(minHeight: 520, idealHeight: 600, maxHeight: 680)
            }
        }
        .modifier(EditorChrome(glass: glass))
        .modifier(TypedTaskModel(source: $typingModelOf, size: $task.size, model: $task.model))
        .onAppear { if isNew { titleFocused = true } }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(isNew ? NSLocalizedString("New Task", comment: "task editor")
                        : NSLocalizedString("Edit Task", comment: "task editor"),
                  systemImage: isNew ? "plus.circle.fill" : "pencil.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if !isNew {
                TaskDateLabel(task: task, full: true)
            }
            if task.stage != .backlog {
                Text(task.stage.rawValue.capitalized)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            // No title yet: the one it'll get from the description, greyed.
            TextField(task.title.isEmpty && !Self.titled(task).title.isEmpty
                      ? Self.titled(task).title
                      : NSLocalizedString("What needs doing?", comment: "quick task"),
                      text: $task.title, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 24, weight: .bold))
                .lineLimit(1...3)
                .focused($titleFocused)

            chips

            if let err = task.lastError, !isNew {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(err).fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
            }

            descriptionCard
                .layoutPriority(1)

            if showsAttachments {
                attachmentsCard
            }

            if !isNew, let said = task.mergeReport ?? task.deliverySummary ?? task.assigneeNote,
               !said.isEmpty {
                assigneeCard(said)
            }

            if !siblings.isEmpty {
                dependencyChips
            }
        }
    }

    /// What the agent the task was handed to said: its delivery (or merge),
    /// else its latest progress report.
    private func assigneeCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(String(format: NSLocalizedString("%@ says", comment: "review: the assignee's delivery"),
                         task.assignment?.label ?? NSLocalizedString("The agent", comment: "review")),
                  systemImage: "text.bubble")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.indigo)
            ViewThatFits(in: .vertical) {
                MarkdownBlocks(text: text, compact: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ScrollView {
                    MarkdownBlocks(text: text, compact: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.indigo.opacity(0.06)))
    }

    // MARK: Chips

    private var chips: some View {
        LegendFlow(spacing: 8, lineSpacing: 8) {
            chipList
            optionsList
        }
    }

    /// A session or room decides where and with what the task runs —
    /// its own workspace, agent and folder.
    private var decidedByAssignee: TaskAssignment? {
        guard let a = task.assignment, a.kind != .worktree else { return nil }
        return a
    }

    @ViewBuilder private var chipList: some View {
        if canAssign && task.stage == .backlog {
            assigneeChip
        }
        Group {
            workspaceChip
            agentChip
            folderChip
        }
        .disabled(decidedByAssignee != nil)
        .opacity(decidedByAssignee != nil ? 0.4 : 1)
        .help(decidedByAssignee.map {
            String(format: NSLocalizedString("%@ works in its own workspace and folder, with its own agent", comment: "task editor"), $0.label)
        } ?? "")
        .animation(.easeOut(duration: 0.15), value: decidedByAssignee)
    }

    private func chipLabel(_ icon: String, _ text: String, tint: Color = .secondary,
                           active: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
            Text(text).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).opacity(0.6)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(active ? tint : Color.primary.opacity(0.8))
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(Capsule().fill(active ? tint.opacity(0.14) : Color.primary.opacity(0.06)))
        .overlay(Capsule().strokeBorder(active ? tint.opacity(0.3) : Color.primary.opacity(0.08)))
        .contentShape(Capsule())
    }

    private var assigneeChip: some View {
        Menu {
            Button {
                task.assignment = nil
            } label: { Label(NSLocalizedString("Unassigned — I'll start it", comment: "task editor"), systemImage: "tray") }
            Button {
                task.assignment = .newAgent
            } label: { Label(NSLocalizedString("A new agent (in its own worktree)", comment: "task editor"),
                             systemImage: "arrow.triangle.branch") }
            Button {
                task.assignment = .switchboard
            } label: { Label(NSLocalizedString("The Switchboard — it picks a session", comment: "quick task"),
                             systemImage: "switch.2") }
            if !assignees.sessions.isEmpty {
                Section(NSLocalizedString("Sessions", comment: "assign sheet")) {
                    ForEach(assignees.byName.sessions) { s in
                        Button {
                            task.assignment = TaskAssignment(kind: .session, id: s.id, label: s.label)
                            // Its work happens in its workspace: the card shows that one.
                            if let pid = s.profileID { task.profileID = pid }
                        } label: {
                            Label(s.label + (s.workspace.isEmpty ? "" : "  ·  " + s.workspace),
                                  systemImage: "person.crop.circle")
                        }
                    }
                }
            }
            if !assignees.rooms.isEmpty {
                Section(NSLocalizedString("Rooms", comment: "assign sheet")) {
                    ForEach(assignees.byName.rooms) { r in
                        Button {
                            task.assignment = TaskAssignment(kind: .room, id: r.id, label: "#" + r.name)
                        } label: { Label("#" + r.name, systemImage: "square.grid.2x2") }
                    }
                }
            }
        } label: {
            chipLabel(task.assignment?.systemImage ?? "person.crop.circle.badge.plus",
                      task.assignment.map { String(format: NSLocalizedString("Assigned to %@", comment: "task card"), $0.label) }
                        ?? NSLocalizedString("Unassigned", comment: "task editor"),
                      tint: .indigo, active: task.assignment != nil)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(NSLocalizedString("Who picks it up", comment: "task editor"))
    }

    private var workspaceChip: some View {
        Menu {
            ForEach(profiles) { p in
                Button(p.name) {
                    task.profileID = p.id
                    if !toolChoices.contains(where: { $0.tool == task.tool }), let primary = selectedProfile?.tool {
                        task.tool = primary
                    }
                }
            }
        } label: {
            chipLabel("macwindow", selectedProfile?.name ?? NSLocalizedString("Workspace", comment: ""))
        }
        .accessibilityLabel(String(format: NSLocalizedString("Workspace: %@", comment: "task editor chip"),
                                   selectedProfile?.name ?? ""))
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(NSLocalizedString("Workspace", comment: ""))
    }

    private var agentChip: some View {
        Menu {
            ForEach(toolChoices) { spec in
                Button(spec.tool.displayName) { task.tool = spec.tool }
            }
        } label: {
            chipLabel("cpu", task.tool.displayName)
        }
        .accessibilityLabel(String(format: NSLocalizedString("Agent: %@", comment: "task editor chip"),
                                   task.tool.displayName))
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(NSLocalizedString("Agent", comment: ""))
    }

    private var folderChip: some View {
        Button {
            editingFolder = true
        } label: {
            chipLabel("folder", task.repoPath.isEmpty ? "~" : task.repoPath)
        }
        .accessibilityLabel(String(format: NSLocalizedString("Folder: %@", comment: "task editor chip"),
                                   task.repoPath.isEmpty ? "~" : task.repoPath))
        .buttonStyle(.plain)
        .help(NSLocalizedString("Start the agent in — a folder inside the workspace", comment: "task editor"))
        .popover(isPresented: $editingFolder, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("Start the agent in — a folder inside the workspace", comment: "task editor"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField("", text: $task.repoPath, prompt: Text(verbatim: "~/my-repo"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13, design: .monospaced))
                    .accessibilityLabel(NSLocalizedString("Folder", comment: "task editor"))
                Text(NSLocalizedString("Clone this repository first (optional)", comment: "task editor"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField("", text: Binding(
                    get: { task.cloneURL ?? "" },
                    set: { task.cloneURL = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }),
                          prompt: Text(verbatim: "https://github.com/org/repo.git"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel(NSLocalizedString("Clone this repository first (optional)", comment: "task editor"))
                    .help(NSLocalizedString(
                        "Optional: clone this git repository into the folder above before the first start, using the workspace's git credentials. Skipped when the folder already holds a repository.",
                        comment: "task editor"))
                Toggle(NSLocalizedString("Create folder & git repo if needed", comment: "task editor"),
                       isOn: Binding(get: { task.initRepo ?? false },
                                     set: { task.initRepo = $0 ? true : nil }))
                    .platformCheckboxToggle()
                    .font(.system(size: 11.5))
            }
            .padding(14)
            .frame(width: 380)
        }
    }

    /// A setting of the task as a chip: its menu, and what it's set to.
    /// Tinted when it's the task's own, not the default.
    private func optionChip<Items: View>(_ icon: String, _ name: String, _ value: String, set: Bool, help: String,
                                         @ViewBuilder items: () -> Items) -> some View {
        Menu {
            items()
        } label: {
            chipLabel(icon, "\(name): \(value)", tint: .accentColor, active: set)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    /// The task's own model from another source.
    private var route: TaskRoute? { TaskRoute(task.model) }

    /// Who plans it, and how many agents carry the plan out.
    private var leadChip: some View {
        let models = selectedProfile?.models ?? .appDefault
        let groups = selectedProfile.flatMap(modelGroups) ?? []
        return optionChip("list.bullet.clipboard", NSLocalizedString("Plan with", comment: "task editor chip"),
                          task.lead.map { $0.summary(models) }
                              ?? NSLocalizedString("No one", comment: "task editor chip: no agent plans the task"),
                          set: task.lead != nil,
                          help: NSLocalizedString("A strong agent plans the task and splits it into phases; the task's own agent, a cheaper one, carries them out, several at a time. Each phase comes to Review.", comment: "task editor")) {
            Toggle(NSLocalizedString("No one", comment: "task editor chip: no agent plans the task"),
                   isOn: Binding(get: { task.lead == nil }, set: { _ in task.lead = nil }))
            Section(NSLocalizedString("Planner", comment: "task editor: the agent that plans")) {
                ForEach(toolChoices) { spec in
                    if TaskModels.routed.contains(spec.tool) {
                        Menu(spec.tool.displayName) {
                            TaskModelItems(tool: spec.tool, models: models, groups: groups,
                                           size: leadBinding(spec.tool, \.size), model: leadBinding(spec.tool, \.model),
                                           typing: $typingLeadModelOf, isChosen: task.lead?.tool == spec.tool,
                                           onOther: { typingLeadTool = spec.tool })
                        }
                    } else {
                        Toggle(spec.tool.displayName, isOn: Binding(
                            get: { task.lead?.tool == spec.tool },
                            set: { _ in task.lead = TaskLead(tool: spec.tool, helpers: task.lead?.helpers) }))
                    }
                }
            }
            if task.lead != nil {
                Picker(NSLocalizedString("Agents at once", comment: "task editor: how many carry the plan out"),
                       selection: Binding(get: { task.lead?.atOnce ?? 2 }, set: { task.lead?.helpers = $0 })) {
                    ForEach(TaskLead.choices, id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.menu)
            }
        }
        .modifier(TypedTaskModel(source: $typingLeadModelOf, size: leadBinding(typingLeadTool, \.size),
                                 model: leadBinding(typingLeadTool, \.model)))
    }

    /// A planner's model: setting one makes `tool` the planner.
    private func leadBinding<V>(_ tool: Profile.Tool, _ path: WritableKeyPath<TaskLead, V?>) -> Binding<V?> {
        Binding(get: { task.lead?.tool == tool ? task.lead?[keyPath: path] : nil }, set: {
            if task.lead?.tool != tool { task.lead = TaskLead(tool: tool, helpers: task.lead?.helpers) }
            task.lead?[keyPath: path] = $0
        })
    }

    /// How the task runs, and how it leaves review once approved.
    @ViewBuilder private var optionsList: some View {
        if offersSizes, TaskModels.routed.contains(task.tool) {
            let models = selectedProfile?.models ?? .appDefault
            optionChip("sparkles", NSLocalizedString("Model", comment: "task editor chip"),
                       TaskModelItems.value(task.size, task.model, tool: task.tool, models: models),
                       set: route != nil || task.size != nil,
                       help: NSLocalizedString("The model this task's agent runs on. The workspace's other agents keep theirs. A task under way changes model the next time it's given something to do.", comment: "task editor")) {
                TaskModelItems(tool: task.tool, models: models, groups: selectedProfile.flatMap(modelGroups) ?? [],
                               size: $task.size, model: $task.model, typing: $typingModelOf)
            }
        }
        if offersSizes, decidedByAssignee == nil, task.parentTaskID == nil, task.stage == .backlog,
           selectedProfile.flatMap(modelGroups) != nil {
            leadChip
        }
        if offersBudgets {
            optionChip("dollarsign.circle", NSLocalizedString("Budget", comment: "task budget preference"),
                       task.budget.map { ModelSpend.dollarText($0.dollars) }
                        ?? NSLocalizedString("No limit", comment: "task budget preference"),
                       set: task.budget != nil,
                       help: NSLocalizedString("When the task has used this much, its agent stops and the card asks you. Counted at the models' list prices, also on a subscription.", comment: "task budget preference")) {
                Picker(NSLocalizedString("Budget", comment: "task budget preference"), selection: Binding(
                    get: { task.budget?.dollars },
                    set: { d in
                        guard let d else { task.budget = nil; return }
                        if task.budget == nil { task.budget = TaskBudget(dollars: d) } else { task.budget?.dollars = d }
                    })) {
                    Text(NSLocalizedString("No limit", comment: "task budget preference")).tag(Double?.none)
                    ForEach(budgetChoices, id: \.self) { Text(ModelSpend.dollarText($0)).tag(Double?.some($0)) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        if offersChecks {
            let preset = TaskChecking.label(selectedProfile?.taskCheck ?? TaskChecking.appDefault)
            optionChip("checkmark.shield", NSLocalizedString("Check", comment: "task editor chip: check the finished task"),
                       task.checkWork.map(TaskChecking.label) ?? preset,
                       set: task.checkWork != nil, help: TaskChecking.explanation) {
                Picker(NSLocalizedString("Check finished tasks", comment: "task check preference"), selection: $task.checkWork) {
                    Text(String(format: NSLocalizedString("Workspace default (%@)", comment: "task editor"), preset))
                        .tag(Bool?.none)
                    Text(TaskChecking.label(true)).tag(Bool?.some(true))
                    Text(TaskChecking.label(false)).tag(Bool?.some(false))
                }
                .pickerStyle(.inline)
            }
        }
        let finish = selectedProfile?.taskFinish ?? TaskFinish.appDefault
        optionChip("arrow.triangle.merge", NSLocalizedString("Once approved", comment: "task editor chip: what happens then"),
                   (task.finish ?? finish).label, set: task.finish != nil,
                   help: NSLocalizedString("What happens when you approve the task in Review: merged into the branch it came from, or opened as a pull request.", comment: "task editor")) {
            Picker(NSLocalizedString("When a task is approved", comment: "task finish preference"), selection: Binding(
                get: { task.finish },
                set: { task.finish = $0 })) {
                Text(String(format: NSLocalizedString("Workspace default (%@)", comment: "task editor"), finish.label))
                    .tag(TaskFinish?.none)
                ForEach(TaskFinish.allCases, id: \.self) { f in
                    Text(f.label).tag(TaskFinish?.some(f))
                }
            }
            .pickerStyle(.inline)
        }
        // The start error points at it.
        if decidedByAssignee == nil {
            Toggle(NSLocalizedString("Create folder & git repo if needed", comment: "task editor"),
                   isOn: Binding(get: { task.initRepo ?? false },
                                 set: { task.initRepo = $0 ? true : nil }))
                .platformCheckboxToggle()
                .font(.system(size: 11.5))
                .fixedSize()
                .help(NSLocalizedString("Make the folder and an empty git repository when they don't exist yet — tasks run on their own branch.", comment: "task editor"))
        }
    }

    /// The presets, and the task's own limit when it's another.
    private var budgetChoices: [Double] {
        let own = task.budget.map { [$0.dollars] } ?? []
        return Set(TaskBudget.presets + own).sorted()
    }

    // MARK: Description

    private var descriptionCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(NSLocalizedString("Description", comment: "task editor"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $preview) {
                    Text(NSLocalizedString("Write", comment: "editor mode")).tag(false)
                    Text(NSLocalizedString("Preview", comment: "editor mode")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            Group {
                if preview {
                    ScrollView {
                        MarkdownBlocks(text: task.details)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                } else {
                    ZStack(alignment: .topLeading) {
                        if task.details.isEmpty {
                            Text(NSLocalizedString("Describe the task — what's wrong, where, what done looks like. Markdown welcome.",
                                                   comment: "task editor"))
                                .font(.system(size: 13.5))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 14)
                                .padding(.top, 8)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $task.details)
                            .font(.system(size: 13.5))
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 2)
                    }
                }
            }
            .frame(minHeight: compact ? 220 : 180, maxHeight: compact ? nil : .infinity)
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.primary.opacity(glass ? 0.05 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08)))
    }

    // MARK: Attachments

    /// Attaching is offered, and the task hasn't started.
    private var canAttach: Bool { onSaveAttachments != nil && task.attachmentsEditable }

    private var keptAttachments: [TaskAttachment] {
        (task.attachments ?? []).filter { !removedAttachments.contains($0.id) }
    }

    private var showsAttachments: Bool {
        canAttach || !(task.attachments ?? []).isEmpty
    }

    private var hasAttachmentChanges: Bool {
        !pendingFiles.isEmpty || !removedAttachments.isEmpty
    }

    /// Save, with the attachment changes when there are any.
    private func commit(_ t: CodingTask) {
        if hasAttachmentChanges, let save = onSaveAttachments {
            save(t, pendingFiles, Array(removedAttachments)) {}
        } else {
            onSave(t)
        }
    }

    private var attachmentsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(NSLocalizedString("Attached Files", comment: "task editor: attachments section"),
                      systemImage: "paperclip")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if canAttach {
                    Button {
                        pickFiles()
                    } label: {
                        Label(NSLocalizedString("Attach Files…", comment: "task editor: attachments button"),
                              systemImage: "plus")
                    }
                    .controlSize(.small)
                    .help(NSLocalizedString("Files copied into the workspace when the task starts — the agent is told where they are.",
                                            comment: "task editor: attachments button tooltip"))
                }
            }
            if keptAttachments.isEmpty && pendingFiles.isEmpty {
                Text(canAttach
                     ? NSLocalizedString("Drop files here to attach them.", comment: "task editor: attachments, none yet")
                     : NSLocalizedString("No files attached.", comment: "task editor: attachments, none"))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            ForEach(keptAttachments) { a in
                attachmentRow(name: a.name, size: a.size, isImage: a.isImage) {
                    removedAttachments.insert(a.id)
                }
            }
            ForEach(Array(pendingFiles.enumerated()), id: \.offset) { i, f in
                attachmentRow(name: f.name, size: f.data.count, isImage: f.isImage) {
                    pendingFiles.remove(at: i)
                }
            }
            if let attachRefusal {
                Text(attachRefusal)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(dropTargeted ? 0.08 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(dropTargeted ? Color.accentColor : Color.primary.opacity(0.08)))
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
            guard canAttach else { return false }
            Task { @MainActor in add(await DroppedFile.load(providers)) }
            return true
        }
        #if !os(macOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            add(Self.attachmentFiles(urls.map { u -> (URL, Data?) in
                let scoped = u.startAccessingSecurityScopedResource()
                defer { if scoped { u.stopAccessingSecurityScopedResource() } }
                return (u, Self.mappedCopy(of: u))
            }))
        }
        #endif
    }

    /// A picked file's bytes without holding them in RAM (up to 512 MB on
    /// a phone): copied while its security scope is open, the copy mapped,
    /// then unlinked -- the mapping keeps it readable until it's dropped,
    /// and nothing is left behind. Read whole only if mapping fails.
    nonisolated static func mappedCopy(of url: URL) -> Data? {
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("attach-\(UUID().uuidString)")
        guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else {
            return try? Data(contentsOf: url)
        }
        defer { try? FileManager.default.removeItem(at: copy) }
        return (try? Data(contentsOf: copy, options: .alwaysMapped)) ?? (try? Data(contentsOf: copy))
    }

    private func attachmentRow(name: String, size: Int, isImage: Bool,
                               onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isImage ? "photo" : "doc")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
            Spacer(minLength: 4)
            if canAttach {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Remove Attachment", comment: "task editor: attachments"))
                .accessibilityLabel(String(format: NSLocalizedString("Remove %@", comment: "task editor: remove an attached file"), name))
            }
        }
    }

    private func pickFiles() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = NSLocalizedString("Attach", comment: "task editor: open panel button")
        guard panel.runModal() == .OK else { return }
        add(Self.attachmentFiles(panel.urls.map { ($0, try? Data(contentsOf: $0, options: .mappedIfSafe)) }))
        #else
        importing = true
        #endif
    }

    /// Picked files as attachments: folders, unreadable files and files past
    /// `TaskAttachment.maxBytes` are left out (named in `refused`).
    static func attachmentFiles(_ picked: [(URL, Data?)]) -> (files: [DroppedFile], refused: [String]) {
        var files: [DroppedFile] = []
        var refused: [String] = []
        for (url, data) in picked {
            guard let data, data.count <= TaskAttachment.maxBytes else {
                refused.append(url.lastPathComponent)
                continue
            }
            let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
            files.append(DroppedFile(name: url.lastPathComponent, data: data, isImage: isImage))
        }
        return (files, refused)
    }

    private func add(_ picked: (files: [DroppedFile], refused: [String])) {
        var refusals: [String] = []
        if !picked.refused.isEmpty {
            refusals.append(String(format: NSLocalizedString("Not attached (a folder, unreadable, or over %@): %@",
                                                             comment: "task editor: attachments refused; size, then names"),
                                   ByteCountFormatter.string(fromByteCount: Int64(TaskAttachment.maxBytes), countStyle: .file),
                                   picked.refused.joined(separator: ", ")))
        }
        // A dropped folder carries no bytes: not an attachment.
        let files = picked.files.filter { $0.folder == nil && !$0.packedFolder }
        let room = max(0, TaskAttachment.maxCount - keptAttachments.count - pendingFiles.count)
        if files.count > room { refusals.append(TaskAttachmentError.tooMany.message) }
        pendingFiles += files.prefix(room)
        attachRefusal = refusals.isEmpty ? nil : refusals.joined(separator: "\n")
    }

    private func add(_ dropped: [DroppedFile]) {
        // A task keeps its files' bytes: a big one is read (mapped) here.
        var files: [DroppedFile] = [], refused: [String] = []
        for f in dropped {
            if f.folder == nil, !f.packedFolder, let whole = f.inlined(upTo: TaskAttachment.maxBytes) { files.append(whole) }
            else { refused.append(f.name) }
        }
        add((files, refused))
    }

    // MARK: Dependencies

    private var dependencyChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NSLocalizedString("Depends on — phases that must finish first", comment: "task editor"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(siblings) { sib in
                        let on = dependencyBinding(sib).wrappedValue
                        Button {
                            dependencyBinding(sib).wrappedValue.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: sib.stage == .done ? "checkmark.circle.fill"
                                      : on ? "lock.fill" : "circle")
                                Text(sib.title).lineLimit(1)
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(on ? Color.orange : sib.stage == .done ? .green : .secondary)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(Capsule().fill((on ? Color.orange : Color.primary).opacity(on ? 0.13 : 0.05)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if !isNew {
                Button(role: .destructive) {
                    onDelete(task.id)
                } label: {
                    Image(systemName: "trash")
                }
                .help(NSLocalizedString("Remove Task", comment: "task card"))
            }
            Text(task.assignment.map { a -> String in
                a.kind == .worktree
                    ? NSLocalizedString("A new agent picks it up from the queue and takes it to Review.", comment: "task editor")
                    : String(format: NSLocalizedString("%@ picks it up on its own and takes it to Review.", comment: "task editor"), a.label)
            } ?? NSLocalizedString("Start it from the board, or Plan First to split it into phases.", comment: "task editor"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if task.stage == .backlog && task.assignment == nil {
                Button {
                    // Files attached in this editor are saved with the draft
                    // first; the planner runs once they are.
                    let draft = Self.titled(task)
                    if hasAttachmentChanges, let save = onSaveAttachments {
                        let plan = onPlan
                        save(draft, pendingFiles, Array(removedAttachments)) { plan(draft) }
                    } else {
                        onPlan(draft)
                    }
                } label: {
                    Label(NSLocalizedString("Plan First", comment: "task editor"), systemImage: "list.number")
                }
                .disabled(!canSave)
                .help(NSLocalizedString(
                    "Saves, then opens a visible planning session: the agent explores the repo (ask it things — it can see you) and files ordered phases with dependencies into the Plan column.",
                    comment: "task editor"))
            }
            Button(NSLocalizedString("Cancel", comment: ""), action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button {
                commit(Self.titled(task))
            } label: {
                Text(isNew ? NSLocalizedString("Add Task", comment: "task editor")
                           : NSLocalizedString("Save", comment: ""))
                    .padding(.horizontal, 6)
            }
            .modifier(ProminentGlassButton())
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSave)
            .help("⌘↩")
        }
        .controlSize(.large)
    }
}

/// The editor's backdrop: Liquid Glass in the Quick Task panel, the board's
/// soft wash as a sheet.
private struct EditorChrome: ViewModifier {
    let glass: Bool
    func body(content: Content) -> some View {
        if glass {
            content.modifier(BoardPanel(cornerRadius: 12))
        } else {
            content.background(Color.platformWindowBackground)
        }
    }
}


/// When a task was created, and last changed: a compact relative date on
/// cards ("Updated 5 min ago"), both dates in the tooltip; written out in
/// the task's details (`full`).
struct TaskDateLabel: View {
    let task: CodingTask
    var full = false

    private var modified: Date? {
        task.updatedAt.flatMap { $0.timeIntervalSince(task.createdAt) > 1 ? $0 : nil }
    }

    var body: some View {
        Text(text)
            .font(.system(size: full ? 11 : 10))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize()
            .help(tooltip)
    }

    private var text: String {
        if full {
            let created = String(format: NSLocalizedString("Created %@", comment: "task date"),
                                 task.createdAt.formatted(date: .abbreviated, time: .shortened))
            guard let m = modified else { return created }
            return created + "  ·  " + String(format: NSLocalizedString("Modified %@", comment: "task date"),
                                              m.formatted(date: .abbreviated, time: .shortened))
        }
        let rel = { (d: Date) in d.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)) }
        if let m = modified {
            return String(format: NSLocalizedString("Updated %@", comment: "task date"), rel(m))
        }
        return String(format: NSLocalizedString("Created %@", comment: "task date"), rel(task.createdAt))
    }

    private var tooltip: String {
        var lines = [String(format: NSLocalizedString("Created %@", comment: "task date"),
                            task.createdAt.formatted(date: .long, time: .shortened))]
        if let m = modified {
            lines.append(String(format: NSLocalizedString("Modified %@", comment: "task date"),
                                m.formatted(date: .long, time: .shortened)))
        }
        return lines.joined(separator: "\n")
    }
}

/// What a new task starts from: the workspace the last one was written for,
/// and the folder last used in that workspace ("~" is rarely a repository).
enum TaskDraftDefaults {
    private static let workspaceKey = "codingTasks.lastWorkspace"
    private static let foldersKey = "codingTasks.lastFolders"

    static var lastWorkspace: UUID? {
        UserDefaults.standard.string(forKey: workspaceKey).flatMap(UUID.init(uuidString:))
    }

    static func lastFolder(for workspace: UUID) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: foldersKey) as? [String: String]
        return map?[workspace.uuidString]
    }

    static func remember(_ t: CodingTask) {
        UserDefaults.standard.set(t.profileID.uuidString, forKey: workspaceKey)
        let folder = t.repoPath.trimmingCharacters(in: .whitespaces)
        guard !folder.isEmpty, folder != "~" else { return }
        var map = (UserDefaults.standard.dictionary(forKey: foldersKey) as? [String: String]) ?? [:]
        map[t.profileID.uuidString] = folder
        UserDefaults.standard.set(map, forKey: foldersKey)
    }
}

#if os(macOS)
/// `__shot-ui task-cards`: a budget at each stage, and a check at each.
enum TaskCardsPreview {
    @MainActor static func view() -> (AnyView, NSSize) {
        func task(_ title: String, dollars: Double? = nil, output: Int = 0, model: String = "claude-opus-5-6",
                  stopped: Bool = false, uncounted: Bool? = nil, check: TaskCheck.Phase? = nil) -> CodingTask {
            var t = CodingTask(title: title, profileID: UUID())
            t.stage = check == nil ? .inProgress : .testing
            t.startedAt = Date().addingTimeInterval(-1500)
            if let dollars {
                var b = TaskBudget(dollars: dollars)
                b.spend = ModelSpend(.init(output: output), model: model)
                b.uncounted = uncounted
                if stopped { b.stoppedAt = Date() }
                t.budget = b
            }
            if let check {
                t.check = TaskCheck(phase: check, runID: UUID(), checker: "codex", startedAt: Date(), sentBack: 0)
            }
            return t
        }
        func running(_ t: CodingTask, _ s: SessionBucket = .working) -> InProgressTaskCard {
            InProgressTaskCard(task: t, accentHex: "#3B82F6", workspaceName: "web", status: s, onOpen: {},
                               onRaiseBudget: { _, _ in }, cheaper: .init(size: .medium, model: "sonnet"),
                               freeModels: [TaskRoute(place: TaskRoute.server, model: "qwen3-coder:30b")!], onStop: {})
        }
        func review(_ t: CodingTask) -> TestingTaskCard {
            TestingTaskCard(task: t, accentHex: "#3B82F6", workspaceName: "web", onOpen: {},
                            stronger: t.check?.phase == .failed ? .init(size: .large, model: "opus") : nil,
                            onStronger: { _ in })
        }
        let v = HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 10) {
                running(task("Add CSV export to the reports page", dollars: 5, output: 62_000))
                running(task("Move the job queue to the new scheduler", dollars: 5, output: 216_000))
                running(task("Rewrite the onboarding e-mails", dollars: 5, output: 253_000, stopped: true), .idle)
            }.frame(width: 260)
            VStack(spacing: 10) {
                running(task("Translate the help pages", dollars: 2, output: 480_000, model: "kimi-k3"))
                running(task("Tidy the release scripts", dollars: 2, uncounted: true))
                review(task("Fix the login redirect", dollars: 5, output: 90_000, check: .passed))
                review(task("Cache the search results", check: .running))
                review(task("Speed up the nightly import", check: .failed))
            }.frame(width: 260)
        }
        .padding(18)
        return (AnyView(v), NSSize(width: 580, height: 800))
    }
}
#endif
