#if os(macOS) || BROMURE_LINUX
import Foundation

/// Budgets: the engine ties a task to its agents' conversations, reads what
/// they spent off the proxy's ledger, and tells it which tasks to hold. The
/// proxy does the stopping (`ModelSpendLedger.refusal`).
extension CodingTaskEngine {
    /// The proxy's figures come many times a minute: one look a second.
    func watchSpending() {
        let gate = SquelchRefreshGate()
        spendLedger.onChange = { [weak self] _ in
            guard gate.claim() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                gate.release()
                MainActor.assumeIsolated { self?.syncBudgets() }
            }
        }
        syncBudgets()
    }

    func syncBudgets() {
        guard let delegate else { return }
        var held: [UUID: ModelSpendLedger.Budget] = [:]
        for t in store.tasks {
            guard var b = t.budget, t.stage != .done else { continue }
            // Handed to a session or a room, its conversation is about more
            // than this task; a Mac's own agents don't go through the proxy.
            let counted = t.delegationID == nil && delegate.countsSpending(for: t.profileID)
            b.uncounted = counted ? nil : true
            let free = t.runsFree(delegate.profile(for: t.profileID)?.models ?? .appDefault)
            b.free = free ? true : nil
            if counted {
                b.conversations = Array(Set(b.conversations).union(conversations(of: t))).sorted()
                b.spend = spendLedger.spend(t.profileID, b.conversations)
                // Free too: what costs nothing isn't asked about, and an agent
                // still on (or back on) a paid model is.
                held[t.id] = .init(profileID: t.profileID, conversations: Set(b.conversations), dollars: b.dollars)
            }
            if !counted || free || b.spend.dollars < b.dollars {
                b.stoppedAt = nil
            } else if b.stoppedAt == nil {
                b.stoppedAt = Date()
                BACDebug.log("tasks", "“\(t.title)”: budget used up (\(b.text))")
            }
            if b != t.budget { store.mutate(t.id) { $0.budget = b } }
        }
        spendLedger.setBudgets(held)
        delegate.taskModelsChanged()
    }

    private func conversations(of t: CodingTask) -> [String] {
        guard let delegate else { return [] }
        let branch = t.branch ?? t.branchSlug.map { "wt/" + $0 }
        var ids = delegate.agentSessionStore.sessions
            .filter { $0.profileID == t.profileID && ($0.id == t.sessionID || (branch != nil && $0.worktreeBranch == branch)) }
            .compactMap { $0.agentTranscriptID?.lowercased() }
        // What went to another source's model, by the task's own key.
        if !t.routes(delegate.profile(for: t.profileID)?.models ?? .appDefault).isEmpty { ids.append(CodingTask.spendKey(t.id)) }
        // The check's own conversation (Claude is told which id to use).
        if let run = t.check?.runID { ids.append(run.uuidString.lowercased()) }
        return ids
    }

    /// The user's limit for a task (nil: none). Raised above what a stopped
    /// task spent, its agent goes on where it was, on `size`'s model when one
    /// is given. False: not a limit.
    @discardableResult
    func setBudget(_ taskID: UUID, dollars: Double?, size: TaskSize? = nil) -> Bool {
        guard let t = store.task(taskID) else { return false }
        if let dollars, !(dollars.isFinite && TaskBudget.range.contains(dollars)) { return false }
        if let size { store.mutate(taskID) { $0.size = size; $0.model = nil } }
        let wasStopped = t.budget?.isStopped == true
        store.mutate(taskID) { $0.budget = TaskBudget.merged(edited: dollars.map { TaskBudget(dollars: $0) }, stored: $0.budget) }
        syncBudgets()
        if wasStopped, t.stage == .inProgress, store.task(taskID)?.budget?.isStopped != true {
            resumeSession(taskID, atRest: true)   // its turn was refused
        }
        return true
    }
}
#endif
