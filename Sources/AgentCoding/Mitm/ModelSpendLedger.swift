import Foundation

/// What each of the agents' conversations used, as the proxy sees it go by,
/// and the budgets tasks have: a task's budget is over its conversations
/// together, so a new conversation of the same task doesn't start afresh.
///
/// The proxy asks `refusal` before it forwards a turn. A reply under way is
/// never cut, so a task can end a little past its budget.
final class ModelSpendLedger: @unchecked Sendable {
    /// The conversation an HTTP request belongs to: its headers say, else its
    /// body, which is in `bodyFile` when it was too big to keep in memory.
    static func conversation(request: Data, bodyFile: URL? = nil) -> String? {
        guard let split = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headers = String(decoding: request.subdata(in: request.startIndex..<split.upperBound), as: UTF8.self)
        if let id = SquelchRewriter.sessionKey(headers: headers) { return id }
        let body = bodyFile.map { (try? Data(contentsOf: $0, options: .mappedIfSafe)) ?? Data() }
            ?? request.subdata(in: split.upperBound..<request.endIndex)
        return SquelchRewriter.sessionKey(headers: "", body: body)
    }

    /// Persisted in the support folder, except in a test run (as SquelchLedger).
    static let shared = ModelSpendLedger(file: isTestRun() ? nil : FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("BromureAC/spend/ledger.json"))

    struct Conversation: Codable, Equatable {
        var spend = ModelSpend()
        var last = Date.distantPast
        /// The model of its latest reply.
        var model: String?
    }

    /// One task's limit. `conversations`: the agents' own ids, lowercased.
    struct Budget: Equatable, Sendable {
        var profileID: UUID
        var conversations: Set<String>
        var dollars: Double
    }

    struct Refusal: Equatable, Sendable {
        var taskID: UUID
        var spent: Double
        var limit: Double
    }

    /// Conversations kept per workspace; the ones a budget covers always are.
    static let keep = 2000

    private let file: URL?
    private let lock = NSLock()
    private var state: [String: [String: Conversation]] = [:]
    private var budgets: [UUID: Budget] = [:]
    private var dirty = false
    private var saveScheduled = false
    private let writeLock = NSLock()
    /// Called (off the main thread) when a workspace's numbers change.
    var onChange: (@Sendable (UUID) -> Void)?

    init(file: URL?) {
        self.file = file
        if let file, let d = try? Data(contentsOf: file),
           let s = try? JSONDecoder().decode([String: [String: Conversation]].self, from: d) { state = s }
    }

    /// Count one reply. Without a conversation id it can't be a task's: not kept.
    func record(_ m: ModelUsageMeter, profileID: UUID, conversation: String?, now: Date = Date()) {
        guard let conversation, m.sawUsage, !m.usage.isEmpty else { return }
        let key = conversation.lowercased()
        lock.lock()
        var all = state[profileID.uuidString] ?? [:]
        var c = all[key] ?? Conversation()
        c.spend = c.spend + ModelSpend(m.usage, model: m.model, cost: m.cost)
        c.last = now
        if let model = m.model { c.model = model }
        all[key] = c
        if all.count > Self.keep + Self.keep / 10 {
            let held = budgets.values.filter { $0.profileID == profileID }.reduce(into: Set<String>()) { $0.formUnion($1.conversations) }
            for k in all.filter({ !held.contains($0.key) }).sorted(by: { $0.value.last < $1.value.last })
                .prefix(all.count - Self.keep).map(\.key) { all[k] = nil }
        }
        state[profileID.uuidString] = all
        scheduleSaveLocked()
        let cb = onChange
        lock.unlock()
        cb?(profileID)
    }

    /// These conversations' spend together.
    func spend(_ profileID: UUID, _ conversations: some Sequence<String>) -> ModelSpend {
        lock.lock(); defer { lock.unlock() }
        return spendLocked(profileID, conversations)
    }

    private func spendLocked(_ profileID: UUID, _ conversations: some Sequence<String>) -> ModelSpend {
        guard let all = state[profileID.uuidString] else { return ModelSpend() }
        return Set(conversations.map { $0.lowercased() }).reduce(ModelSpend()) { $0 + (all[$1]?.spend ?? ModelSpend()) }
    }

