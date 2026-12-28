#if os(macOS) || BROMURE_LINUX
import Foundation

/// Sizes: the model a task's agent is started on, and moving a task to
/// another one with its conversation.
extension CodingTaskEngine {
    /// The model `t`'s agent is to run on; nil: its own.
    func model(for t: CodingTask) -> String? {
        t.size.flatMap { (delegate?.profile(for: t.profileID)?.models ?? .appDefault).model(t.tool, $0) }
    }

    /// The user's size for a task (nil: the agent's own model). `sendBack`: a
    /// reviewed task's comments go to the agent now, on the new model.
    /// Otherwise it takes hold when the agent next starts or is given more.
    func setSize(_ taskID: UUID, _ size: TaskSize?, sendBack: Bool = false) {
        guard let t = store.task(taskID) else { return }
        store.mutate(taskID) { $0.size = size }
        guard sendBack, t.stage == .testing, t.landing == nil else { return }
        Task { await self.sendBack(taskID) }
    }

    /// A live agent on another model than the task's: end it, so that its
    /// conversation resumes on the right one. Only one known to be between
    /// turns (the caller knows: handed in, turn over, held by its budget),
    /// and whose transcript has stopped moving. False: leave it be.
    func closeForOtherModel(_ t: CodingTask, branch: String) async -> Bool {
        guard let delegate, TaskModels.tools.contains(t.tool), model(for: t) != t.launchedModel, branch.hasPrefix("wt/"),
              let age = Self.transcriptAgeCommand(slug: String(branch.dropFirst(3)), agent: t.tool) else { return false }
        var quiet = false
        for attempt in 0..<6 where !quiet {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            guard let out = try? await delegate.guestExec(profileID: t.profileID, command: age, timeout: 10),
                  let seconds = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
            quiet = seconds >= 5
        }
        guard quiet, let out = try? await delegate.guestExec(
            profileID: t.profileID, command: Self.closeAgentTabCommand(branch: branch), timeout: 10),
              out.contains("closed") else { return false }
        BACDebug.log("tasks", "“\(t.title)”: resuming on \(model(for: t) ?? "its own model")")
        return true
    }
}
#endif
