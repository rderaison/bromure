#if os(macOS)
import AppKit
#endif
import SwiftUI

// `bromure-ac __shot-ui inbox[-question|-approval|-turn|-consent|-zero]`:
// the decisions inbox over a fixture — sessions in every state, a board
// task's question, a supply-chain consent — no machine, no agent.

@MainActor
final class InboxPreviewHost: DecisionInboxHost {
    var sessions: [AgentSession] = []
    var buckets: [UUID: SessionBucket] = [:]
    var transcripts: [UUID: [TranscriptItem]] = [:]
    var screens: [UUID: String] = [:]
    var tasks: [CodingTask] = []
    var consents: [DecisionConsent] = []
    var names: [UUID: String] = [:]
    var replies: [UUID: String] = [:]

    var inboxSessions: [AgentSession] { sessions }
    func inboxBucket(_ s: AgentSession) -> SessionBucket { buckets[s.id] ?? .idle }
    func inboxWorkspaceName(_ profileID: UUID) -> String { names[profileID] ?? "" }
    var inboxTasks: [CodingTask] { tasks }
    var inboxConsents: [DecisionConsent] { consents }
    func inboxLastReply(_ id: UUID) -> String? { replies[id] }
    func inboxTranscript(_ s: AgentSession) async -> [TranscriptItem] { transcripts[s.id] ?? [] }
    func inboxScreen(_ s: AgentSession) async -> String? { screens[s.id] }
    func inboxSend(_ s: AgentSession, _ text: String) async throws {}
    func inboxPressKeys(_ s: AgentSession, _ keys: [String]) async throws {}
    func inboxAnswerQuestions(_ s: AgentSession, _ keys: [String]) async throws {}
    func inboxMarkRead(_ id: UUID) {}
    func inboxAnswerTask(_ taskID: UUID, askID: UUID?, text: String) async -> Bool { true }
    func inboxAnswerConsent(_ id: UUID, choice: Int) -> Bool { true }
    func inboxOpenChat(_ sessionID: UUID) {}
    func inboxOpenTask(_ taskID: UUID) {}
}

@MainActor
enum DecisionInboxPreview {
    /// Kept alive for the shot's life (the model holds its host weakly).
    static var host: InboxPreviewHost?

    /// The fixture's inbox, on `which` shot's message (the iOS app's demo
    /// shows it too).
    static func model(_ which: String) -> DecisionInboxModel {
        let (host, ids) = which.hasPrefix("inbox-group") ? (crowd(), IDs()) : fixture(empty: which == "inbox-zero")
        Self.host = host
        let model = DecisionInboxModel(host: host, defaults: UserDefaults(suiteName: "inbox-preview-\(UUID().uuidString)")!)
        model.refresh()
        switch which {
        case "inbox-question": model.open("s:" + ids.question.uuidString)
        case "inbox-approval": model.open("s:" + ids.approval.uuidString)
        case "inbox-turn": model.open("s:" + ids.turn.uuidString)
        case "inbox-rich": model.open("s:" + ids.rich.uuidString)
        case "inbox-consent": model.open("c:" + ids.consent.uuidString)
        default: break
        }
        if which.hasPrefix("inbox-group") {
            Task {
                for id in model.needsYou.map(\.id) { await model.load(id) }
                let groups = model.rows.compactMap { row -> DecisionGroup? in if case .group(let g) = row { return g }; return nil }
                switch which {
                case "inbox-group-approvals": model.expanded = Set(groups.filter { $0.kind == .approval }.map(\.id))
                case "inbox-group-goahead": model.expanded = Set(groups.filter { $0.kind == .goAhead }.map(\.id))
                case "inbox-group-reply":
                    if let g = groups.first(where: { $0.kind == .goAhead }) {
                        model.expanded = [g.id]
                        model.groupReply = (g.id, "Yes, but squash your commits first.")
                    }
                case "inbox-group-undo":
                    model.undoWindow = 600
                    if let g = groups.first(where: { $0.kind == .approval }), let a = g.actions.first { model.answer(group: g, a) }
                default: break
                }
            }
            return model
        }
        // Prefetch the questions' text for the list.
        Task { for id in model.needsYou.map(\.id) { await model.load(id) } }
        return model
    }

