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
                            deadline: $0.deadline, askedAt: $0.askedAt)
        }
    }

    func inboxLastReply(_ id: UUID) -> String? { TranscriptSearchIndex.shared.lastReply(id) }

    func inboxTranscript(_ s: AgentSession) async -> [TranscriptItem] { await switchboardEngine.transcript(s) }

    func inboxScreen(_ s: AgentSession) async -> String? { await switchboardEngine.screen(s, lines: 40) }

    func inboxSend(_ s: AgentSession, _ text: String) async throws {
        _ = try await switchboardEngine.send(s, text, via: .inbox)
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
