import Foundation

/// Who plans a task that others carry out: a strong agent splits it into
/// phases and checks them, the task's own agent (a cheaper one, a local
/// model) does them, `helpers` at a time.
struct TaskLead: Codable, Equatable, Sendable {
    var tool: Profile.Tool
    /// Its model, as a task's own: a size's, or another source's
    /// (`TaskRoute`); neither: the agent's.
    var size: TaskSize? = nil
    var model: String? = nil
    var helpers: Int? = nil

    static let choices = [1, 2, 3, 4, 6, 8]
    var atOnce: Int { min(8, max(1, helpers ?? 2)) }

    func chosenModel(_ models: TaskModels) -> String? { TaskModels.chosen(tool, size, model, models) }

    /// "Claude Code (opus)"
    func label(_ models: TaskModels) -> String {
        chosenModel(models).map { "\(tool.displayName) (\(TaskRoute.name($0)))" } ?? tool.displayName
    }

    /// "Claude Code (opus), 3 helpers"
    func summary(_ models: TaskModels) -> String {
        atOnce == 1 ? label(models)
            : String(format: NSLocalizedString("%1$@, %2$d helpers", comment: "task editor: the planner, then how many agents carry its plan out"), label(models), atOnce)
    }
}

extension CodingTask {
    /// A phase an agent is at work on: it takes one of its planner's helpers.
    var takesHelper: Bool { parentTaskID != nil && (stage == .inProgress || isStarting) }

    /// The agent its planning session runs.
    var planTool: Profile.Tool { lead?.tool ?? tool }
}

#if os(macOS) || BROMURE_LINUX
/// Led tasks: Start plans, and the phases run by themselves.
extension CodingTaskEngine {
    /// Start on a led task: plan it, or run the phases it has. False: it has
    /// no lead, start it as any other.
    func startLed(_ t: CodingTask) -> Bool {
        guard t.lead != nil, t.stage == .backlog, t.resumeBranch == nil else { return false }
        // Its phases do the work, not whoever it was queued for.
        store.mutate(t.id) { $0.runsPlan = true; $0.assignment = nil }
        if store.tasks.contains(where: { $0.parentTaskID == t.id }) { runPhases(of: t.id) } else { plan(t.id) }
        return true
    }

    /// The plan is complete: queue its phases, each with an even share of
    /// what's left of the budget.
    func runPhases(of parentID: UUID) {
        guard let parent = store.task(parentID), parent.lead != nil, parent.runsPlan == true else { return }
        let phases = store.tasks.filter { $0.parentTaskID == parentID && $0.stage == .planning }
        guard !phases.isEmpty else { return }
        let share = parent.budget.map { b in
            max(TaskBudget.range.lowerBound, ((b.dollars - b.spend.dollars) / Double(phases.count) * 100).rounded() / 100)
        }
        for p in phases where p.queuedAt == nil && !p.isStarting {
            store.mutate(p.id) {
                $0.queuedAt = Date()
                if $0.budget == nil, let share { $0.budget = TaskBudget(dollars: share) }
            }
        }
        pumpQueue()
    }

    /// A phase of a led task may start: fewer than its lead's helpers are at
    /// work. Any other task may.
    func hasFreeHelper(_ t: CodingTask) -> Bool {
        guard let parentID = t.parentTaskID, let parent = store.task(parentID), parent.runsPlan == true,
              let lead = parent.lead else { return true }
        return store.tasks.filter {
            $0.parentTaskID == parentID && $0.takesHelper
        }.count < lead.atOnce
    }

    /// What a planner is told of who carries its plan out.
    nonisolated static func helpersNote(_ t: CodingTask) -> String {
        guard let lead = t.lead else { return "" }
        return """


        Each phase is carried out by another, less capable agent \
        (\(t.tool.displayName)), alone in its own checkout, knowing only \
        its brief; up to \(lead.atOnce) at a time. So do the thinking here: \
        make every brief complete by itself (the files to change, the \
        interfaces and names to use, the steps, how to verify), leave no \
        decision open, and prefer phases that don't touch the same files \
        and don't depend on one another, so they can run side by side.
        """
    }
}
#endif