    /// The budgets in force, by task (the whole set, each time it changes).
    func setBudgets(_ new: [UUID: Budget]) {
        lock.lock(); defer { lock.unlock() }
        budgets = new.mapValues { b in
            var b = b
            b.conversations = Set(b.conversations.map { $0.lowercased() })
            return b
        }
    }

    /// A budget is set for some task of this workspace: its model sockets
    /// have to be read, not just passed along.
    func hasBudgets(_ profileID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return budgets.values.contains { $0.profileID == profileID }
    }

    /// Why this conversation's next turn mustn't go out: its task's budget
    /// is used up. nil: it may.
    func refusal(_ profileID: UUID, _ conversation: String?) -> Refusal? {
        guard let key = conversation?.lowercased() else { return nil }
        lock.lock(); defer { lock.unlock() }
        for (id, b) in budgets where b.profileID == profileID && b.conversations.contains(key) {
            let spent = spendLocked(profileID, b.conversations).dollars
            if spent >= b.dollars { return Refusal(taskID: id, spent: spent, limit: b.dollars) }
        }
        return nil
    }

    /// The workspace was deleted.
    func forget(_ profileID: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard state.removeValue(forKey: profileID.uuidString) != nil else { return }
        scheduleSaveLocked()
    }

    private func scheduleSaveLocked() {
        dirty = true
        guard file != nil, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in self?.flush() }
    }

    /// Write now (tests, app termination). One at a time, in snapshot order.
    func flush() {
        writeLock.lock(); defer { writeLock.unlock() }
        lock.lock()
        saveScheduled = false
        guard dirty, let file else { lock.unlock(); return }
        dirty = false
        let snapshot = state
        lock.unlock()
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        } catch {
            lock.lock(); dirty = true; lock.unlock()   // retried by the next flush
        }
    }
}

extension ModelSpendLedger.Refusal {
    /// What the agent reads. In English: it goes to a model's client.
    var message: String {
        "Bromure: this task's budget is used up (\(ModelSpend.dollarText(spent)) of \(ModelSpend.dollarText(limit))). "
            + "Stop here. The user has been asked whether to add to it; the work so far is kept."
    }

    /// The error in both makers' shape: `error.type` and `error.message` are
    /// where Anthropic's and OpenAI's clients look.
    private var error: [String: Any] {
        ["type": "billing_error", "code": "bromure_budget_used_up", "message": message]
    }

    /// 402: neither client retries it by itself (429 and 5xx they do).
    var httpResponse: Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["type": "error", "error": error], options: .sortedKeys)) ?? Data()
        let head = "HTTP/1.1 402 Payment Required\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    /// The same on a Responses socket: the turn failed, for a reason the
    /// client shows and doesn't retry (`WSMessages.blockEvent`'s).
    var socketEvent: Data {
        let failed: [String: Any] = [
            "type": "response.failed",
            "response": ["id": "resp_bromure_budget", "object": "response", "status": "failed", "output": [] as [Any],
                         "error": ["code": "invalid_prompt", "message": message]],
        ]
        return (try? JSONSerialization.data(withJSONObject: failed, options: .sortedKeys)) ?? Data()
    }
}

extension ModelSpendLedger {
    /// Count what one server event of a Responses socket says, when it ends
    /// a turn.
    func record(socketEvent payload: Data, profileID: UUID, conversation: String?) {
        guard conversation != nil, payload.range(of: Data("\"usage\"".utf8)) != nil,
              let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              ["response.completed", "response.incomplete", "response.failed"].contains(o["type"] as? String ?? "")
        else { return }
        var m = ModelUsageMeter()
        m.read(o)
        record(m, profileID: profileID, conversation: conversation)
    }
}

/// Counts one reply as the relay passes it on: fed on the relay's task, and
/// recorded once, when the reply ended or broke off.
final class ModelSpendTap: @unchecked Sendable {
    private let lock = NSLock()
    private var meter = ModelUsageMeter()
    func feed(_ d: Data) { lock.lock(); meter.feed(d); lock.unlock() }
    func finish() -> ModelUsageMeter {
        lock.lock(); defer { lock.unlock() }
        meter.finish()
        return meter
    }
}
