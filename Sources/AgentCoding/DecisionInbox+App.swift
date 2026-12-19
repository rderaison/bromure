import AppKit
import Foundation

// The app as the decisions inbox's source: every session it knows (its own
// and its attached machines'), the board's tasks, the consent panels — and
// the Switchboard's view-free ways to answer a session.
extension ACAppDelegate: DecisionInboxHost {
    var inboxSessions: [AgentSession] { allSessionRecords }

    func inboxBucket(_ s: AgentSession) -> SessionBucket {
        guard let model = unifiedWindow?.listModel else { return .asleep }
        return SessionHome.bucket(for: s, in: model)
    }

    func inboxWorkspaceName(_ profileID: UUID) -> String {
        switchboardEngine.workspaceName(profileID)
    }

    var inboxTasks: [CodingTask] { codingTaskStore.tasks }

    var inboxConsents: [DecisionConsent] {
        ConsentPanelPresenter.shared.openQuestions.map {
            DecisionConsent(id: $0.id, profileID: $0.profileID, title: $0.title, message: $0.message,
                            choices: $0.choices, denyIndex: $0.denyIndex,
                            deadline: $0.deadline, askedAt: $0.askedAt,
                            detail: DecisionConsent.shownDetail($0.detailText))
        }
    }

    func inboxLastReply(_ id: UUID) -> String? { TranscriptSearchIndex.shared.lastReply(id) }

    func inboxTranscript(_ s: AgentSession) async -> [TranscriptItem] { await switchboardEngine.transcript(s) }

    func inboxScreen(_ s: AgentSession) async -> String? { await switchboardEngine.screen(s, lines: 40) }

    func inboxSend(_ s: AgentSession, _ text: String) async throws {
        // Followed to its end: a reply held by a menu or someone's text
        // and never typed must fail here -- answered, the inbox clears the
        // draft and files the decision as done (Finding CWE-252, "Local
        // inbox clears replies that were never typed").
        _ = try await switchboardEngine.send(s, text, via: .inbox, follow: true)
    }

    func inboxPressKeys(_ s: AgentSession, _ keys: [String]) async throws {
        try await switchboardEngine.press(s, keys, via: .inbox)
    }

    func inboxAnswerQuestions(_ s: AgentSession, _ keys: [String]) async throws {
        try await switchboardEngine.answerQuestions(s, keys: keys)
    }

    func inboxMarkRead(_ id: UUID) { markSessionRead(id) }

    func inboxAnswerTask(_ taskID: UUID, askID: UUID?, text: String) async -> Bool {
        await taskDispatcher.answer(taskID, askID: askID, text: text)
    }

    func inboxAnswerConsent(_ id: UUID, choice: Int) -> Bool {
        ConsentPanelPresenter.shared.answer(requestID: id, choice: choice)
    }

    func inboxOpenChat(_ sessionID: UUID) {
        ensureUnifiedWindow().selectSession(sessionID)
    }

    func inboxOpenTask(_ taskID: UUID) {
        ensureUnifiedWindow().showTaskBoard()
    }
}

// E2E hooks (POST /debug/editor on the app, /debug/fatclient on a rich
// client's mirror): the inbox as the user sees it, and its answers.
extension DecisionInboxModel {
    /// How each `inbox-act` started went, by token.
    static var debugResults: [String: [String: Any]] = [:]

    /// `inbox {load?}`: the three lists, what each message says once read
    /// (`load`: read every waiting one now). `inbox-act {id, op, text?,
    /// picks?, option?}`: dismiss/open/close at once, the rest async → a
    /// token for `inbox-result {token}`.
    func debug(_ action: String, _ params: [String: Any]) -> [String: Any] {
        switch action {
        case "inbox":
            refresh()
            if params["load"] as? Bool == true {
                Task { @MainActor in for d in self.needsYou { await self.load(d.id, force: true) } }
            }
            return ["ok": true, "openID": openID ?? "", "needsYou": needsYou.map(debugRow),
                    "inProgress": inProgress.map(debugRow), "done": done.map(debugRow)]
        case "inbox-act":
            guard let id = params["id"] as? String, decision(id) != nil,
                  let op = params["op"] as? String else { return ["error": "id (in the inbox) and op required"] }
            switch op {
            case "dismiss": dismiss(id); return ["ok": true, "result": true]
            case "open": open(id); return ["ok": true, "result": true]
            case "close": close(); return ["ok": true, "result": true]
            default: break
            }
            let token = UUID().uuidString
            Task { @MainActor in
                let ok: Bool
                switch op {
                case "reply": ok = await self.reply(id, params["text"] as? String ?? "")
                case "answer": ok = await self.answer(id, picks: params["picks"] as? [[Int]] ?? [])
                case "pick": ok = await self.pick(id, option: params["option"] as? Int ?? 0)
                case "decline": ok = await self.decline(id)
                case "choose": ok = self.choose(id, choice: params["option"] as? Int ?? 0)
                default: ok = false
                }
                Self.debugResults[token] = ["done": true, "result": ok, "error": self.errors[id] ?? ""]
            }
            return ["ok": true, "token": token]
        case "inbox-result":
            guard let t = params["token"] as? String else { return ["error": "token required"] }
            guard let r = Self.debugResults.removeValue(forKey: t) else { return ["ok": true, "done": false] }
            return r.merging(["ok": true]) { a, _ in a }
        default:
            return ["error": "unknown inbox action"]
        }
    }

    private func debugRow(_ d: Decision) -> [String: Any] {
        var r: [String: Any] = ["id": d.id, "kind": d.kind.rawValue, "subject": d.subject,
                                "preview": d.preview, "priority": d.priority.rawValue,
                                "unread": d.unread, "signature": d.signature,
                                "sessionID": d.sessionID?.uuidString ?? "",
                                "consentID": d.consentID?.uuidString ?? "",
                                "choices": d.choices, "error": errors[d.id] ?? ""]
        if let x = details[d.id] {
            r["read"] = x.signature == d.readKey
            r["message"] = x.message ?? ""
            r["questions"] = x.questions.map { ["question": $0.question, "multiSelect": $0.multiSelect,
                                                "options": $0.options.map(\.label)] }
            if let p = x.prompt {
                r["prompt"] = ["kind": "\(p.kind)", "title": p.title, "detail": p.detail,
                               "options": p.options.map(\.label), "indices": p.options.map(\.index)]
            }
        }
        return r
    }
}
