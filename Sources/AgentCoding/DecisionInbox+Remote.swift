import Foundation

// A rich client as the decisions inbox's source — the Mac's mirror window
// and the iPhone/iPad app alike: the server's sessions, tasks and pending
// prompts as this client mirrors them, answered over the tunnel — the
// screen read and keys pressed with the same guarded tmux the server's own
// inbox uses, run in the guest.
@MainActor
final class RemoteInboxHost: DecisionInboxHost {
    weak var controller: RemoteHostController?
    /// The mirror, while it runs: a stopped one (its host left) is read no
    /// more -- an inbox outliving it kept fetching whole transcripts.
    private var c: RemoteHostController? { controller.flatMap { $0.isStopped ? nil : $0 } }
    /// Where "Open session" and a task's message go on this client.
    private let openChat: (UUID) -> Void
    private let openTask: (UUID) -> Void

    init(controller: RemoteHostController, openChat: @escaping (UUID) -> Void,
         openTask: @escaping (UUID) -> Void) {
        self.controller = controller
        self.openChat = openChat
        self.openTask = openTask
    }

    var inboxSessions: [AgentSession] { c?.sessionStore.sessions ?? [] }

    func inboxBucket(_ s: AgentSession) -> SessionBucket {
        guard let c else { return .asleep }
        return SessionHome.bucket(for: s, in: c.listModel)
    }

    func inboxWorkspaceName(_ profileID: UUID) -> String { c?.profile(for: profileID)?.name ?? "" }

    var inboxTasks: [CodingTask] { c?.taskStore.tasks ?? [] }

    var inboxConsents: [DecisionConsent] { c?.inboxPrompts ?? [] }

    func inboxLastReply(_ id: UUID) -> String? { nil }

    func inboxTranscript(_ s: AgentSession) async -> [TranscriptItem] {
        // The last page holds the turns an Inbox message shows: never the
        // whole conversation (each was downloaded in full on connecting).
        guard let c, let data = await c.fetchSessionTranscriptTail(s.id, background: true)?.data
                ?? c.cachedTranscript(s.id) else { return [] }
        return await parsed.items(s.id, data, agent: s.tool.rawValue)
    }

    /// Parsed off the main thread, and once per change.
    private let parsed = ParsedTranscriptMemo()

    func inboxScreen(_ s: AgentSession) async -> String? {
        guard let c else { return nil }
        return await GuestPriority.$current.withValue(.background) {
            await SessionScreenOps.screen(s, exec: exec(c, s))
        }
    }

    func inboxSend(_ s: AgentSession, _ text: String) async throws {
        guard let c else { throw InboxError.refused(Self.gone) }
        switch await c.sendToSession(s.id, text: text) {
        case .delivered: return
        case .failed(let why), .unknown(let why): throw InboxError.refused(why)
        }
    }

    func inboxPressKeys(_ s: AgentSession, _ keys: [String]) async throws {
        guard let c, let w = s.windowIndex else { throw InboxError.refused(Self.gone) }
        try await SessionScreenOps.press(s, keys, target: target(c, s) ?? .index(w), exec: exec(c, s))
    }

    func inboxAnswerQuestions(_ s: AgentSession, _ keys: [String]) async throws {
        guard let c else { throw InboxError.refused(Self.gone) }
        try await SessionScreenOps.answerQuestions(s, keys: keys, target: target(c, s), exec: exec(c, s))
    }

    func inboxMarkRead(_ id: UUID) { c?.markRead(id) }

    func inboxAnswerTask(_ taskID: UUID, askID: UUID?, text: String) async -> Bool {
        guard let c else { return false }
        var body: [String: Any] = ["text": text]
        if let askID { body["ask"] = askID.uuidString }
        return RemoteHostController.answerAccepted(
            await c.taskCommandReply(taskID, "answer", body: body, recvTimeoutSeconds: 180))
    }

    func inboxAnswerConsent(_ id: UUID, choice: Int) -> Bool { c?.answerInboxPrompt(id, choice: choice) ?? false }

    func inboxOpenChat(_ sessionID: UUID) { openChat(sessionID) }

    func inboxOpenTask(_ taskID: UUID) { openTask(taskID) }

    // MARK: -

    private static let gone = NSLocalizedString("The connection to that Mac is gone.", comment: "inbox error")

    /// A command run where the session's agent runs: its workspace's guest,
    /// on the server.
    private func exec(_ c: RemoteHostController, _ s: AgentSession) -> SessionScreenOps.Exec {
        { command, timeout in try await c.guestExec(s.profileID, command: command, timeout: timeout) }
    }

    /// Its window by the id the server's probe stamped — an attached
    /// machine's sessions as the server would address them.
    private func target(_ c: RemoteHostController, _ s: AgentSession) -> PaneTarget? {
        .session(s, onMachine: c.listModel.machineIDs.contains(s.profileID))
    }
}
