import Foundation

/// What the agent-session engine needs from the app that runs it: the
/// guest (exec, file ops, transcripts), the workspace's lifecycle and tab
/// roster, and a few bits of app state. ACAppDelegate is the macOS host; the
/// Linux daemon is another. No UI types: a host answers in model terms (the
/// tab roster is a TabsModel), so the engine builds without AppKit.
@MainActor
protocol AgentSessionHost: CheckoutRemovalHost, MachineTypeHost {
    // The guest.
    func guestExec(profileID: Profile.ID, command: String, timeout: Int) async throws -> String
    func guestFileOp(profileID: Profile.ID, op: [String: Any], timeout: Int) async throws -> [String: Any]
    func fetchSessionTranscript(_ s: AgentSession) async -> String?
    func automationWorktreeCommand(profileNameOrID: String, action: String, args: [String]) -> Bool
    @discardableResult func pushCodexAuth(profileID: UUID) async -> Bool
    @discardableResult func pushClaudeStandIn(profileID: UUID) async -> Bool

    // The workspace.
    func profile(for id: Profile.ID) -> Profile?
    func startProfile(_ id: Profile.ID)
    func startProfileQuietly(_ id: Profile.ID)
    /// The workspace is being stopped (Memory saver's idle shutdown, Stop):
    /// its guest may still answer, but not for long.
    func workspaceStopping(_ id: Profile.ID) -> Bool
    /// Whether this host's own workspace `id` is up (running, not being
    /// stopped); nil when it can't say (not one of its VMs, an attached
    /// Mac, a host that doesn't track it).
    func workspaceUp(_ id: Profile.ID) -> Bool?
    func startProfileRemotely(_ id: Profile.ID)
    func unattendedLaunchRefusal(_ id: Profile.ID) -> String?
    /// The workspace's live tab roster; nil while it isn't attached here.
    func tabsModel(for id: Profile.ID) -> TabsModel?
    /// The workspace's guest is mid in-place reboot: its roster is the
    /// previous tmux server's until the new one reports.
    func rebootInProgress(for id: Profile.ID) -> Bool
    /// Whether the agent in tab `window` is working (nil: unknown).
    func chatIsWorking(profileID: Profile.ID, window: Int) -> Bool?
    /// Close tab `index` of the workspace (the agent in it with it).
    func requestCloseTab(index: Int, profileID: Profile.ID)
    /// An attached Mac (Bromure Sidecar), not a VM.
    func isAttachedMachine(_ id: Profile.ID) -> Bool
    /// A session record the store doesn't hold (an attached Mac's mirror).
    func sessionRecord(_ id: UUID) -> AgentSession?
    /// `command` run on the attached Mac that holds session `id`; nil when
    /// no attached Mac does (the caller runs it in the guest).
    func attachedMachineExec(sessionID id: UUID, command: String, timeout: Int) async throws -> String?

    // App state.
    var agentRoomStore: AgentRoomStore { get }
    /// Whether a coding task's own tab is live for `branch` in the workspace.
    func codingTaskOwnsLiveTab(profileID: Profile.ID, branch: String) -> Bool
    /// A session that was shown got succeeded by a new run: follow it.
    func followSucceededSession(old: UUID, new: UUID)
    /// What the workspace's guest last said of its memory, and whether it
    /// has gone silent: the session engine won't start one more agent that
    /// doesn't fit (MemoryAdmission). nil when nothing is known.
    func guestMemoryReport(for id: Profile.ID) -> GuestMemoryReport?
}

/// A workspace's memory as its host last heard it (AgentSessionHost).
struct GuestMemoryReport {
    /// The guest stopped answering (a frozen VM).
    var unresponsive: Bool
    /// When the guest last reported (`vmstat.txt`); nil: not yet.
    var at: Date?
    var snapshot: GuestMemorySnapshot
}

extension AgentSessionHost {
    /// A host that doesn't track its guests' memory lets every start through.
    func guestMemoryReport(for id: Profile.ID) -> GuestMemoryReport? { nil }
    /// A host without in-place reboots never has one under way.
    func rebootInProgress(for id: Profile.ID) -> Bool { false }
    /// A host that doesn't stop workspaces on its own never has one stopping.
    func workspaceStopping(_ id: Profile.ID) -> Bool { false }
    func workspaceUp(_ id: Profile.ID) -> Bool? { nil }
}
