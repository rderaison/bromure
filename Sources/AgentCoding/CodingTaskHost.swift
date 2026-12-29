import Foundation

/// What the coding-task engine needs from the app that runs it (macOS:
/// ACAppDelegate; the Linux daemon is another). Model terms only, no UI:
/// the tab roster is a TabsModel, the task dispatcher is behind three calls.
/// What a guarded checkout removal (`CodingTaskEngine.removeCheckoutGuarded`)
/// needs: a landed task's host and a merged session's both are one.
@MainActor
protocol CheckoutRemovalHost: AnyObject {
    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool
}

/// Typing a message into a session's pane (macOS: ACAppDelegate; the Linux
/// daemon is another): by an attached machine itself when it can
/// (`typeOnMachine`, its `POST /vms/<id>/type`), else step by step over
/// guestExec (`typeIntoPane`).
@MainActor
protocol MachineTypeHost: AnyObject {
    /// `.unsupported`: not an attached machine, or one without the route.
    func typeOnMachine(profileID: Profile.ID, target: PaneTarget, text: String) async -> RemoteTypeResult
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String, timeout: Int) async -> String?
}

extension MachineTypeHost {
    /// typeIntoPane with ACAppDelegate's default (a 20 s exec per step).
    func typeIntoPane(profileID: Profile.ID, target: PaneTarget, text: String) async -> String? {
        await typeIntoPane(profileID: profileID, target: target, text: text, timeout: PaneTypeGuard.execTimeout)
    }
}

@MainActor
protocol CodingTaskHost: CheckoutRemovalHost, MachineTypeHost {
    // The guest.
    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool
    /// One guest file-service op (mkdir / write / read …) — how a task's
    /// attached files reach its workspace.
    func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any]
    /// `forArchive`: the read the archive keeps (a capped guest read is
    /// completed from the session's copy) -- macOS's `TaskTranscriptArchive`.
    func fetchTaskTranscriptRaw(_ task: CodingTask, forArchive: Bool) async -> String?
    func pretrustGuestPath(profileID: Profile.ID, dir: String) async
    func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool?,
                             quiet: Int, cap: TimeInterval) async -> Bool

    // The workspace.
    func profile(for id: Profile.ID) -> Profile?
    /// The agents the workspace is set up for, its Models settings resolved.
    func readyAgents(for id: Profile.ID) -> [Profile.Tool]
    /// Its agents' model traffic goes through the proxy, which counts it.
    func countsSpending(for id: Profile.ID) -> Bool
    /// Make `route` reachable for a task's agent about to start, and say what
    /// the guest needs (`TaskRoute.launchArgument`); nil: it isn't set up.
    func prepareTaskRoute(_ route: TaskRoute, for task: CodingTask) async -> String?
    /// Tasks came, went or changed: a model only they used can be let go.
    func taskModelsChanged()
    func startProfileForAutomation(_ id: Profile.ID, detached: Bool)
    func unattendedLaunchRefusal(_ id: Profile.ID) -> String?
    /// The workspace's live tab roster; nil while it isn't attached here.
    func tabsModel(for id: Profile.ID) -> TabsModel?
    func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String,
                                windowIDs: Set<String>?, strict: Bool)

    // Plan streams (the planning chat's live channel).
    func planStreamLive(profileID: Profile.ID, branch: String) -> Bool
    func endPlanStream(profileID: Profile.ID, branch: String)

    // The agent sessions and the task dispatcher.
    var agentSessionStore: AgentSessionStore { get }
    func dispatcherSendBack(_ taskID: UUID, feedback: String) async -> Bool
    func dispatcherSteerLanding(_ taskID: UUID, text: String) async -> Bool
    func dispatcherRecall(_ taskID: UUID)
}

extension CodingTaskHost {
    func countsSpending(for id: Profile.ID) -> Bool { true }
    func prepareTaskRoute(_ route: TaskRoute, for task: CodingTask) async -> String? { nil }
    func taskModelsChanged() {}
    func readyAgents(for id: Profile.ID) -> [Profile.Tool] { profile(for: id)?.allToolSpecs.map(\.tool) ?? [] }
    /// waitForSessionQuiet with ACAppDelegate's defaults (20 s quiet, 30 min cap).
    func waitForSessionQuiet(profileID: Profile.ID, branch: String, tool: Profile.Tool? = nil) async -> Bool {
        await waitForSessionQuiet(profileID: profileID, branch: branch, tool: tool, quiet: 20, cap: 1800)
    }
    func startProfileForAutomation(_ id: Profile.ID) { startProfileForAutomation(id, detached: false) }
    func archiveFinishedSession(profileID: Profile.ID, worktreeBranch: String) {
        archiveFinishedSession(profileID: profileID, worktreeBranch: worktreeBranch, windowIDs: nil, strict: false)
    }
}