    #if os(macOS)
    static func view(_ which: String) -> (AnyView, NSSize) {
        let model = model(which)
        let list = SessionListModel()
        list.inboxSelected = true
        let view = AnyView(HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 12, weight: .bold))
                    Text("New session").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("⌘N").font(.system(size: 11)).opacity(0.7)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor))
                InboxNavSection(inbox: model, list: list, onShow: { _ in })
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.top, 44)
            .frame(width: 250)
            .background(Color.acSidebar)
            Rectangle().fill(Color.acHairline).frame(width: 1)
            DecisionInboxView(model: model)
        })
        return (view, NSSize(width: 1320, height: 820))
    }
    #endif

    struct IDs { var question = UUID(), approval = UUID(), turn = UUID(), consent = UUID(), rich = UUID() }

    /// Many agents, few decisions.
    static func crowd() -> InboxPreviewHost {
        let h = InboxPreviewHost()
        let api = UUID(), web = UUID(), infra = UUID()
        h.names = [api: "api", web: "web", infra: "infra"]
        let now = Date()
        func add(_ title: String, _ tool: Profile.Tool, _ ws: UUID, _ bucket: SessionBucket, ago: TimeInterval,
                 says: String? = nil, runs: String? = nil, change: (inout AgentSession) -> Void = { _ in }) {
            var s = AgentSession(profileID: ws, tool: tool, title: title)
            s.activeAt = now.addingTimeInterval(-ago)
            s.replies = 3; s.readReplies = 2
            change(&s)
            h.sessions.append(s); h.buckets[s.id] = bucket
            if let says {
                h.transcripts[s.id] = [
                    TranscriptItem(id: 0, kind: .userText("Go."), timestamp: now.addingTimeInterval(-ago - 600)),
                    TranscriptItem(id: 1, kind: .assistantText(says), timestamp: now.addingTimeInterval(-ago))]
                h.replies[s.id] = says
            }
            if let runs {
                h.screens[s.id] = """
                ╭──────────────────────────────────────────────────────────────────────╮
                │ Bash command                                                         │
                │                                                                      │
                │   \(runs.padding(toLength: 67, withPad: " ", startingAt: 0))│
                │                                                                      │
                │ Do you want to proceed?                                              │
                │ ❯ 1. Yes                                                             │
                │   2. No, and tell Claude what to do differently (esc)                │
                ╰──────────────────────────────────────────────────────────────────────╯
                """
            }
        }
        add("Index the audit log by tenant", .codex, infra, .working, ago: 40)
        add("Port the billing cron to Temporal", .claude, api, .working, ago: 300)
        add("Payment webhook retries", .claude, api, .needsYou, ago: 70, runs: "npm test -- webhooks")
        add("Rate limits per tenant", .claude, api, .needsYou, ago: 160, runs: "npm test -- rate-limit")
        add("Split the users table", .claude, infra, .needsYou, ago: 260, runs: "make test-migrations")
        add("Nightly e2e suite", .codex, web, .needsYou, ago: 420) { $0.providerError = "quota" }
        add("Bundle size report", .codex, web, .needsYou, ago: 900) { $0.providerError = "quota" }
        add("Landing page hero copy", .kimi, web, .idle, ago: 300,
            says: "The hero is rewritten and pushed to `feat/hero-copy`. Want me to open the pull request?")
        add("Dark mode for settings", .claude, web, .idle, ago: 500,
            says: "Dark mode works in every settings pane, and the tests pass. Shall I open the pull request?")
        add("Cache the price list", .grok, api, .idle, ago: 800,
            says: "The cache cuts p95 from 420 ms to 38 ms. Should I merge it into main?")
        add("Retry flaky uploads", .omp, web, .idle, ago: 1300,
            says: "Uploads now resume where they stopped. Do you want me to add a test for it?")
        add("Refresh the API reference", .hermes, web, .idle, ago: 1500, says: "The reference is regenerated; 14 endpoints gained examples.")
        add("Update the changelog", .claude, api, .idle, ago: 2400, says: "The changelog covers every pull request since 5.6.")
        add("Remove dead feature flags", .codex, api, .idle, ago: 3000, says: "Eleven flags are gone, along with 640 lines.")
        return h
    }

    static func fixture(empty: Bool) -> (InboxPreviewHost, IDs) {
        let h = InboxPreviewHost()
        var ids = IDs()
        let api = UUID(), web = UUID(), infra = UUID()
        h.names = [api: "api", web: "web", infra: "infra"]
        let now = Date()
        func session(_ title: String, _ tool: Profile.Tool, _ ws: UUID, _ bucket: SessionBucket,
                     ago: TimeInterval, unread: Bool = false, id: UUID = UUID()) -> AgentSession {
            var s = AgentSession(profileID: ws, tool: tool, title: title)
            s.id = id
            s.activeAt = now.addingTimeInterval(-ago)
            s.replies = unread ? 3 : 2
            s.readReplies = 2
            h.buckets[s.id] = bucket
            h.sessions.append(s)
            return s
        }
        func say(_ text: String, ago: TimeInterval) -> TranscriptItem {
            TranscriptItem(id: 0, kind: .assistantText(text), timestamp: now.addingTimeInterval(-ago))
        }
        func user(_ text: String, ago: TimeInterval) -> TranscriptItem {
            TranscriptItem(id: 0, kind: .userText(text), timestamp: now.addingTimeInterval(-ago))
        }
        // Always some work going on.
        _ = session("Index the audit log by tenant", .codex, infra, .working, ago: 40)
        _ = session("Port the billing cron to Temporal", .claude, api, .working, ago: 300)
        _ = session("Fix flaky checkout e2e", .omp, web, .working, ago: 900)
        h.replies = [:]
        let docs = session("Refresh the API reference", .hermes, web, .idle, ago: 7200)
        h.replies[docs.id] = "The reference is regenerated from the OpenAPI spec; 14 endpoints gained examples."
        guard !empty else { return (h, ids) }

        let q = session("Payment webhook retries", .claude, api, .needsYou, ago: 120, unread: true)
        h.sessions[h.sessions.count - 1].nickname = "payments"
        ids.question = q.id
        h.transcripts[q.id] = [
            user("The Stripe webhook drops events when our DB is slow. Make it resilient.", ago: 1800),
            say("I'll wrap the handler in an idempotent retry and move the work off the request path.", ago: 1700),
            user("Sounds good — keep it simple, no new infra.", ago: 1600),
            say("Done: events are written to an outbox table first, then processed by a worker with exponential backoff. Duplicate deliveries are dropped by event id.\n\nOne decision before I wire the worker: **how long should we keep retrying a failing event?**", ago: 130),
            TranscriptItem(id: 0, kind: .question(TranscriptQuestion(
                question: "How long should a failing webhook event keep retrying?",
                header: "Retry window", multiSelect: false,
                options: [
                    .init(label: "1 hour", description: "Fast feedback; a longer outage loses events to the dead-letter table."),
                    .init(label: "24 hours (Recommended)", description: "Matches Stripe's own redelivery window."),
                    .init(label: "72 hours", description: "Survives a long weekend outage; more stale work on recovery."),
                ])), timestamp: now.addingTimeInterval(-120)),
        ]

        let a = session("Migrate users to the new schema", .claude, infra, .needsYou, ago: 300, unread: true)
        ids.approval = a.id
        h.sessions[h.sessions.count - 1].awaitingAnswer = true
        h.transcripts[a.id] = [
            user("Ship the users schema migration to staging.", ago: 2400),
            say("Migration 0042 is written and passes locally. I need to run it against staging.", ago: 320),
        ]
        h.screens[a.id] = """
        ╭──────────────────────────────────────────────────────────────────────╮
        │ Bash command                                                         │
        │                                                                      │
        │   psql "$STAGING_DATABASE_URL" -f migrations/0042_users_split.sql    │
        │   Apply migration 0042 to staging                                    │
        │                                                                      │
        │ Do you want to proceed?                                              │
        │ ❯ 1. Yes                                                             │
        │   2. Yes, and don't ask again for psql commands in /home/ubuntu/api  │
        │   3. No, and tell Claude what to do differently (esc)                │
        ╰──────────────────────────────────────────────────────────────────────╯
        """

        let t = session("Landing page hero copy", .kimi, web, .idle, ago: 600, unread: true)
        ids.turn = t.id
        h.transcripts[t.id] = [
            user("Rewrite the hero section: shorter, and lead with the security story.", ago: 3000),
            say("""
            I rewrote the hero and pushed it to `feat/hero-copy`.

            - **Headline:** "Every agent in its own sandbox."
            - **Subhead:** cut from 41 to 18 words; leads with isolation, then speed.
            - **CTA:** "Start free" stays, the secondary link now goes to the security page.

            Preview is live at the branch URL. Want me to open the pull request?
            """, ago: 600),
        ]
        h.replies[t.id] = "I rewrote the hero and pushed it to feat/hero-copy."

        let r = session("Speed up the slow endpoints", .claude, api, .idle, ago: 700, unread: true)
        ids.rich = r.id
        h.transcripts[r.id] = [
            user("Find out why the API is slow and fix the worst of it.", ago: 3200),
            TranscriptItem(id: 0, kind: .toolUse(name: "mcp__display__show_chart", summary: "", detail: #"""
            {"title":"p95 latency","spec":{"data":{"values":[{"e":"/orders","w":"Before","ms":840},{"e":"/orders","w":"After","ms":95},{"e":"/invoices","w":"Before","ms":610},{"e":"/invoices","w":"After","ms":120},{"e":"/search","w":"Before","ms":1200},{"e":"/search","w":"After","ms":1150}]},"mark":"bar","height":180,"encoding":{"x":{"field":"e","type":"nominal","title":null,"axis":{"labelAngle":0}},"xOffset":{"field":"w","sort":["Before","After"]},"y":{"field":"ms","type":"quantitative","title":"ms"},"color":{"field":"w","type":"nominal","sort":["Before","After"],"title":null}}}}
            """#), timestamp: now.addingTimeInterval(-710)),
            say("""
            I profiled the three slow endpoints and shipped the index.

            | Endpoint | Before | After |
            | :-- | --: | --: |
            | `/orders` | 840 ms | **95 ms** |
            | `/invoices` | 610 ms | **120 ms** |
            | `/search` | 1,200 ms | 1,150 ms |

            `/search` barely moved, because it never reaches the index:

            ```mermaid
            flowchart LR
              A[Request] --> B{Has filters?}
              B -- yes --> C[(Index)]
              B -- no --> D[Full scan]
            ```

            Want me to rewrite the unfiltered search next?
            """, ago: 700),
        ]
        h.replies[r.id] = "I profiled the three slow endpoints and shipped the index."

        let f = session("Nightly e2e suite", .codex, web, .needsYou, ago: 1500)
        h.sessions[h.sessions.count - 1].providerError = "quota"

        var task = CodingTask(profileID: api, stage: .inProgress, branchSlug: "dark-mode")
        task.title = "Dark mode for settings"
        task.pendingQuestion = "Should the theme follow the OS by default, or start in light mode and let users opt in?"
        task.pendingAskID = UUID()
        task.updatedAt = now.addingTimeInterval(-900)
        h.tasks = [task]

        let cid = UUID()
        ids.consent = cid
        h.consents = [DecisionConsent(
            id: cid, profileID: web,
            title: "Install left-pad 9.0.1?",
            message: "An agent in “web” wants to install left-pad 9.0.1, published 3 hours ago. Bromure holds packages younger than 12 hours: they haven't had time to be checked for malware.",
            choices: ["Allow once", "Don't allow"], denyIndex: 1,
            deadline: now.addingTimeInterval(95), askedAt: now.addingTimeInterval(-25))]
        _ = f
        return (h, ids)
    }
}
