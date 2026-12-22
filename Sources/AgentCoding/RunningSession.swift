import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

/// A running VM session, owned by `ACAppDelegate.runningSessions` and keyed
/// by profile id. Decouples VM lifetime from any window: a session keeps
/// running while no window is attached (the persistent-agent / "tmux server"
/// model). The attached window, when present, lives in `profileWindows[id]`.
@MainActor
final class RunningSession {
    let profileID: Profile.ID
    /// Live profile copy; kept in sync when the user saves the editor.
    var profile: Profile
    /// The VM. Strong owner — this is what keeps the VZVirtualMachine alive
    /// independent of any window.
    var sandbox: UbuntuSandboxVM
    /// Set for a Kubernetes node VM (owned by `KubeClusterEngine`, never a
    /// workspace): hidden from the status item and the fat-client sidebar.
    var kubeClusterID: UUID?
    /// When the VM booted — surfaced as uptime in `vm ls`.
    let startedAt: Date
    /// The boot on a clock the Mac's own clock setting can't move (it runs
    /// through sleep): what `uptime` counts from.
    let startedClock = ContinuousClock.now
    /// How long the VM has run. Not `now − startedAt`: a host clock step
    /// moved that by the step while `bootedAt` stayed put, and a fat
    /// client's boot date (`now − uptime` on its clock) followed it.
    var uptime: TimeInterval {
        let d = ContinuousClock.now - startedClock
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    /// Last tab snapshot, captured on detach so a reattaching window can
    /// rebuild its bar against the kittys still running inside the guest.
    var lastTabsSnapshot: SessionDisk.TabsState?
    /// Last IP reported by the guest, mirrored here so a reattaching (or
    /// headless) session can render it without a window.
    var lastIP: String?
    /// The guest's tmux window list (tabs), mirrored from the roster so
    /// `vm ls` / the API / SSH can show tabs (incl. worktree metadata) even
    /// while the session is detached.
    var tabs: [GuestTab] = []
    /// Tab lists stored here from the guest's roster (debug: `roster-state`).
    var tabListsApplied = 0
    /// Each tab's agent status (working / done / needs you), by window index —
    /// kept here, not only on a pane's tab model, so a session with no local
    /// window (driven from a fat client) still reports it in `/state`.
    var agentStatus: [Int: AgentStatus] = [:]
    /// Fusion engaged state, mirrored from the engine so a reattaching
    /// window restores the toolbar toggle correctly.
    var fusionEngaged: Bool = false
    /// Listening sockets from the guest's ports loop, mirrored here so the
    /// `/vms` record (CLI/TUI) can show them even while detached.
    var listeningPorts: [ListeningPort] = []
    /// Docker state mirrored from the guest's docker loops (like
    /// `listeningPorts`) so `/state` can feed a fat client's Docker dashboard
    /// even when no local pane is attached. Stats/arch merge by short id,
    /// mirroring `SessionPane.applyDockerStats`/`applyDockerArch`.
    var dockerContainers: [DockerContainer] = []
    var dockerImages: [DockerImage] = []
    var dockerVolumes: [DockerVolume] = []
    var dockerBinfmt: [String] = []
    private var dockerStatsByShortID: [String: (cpu: String, mem: String)] = [:]
    private var dockerArchByShortID: [String: String] = [:]

    func mirrorDockerList(_ containers: [DockerContainer]) {
        dockerContainers = containers.map { c in
            var c = c
            if let s = dockerStatsByShortID[c.shortID] { c.cpuPerc = s.cpu; c.memUsage = s.mem }
            if let a = dockerArchByShortID[c.shortID] { c.arch = a }
            return c
        }
    }
    func mirrorDockerStats(_ stats: [(id: String, cpu: String, mem: String)]) {
        dockerStatsByShortID = Dictionary(stats.map { (String($0.id.prefix(12)), (cpu: $0.cpu, mem: $0.mem)) },
                                          uniquingKeysWith: { a, _ in a })
        for i in dockerContainers.indices {
            if let s = dockerStatsByShortID[dockerContainers[i].shortID] {
                dockerContainers[i].cpuPerc = s.cpu
                dockerContainers[i].memUsage = s.mem
            }
        }
    }
    func mirrorDockerArch(_ list: [(id: String, arch: String)]) {
        dockerArchByShortID = Dictionary(list.map { (String($0.id.prefix(12)), $0.arch) },
                                         uniquingKeysWith: { a, _ in a })
        for i in dockerContainers.indices {
            dockerContainers[i].arch = dockerArchByShortID[dockerContainers[i].shortID] ?? ""
        }
    }
    /// True once an explicit stop is in flight, so the VM-stopped callback
    /// doesn't double-run teardown.
    var stopping: Bool = false
    /// Set when the guest signalled a reboot (its `reboot-intent` marker). Makes
    /// the VM-stopped callback relaunch a fresh VM instead of tearing the
    /// session down — the detached-session (window-less) counterpart of the
    /// pane's `rebootRequested`.
    var rebootRequested: Bool = false
    /// VZ restarts a guest-initiated `reboot` *in place* (no guestDidStop), so
    /// the way to know the reboot finished is the roster dipping EMPTY (tmux
    /// died going down / not yet up on the second boot) and then coming back.
    /// This records the dip; the non-empty roster after it clears both flags.
    var sawRebootDip: Bool = false
    /// Set once this session has snapshotted its disk (on first boot-ready), so
    /// the repeated tab-roster callbacks only checkpoint once per boot.
    var didCheckpoint: Bool = false
    /// Set when this boot migrated the home into the ext4 image. The boot's
    /// dual-attach (virtiofs + image) VZ config won't be rebuilt next launch,
    /// so a suspend snapshot could never restore — close-time suspend is
    /// coerced to a clean shutdown instead.
    var homeJustMigrated: Bool = false

    /// Latest guest vitals, mirrored from the `onVMStats` callback so the
    /// `/vms` record reports real CPU/mem/load/disk even for a detached or
    /// headless (window-less) session — the fat client needs these to render
    /// the dashboard 1:1. (The attached pane keeps its own copy for the GUI.)
    var vmCPU: Double = 0
    var vmMemUsedKB: Int = 0
    var vmMemTotalKB: Int = 0
    var vmLoad: Double = 0
    var vmDiskUsedKB: Int = 0
    var vmDiskTotalKB: Int = 0
    /// `/proc/pressure/memory` avg10, and when the guest last reported at all.
    var vmMemPressureSome: Double = 0
    var vmMemPressureFull: Double = 0
    var vmStatsAt: Date?
    /// The guest has stopped proving it can run a process (`GuestLiveness`).
    var guestUnresponsive = false

    /// The profile the VM was BOOTED with — unlike `profile`, never moved by
    /// a live edit. A setting changed and then changed back to this value
    /// needs no restart.
    var bootProfile: Profile

    init(profileID: Profile.ID, profile: Profile, sandbox: UbuntuSandboxVM) {
        self.profileID = profileID
        self.profile = profile
        self.bootProfile = profile
        self.sandbox = sandbox
        self.startedAt = Date()
    }
}
