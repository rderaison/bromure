#if os(macOS) || BROMURE_LINUX
import Foundation

/// Sizes: the model a task's agent is started on, and moving a task to
/// another one with its conversation.
extension CodingTaskEngine {
    /// The model `t`'s agent is to run on; nil: its own.
    func model(for t: CodingTask) -> String? {
        t.chosenModel(delegate?.profile(for: t.profileID)?.models ?? .appDefault)
    }

    /// The user's size for a task (nil: the agent's own model). `sendBack`: a
    /// reviewed task's comments go to the agent now, on the new model.
    /// Otherwise it takes hold when the agent next starts or is given more.
    /// `model`: one from another source instead (`TaskRoute`). A task whose
    /// budget is used up goes on at once when its new model costs nothing.
    func setSize(_ taskID: UUID, _ size: TaskSize?, model: String? = nil, sendBack: Bool = false) {
        guard let t = store.task(taskID) else { return }
        let route = TaskRoute(model)
        store.mutate(taskID) { $0.size = route == nil ? size : nil; $0.model = route?.text }
        syncBudgets()
        // Moved to one that costs nothing, it's still held until its agent is there.
        let free = store.task(taskID).flatMap { TaskRoute(self.model(for: $0)) }?.isFree == true
        if t.budget?.isStopped == true, t.stage == .inProgress, free || store.task(taskID)?.budget?.isStopped != true {
            resumeSession(taskID, atRest: true)   // its turn was refused
            return
        }
        guard sendBack, t.stage == .testing, t.landing == nil else { return }
        Task { await self.sendBack(taskID) }
    }

    /// `model` as the guest takes it: a name as it is, another source's with
    /// what the agent needs to reach it (nil: the agent's own). A source that
    /// isn't there says why, and the agent isn't started: it would run, and
    /// spend, on another model than the user chose.
    func launchModel(_ model: String?, for t: CodingTask) async -> (argument: String?, refusal: String?) {
        guard let route = TaskRoute(model) else { return (model, nil) }
        guard let delegate else { return (nil, nil) }
        let ready = try? await delegate.guestExec(profileID: t.profileID, command: TaskRoute.guestCheck, timeout: 10)
        guard ready?.contains("yes") == true else {
            return (nil, NSLocalizedString("Restart the workspace once to run its tasks on other models.", comment: "task start"))
        }
        guard let argument = await delegate.prepareTaskRoute(route, for: t) else {
            return (nil, String(format: NSLocalizedString("“%@” isn't available — check its source in Preferences › Models, or pick another model for the task.", comment: "task start; %@ = a model's name"), route.model))
        }
        return (argument, nil)
    }

    /// A live agent on another model than the task's: end it, so that its
    /// conversation resumes on the right one. Only one known to be between
    /// turns (the caller knows: handed in, turn over, held by its budget),
    /// and whose transcript has stopped moving. False: leave it be.
    func closeForOtherModel(_ t: CodingTask, branch: String) async -> Bool {
        guard let delegate, TaskModels.routed.contains(t.tool), model(for: t) != t.launchedModel, branch.hasPrefix("wt/"),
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
