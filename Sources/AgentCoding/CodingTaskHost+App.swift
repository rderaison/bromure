#if os(macOS)
import Foundation

/// The macOS app as the coding-task engine's host: the members it spells
/// otherwise (the pane's roster, the task dispatcher).
extension ACAppDelegate: CodingTaskHost {
    func countsSpending(for id: Profile.ID) -> Bool { attachedMachines[id] == nil }
    func prepareTaskRoute(_ route: TaskRoute, for task: CodingTask) async -> String? {
        let id = task.profileID
        guard let p = profile(for: id),
              let target = route.target(ModelSettingsStore.shared.effective(for: p), profileID: id,
                                        awsRegion: p.awsCredentials.region, task: task.id) else { return nil }
        InferenceRepairProxy.shared.addTaskRoute(id, route.id(for: task.id), target)
        InferenceRepairProxy.shared.startIfNeeded()
        guard let e = target.engine else {
            startTaskModelsOnDevice(adding: route.model)
            return route.launchArgument(profileID: id, task: task.id, context: CatalogStore.shared.resolve(route.model)?.context)
        }
        var context = Profile.contextWindow(ofModel: target.model, in: ModelSettingsStore.shared.effective(for: p))
            ?? EngineModelMeta.meta(base: e.base, model: target.model)?.context
        if context == nil, !e.isBedrock {
            context = await Task.detached {
                EngineModelMeta.refresh(base: e.base, apiKey: e.apiKey, model: target.model, waitUpTo: 1.5)?.context
            }.value
        }
        return route.launchArgument(profileID: id, task: task.id, context: context)
    }

    /// The on-device models tasks run on, loaded next to the workspaces' own
    /// under a name of their own; none any more: let go.
    /// `adding`: one about to be used; else only a change does anything.
    func startTaskModelsOnDevice(adding: String? = nil) {
        var repos = Set(codingTaskStore.tasks.filter { $0.stage != .done }.flatMap { t in
            t.routes(profile(for: t.profileID)?.models ?? .appDefault)
                .filter { $0.place == TaskRoute.device }.map(\.model)
        })
        if let adding { repos.insert(adding) }
        guard adding != nil || repos != taskModelsOnDevice else { return }
        taskModelsOnDevice = repos
        let models = repos.sorted().map { repo -> InferenceModel in
            let m = CatalogStore.shared.resolve(repo)
            return InferenceModel(name: repo, repo: repo, estMemGB: Int((m?.downloadGB ?? 8).rounded(.up)),
                                  toolParser: m?.toolParser ?? "auto", reasoningParser: m?.reasoningParser)
        }
        let budget = max(8, HostMemory.unifiedMemoryGB() - 16)
        Task.detached(priority: .userInitiated) {
            if models.isEmpty {
                await InferenceService.shared.clearWorkspace(Self.taskModelsID)
            } else {
                do { try await InferenceService.shared.setWorkspaceModels(Self.taskModelsID, models, memoryBudgetGB: budget) }
                catch { BACDebug.log("tasks", "on-device task model: \(error.localizedDescription)") }
            }
        }
    }
    nonisolated static let taskModelsID = UUID(uuidString: "7A5C0DE1-0000-4000-8000-000000000001")!

    func taskModelsChanged() { startTaskModelsOnDevice() }

    /// Where a workspace's tasks go, told to the proxy again (its Models
    /// settings changed, it starts, the app was relaunched).
    func registerTaskRoutes(for p: Profile) {
        TaskRoute.register(codingTaskStore.tasks, for: p, settings: ModelSettingsStore.shared.effective(for: p))
        startTaskModelsOnDevice()
    }
    func readyAgents(for id: Profile.ID) -> [Profile.Tool] {
        profile(for: id).map { readyToolSpecs(for: $0).map(\.tool) } ?? []
    }
    func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool {
        await taskDispatcher.sendBack(taskID, feedback: feedback)
    }
    func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool {
        await taskDispatcher.steerLanding(taskID, text: text)
    }
    func dispatcherRecall(_ taskID: UUID) { _ = taskDispatcher.recall(taskID) }
}
#endif
