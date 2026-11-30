import AppKit
import Darwin
import Observation

// MARK: - This Mac (agents without a sandbox)

/// "This Mac": the Mac itself as a machine beside the VMs, for people who
/// want Bromure's orchestration — sessions, rooms, delegation, the kanban —
/// without the sandbox. Agents run directly on the Mac, as the user, in
/// tmux: no VM, no image to download, none of a VM's isolation.
///
/// It is Bromure Sidecar's engine, shipped inside this app
/// (Contents/Helpers/Bromure Sidecar.app) and run as `__embedded <our pid>`:
/// it attaches to this app's control socket like any native machine (owner
/// nil, so it joins without the fleet prompt) and leaves when this app
/// quits. The agents stay up in tmux and are picked up on the next launch.
///
/// Off until the user turns it on and accepts the warning (`confirmEnable`):
/// at first run, in Settings › This Mac, or from the sidebar.
/// A standalone Bromure Sidecar already serving the Mac wins: this one steps
/// aside (`external`) and the Mac shows up through that app instead.
@MainActor
@Observable
final class LocalMachineHost {
    static let shared = LocalMachineHost()

    static let enabledKey = "localMachine.enabled"
    /// First run ended on "Directly on this Mac": the app opens on its home
    /// without a base image or a VM workspace.
    static let onboardedKey = "localMachine.onboarded"

    /// Set up to work without any VM: This Mac chosen at first run, and on.
    var isHome: Bool { UserDefaults.standard.bool(forKey: Self.onboardedKey) && enabled }
    /// What the sidebar, new-session screen and editor call the Mac here.
    /// (Other devices see its real name: to them it isn't "this" Mac.)
    static var displayName: String { NSLocalizedString("This Mac", comment: "the local Mac as a machine") }

    enum State: Equatable {
        /// Turned off in Settings.
        case off
        case starting
        case running
        /// A standalone Bromure Sidecar serves this Mac.
        case external
        /// This build carries no helper, or it keeps failing.
        case unavailable(String)
    }

    private(set) var state: State = .off { didSet { if state != oldValue { onChange?() } } }
    /// The id the Mac attaches with (the Sidecar's host-id file, shared with
    /// a standalone Sidecar): which attached machine is This Mac.
    private(set) var machineID: UUID?
    /// The agents installed on the Mac (tool ids), once a scan has said;
    /// nil until then.
    private(set) var installedAgents: [String]? { didSet { if installedAgents != oldValue { onChange?() } } }
    /// Something the sidebar shows changed.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var retry: DispatchWorkItem?

    /// The app's embedded Sidecar is up (or coming up) serving This Mac:
    /// quitting the app stops it, and This Mac's sessions with it. A
    /// standalone Sidecar (`external`) carries on without the app.
    var servesFromThisApp: Bool {
        switch state {
        case .starting, .running: return true
        case .off, .external, .unavailable: return false
        }
    }

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
            if newValue { start() } else { stop() }
            // Which attached machine is This Mac follows it (`isThisMac`),
            // whether or not the state changed.
            onChange?()
        }
    }

    /// Every way of turning This Mac on comes through here: it is a
    /// security decision, so the user sees plainly what they give up —
    /// including that it opens a way out of their VMs — and has to choose
    /// it over a default of Cancel. Already on: `done(true)` straight away.
    func confirmEnable(on window: NSWindow?, then done: @escaping (Bool) -> Void = { _ in }) {
        if enabled {
            if process == nil, state != .external { start() }
            done(true)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = NSLocalizedString("Run agents without a sandbox?", comment: "This Mac consent")
        alert.informativeText = NSLocalizedString(
            "Agents on This Mac run as you, with no VM around them. They can read, change or delete anything your account can: your files, SSH keys, cloud credentials, browser sessions and signed-in apps. None of Bromure’s protections apply to them — no credential swapping, guardrails, firewall, supply-chain, prompt-injection or PII scanning.\n\nIt also weakens your VMs. An agent in a sandboxed VM that may reach This Mac — by delegating to it or asking one of its sessions — can have an agent here do what its own sandbox prevents. A compromised or prompt-injected VM agent could use This Mac to escape. Workspaces set to reach “Every workspace” include This Mac; limit them in each workspace’s settings › General › Reach.",
            comment: "This Mac consent")
        // Cancel is the default (Return): turning it on takes a deliberate click.
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        let on = alert.addButton(withTitle: NSLocalizedString("Turn On Without a Sandbox", comment: "This Mac consent"))
        on.hasDestructiveAction = true
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .alertSecondButtonReturn, let self else { done(false); return }
            AppLog.stamp("This Mac: turned on after the no-sandbox warning")
            self.enabled = true
            done(true)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: apply) } else { apply(alert.runModal()) }
    }

    // MARK: Paths

    /// The embedded Sidecar's binary, when this build carries it.
    static var helperExecutable: URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/Bromure Sidecar.app/Contents/MacOS/bromure-sidecar")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    nonisolated static var sidecarSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureSidecar", isDirectory: true)
    }

    nonisolated static var controlSocket: String { sidecarSupport.appendingPathComponent("control.sock").path }

    private static func readMachineID() -> UUID? {
        let url = sidecarSupport.appendingPathComponent("host-id")
        return (try? String(contentsOf: url, encoding: .utf8))
            .flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Whether the attached machine `id` is This Mac -- the feature's own
    /// row and actions. Only while the feature is on: the host-id is shared
    /// with a standalone Bromure Sidecar, and with This Mac off one that
    /// attached took This Mac's row -- Manage Agents asked to turn This Mac
    /// on instead of opening its agents, and Turn Off only wrote the off
    /// preference, leaving it attached (Finding: "Standalone Sidecar is
    /// treated as disabled This Mac"). Off, it's another attached machine,
    /// managed through its own connection. On, a standalone one serving the
    /// Mac (`external`) is This Mac, as designed.
    func isThisMac(_ id: UUID) -> Bool { Self.isThisMac(id, machineID: machineID, enabled: enabled) }

    nonisolated static func isThisMac(_ id: UUID, machineID: UUID?, enabled: Bool) -> Bool {
        enabled && machineID == id
    }

    /// This Mac starting: a fleet block on its machine id goes. The id is
    /// the standalone Bromure Sidecar's too, and with This Mac off that one
    /// is an ordinary row: "Remove from Fleet" on it blocked the shared id,
    /// and the embedded helper's links were then refused -- it answered
    /// /health, but its machine and sessions never attached, until the user
    /// found the fleet entry and unblocked it (Finding CWE-670, "Removing
    /// the standalone Sidecar blocks This Mac from attaching later").
    /// Turning This Mac on is asking for this Mac's agents; a standalone
    /// Sidecar serving the Mac then is This Mac as designed (`isThisMac`).
    nonisolated static func liftFleetBlock(_ id: UUID?, hub: MachineLinkHub = .shared) {
        guard let id, hub.unblock(id: id) else { return }
        AppLog.stamp("This Mac: lifted a fleet block on its machine id (a removed standalone Sidecar's)")
    }

    // MARK: Lifecycle

    /// At launch: start when on. Not for a pure fat client, a headless agent
    /// or an isolated test instance (they'd share the one tmux server).
    func startIfEnabled() {
        machineID = Self.readMachineID()
        let env = ProcessInfo.processInfo.environment
        // An isolated test home shares the Mac's one tmux server unless it
        // names its own (BROMURE_SIDECAR_TMUX_SOCKET, passed to the helper).
        let isolatedWithoutTmux = env["CFFIXED_USER_HOME"] != nil && env["BROMURE_SIDECAR_TMUX_SOCKET"] == nil
        if env["BROMURE_NO_LOCAL_MACHINE"] != nil || env["BROMURE_FATCLIENT_OPEN"] != nil || isolatedWithoutTmux {
            state = .off
            return
        }
        // Client only runs nothing here: a flag left on (an older build, or
        // a wizard turned it on before client only was chosen) is cleared.
        if ClientOnlyMode.isOn { endForClientOnly(); return }
        if enabled { start() } else { state = .off }
    }

    /// Client only: This Mac off, its Sidecar stopped, the flag cleared so
    /// no later launch starts it.
    func endForClientOnly() {
        if enabled {
            AppLog.stamp("This Mac: turned off for client only")
            enabled = false   // stops it
        } else {
            stop()
        }
    }

    func start() {
        retry?.cancel(); retry = nil
        guard process == nil else { return }
        guard let exe = Self.helperExecutable else {
            state = .unavailable(NSLocalizedString("This build doesn't include Bromure Sidecar.", comment: "This Mac"))
            return
        }
        stopping = false
        state = .starting
        Self.liftFleetBlock(machineID ?? Self.readMachineID())
        let p = Process()
        p.executableURL = exe
        p.arguments = ["__embedded", String(getpid())]
        var env = ProcessInfo.processInfo.environment
        // Not ours to pass on: the helper is its own app, with its own
        // bundle and preferences.
        for k in env.keys where (k.hasPrefix("BROMURE_") && !k.hasPrefix("BROMURE_SIDECAR_"))
            || k == "__CFBundleIdentifier" { env[k] = nil }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.exited(status) } }
        }
        do {
            try p.run()
            process = p
            AppLog.stamp("This Mac: helper started (pid \(p.processIdentifier))")
            waitUntilUp()
        } catch {
            state = .unavailable(error.localizedDescription)
        }
    }

    func stop() {
        retry?.cancel(); retry = nil
        stopping = true
        let wasOurs = process != nil
        process?.terminate()
        process = nil
        // Out of the sidebar now, not "Not connected" until polls give up.
        // (A standalone Sidecar's attachment is that app's to end.)
        if wasOurs, let id = machineID { MachineLinkHub.shared.detach(id: id, owner: nil) }
        state = .off
    }

    /// The helper answers once its control socket is up.
    private func waitUntilUp() {
        Task { [weak self] in
            for _ in 0..<40 {
                if let r = await self?.control("GET", "/health"), r.status == 200 {
                    guard let self, self.process != nil else { return }
                    if let id = (r.json["machineID"] as? String).flatMap(UUID.init(uuidString:)) { self.machineID = id }
                    self.state = .running
                    self.failures = 0
                    self.refreshAgents()
                    return
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func exited(_ status: Int32) {
        process = nil
        machineID = Self.readMachineID() ?? machineID
        if stopping { state = .off; return }
        if status == 75 {
            // A standalone Sidecar has the Mac; look again later in case it quits.
            state = .external
            AppLog.stamp("This Mac: a standalone Bromure Sidecar serves this Mac")
            schedule(after: 30)
            return
        }
        failures += 1
        AppLog.stamp("This Mac: helper exited (status \(status)), failure \(failures)")
        if failures >= 5 {
            state = .unavailable(String(format: NSLocalizedString("Bromure Sidecar stopped unexpectedly (status %d).", comment: "This Mac"), status))
            schedule(after: 60)
        } else {
            state = .starting
            schedule(after: min(pow(2, Double(failures)), 20))
        }
    }

    private func schedule(after seconds: Double) {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.enabled, self.process == nil else { return }
                self.start()
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Read what's installed, waiting out a scan in progress (a login shell
    /// per scan: a few seconds on a busy profile).
    func refreshAgents() {
        Task { [weak self] in
            for _ in 0..<60 {
                guard let r = await self?.control("GET", "/agents"), r.status == 200,
                      let list = r.json["agents"] as? [[String: Any]] else { return }
                let settled = r.json["scanning"] as? Bool != true
                    && !list.contains { $0["phase"] as? String == "unknown" }
                if settled {
                    self?.installedAgents = list.filter { $0["phase"] as? String == "installed" }
                        .compactMap { $0["id"] as? String }
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Window key for This Mac before its id is known.
    static let placeholderID = UUID(uuidString: "7A15AAC0-0000-4000-8000-000000000001")!

    // MARK: Control

    /// One call to the Mac's Sidecar (embedded or standalone), straight to
    /// its control socket — works before it has attached here.
    nonisolated func control(_ method: String, _ path: String, _ body: [String: Any]? = nil,
                             timeout: Int = 12) async -> (status: Int, json: [String: Any])? {
        await Task.detached {
            let client = ControlClient(socketPath: Self.controlSocket)
            guard let r = try? client.request(method, path, body: body, recvTimeoutSeconds: timeout) else { return nil }
            return (r.status, r.json)
        }.value
    }
}

// MARK: - App glue

extension ACAppDelegate {
    /// The Agents window for a native machine (nil or This Mac's id: This
    /// Mac, straight to its own Sidecar). `install`: start those installs.
    func showMachineAgents(_ id: UUID?, install: [String] = []) {
        let local = LocalMachineHost.shared
        if id.map(local.isThisMac) ?? true {
            switch local.state {
            case .running, .external: break
            case .off, .starting, .unavailable:
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("This Mac isn’t ready yet", comment: "This Mac")
                alert.informativeText = local.state == .off
                    ? NSLocalizedString("Turn on “Run agents directly on this Mac” in Settings › This Mac first.", comment: "This Mac")
                    : NSLocalizedString("Bromure is still starting its agent host on this Mac. Try again in a moment.", comment: "This Mac")
                alert.runModal()
                return
            }
            MachineAgentsWindow.show(machine: local.machineID ?? LocalMachineHost.placeholderID,
                                     name: LocalMachineHost.displayName, install: install,
                                     call: { m, p, b in await local.control(m, p, b, timeout: 30) },
                                     onInstalledChange: { local.refreshAgents() })
            return
        }
        guard let id, let m = attachedMachines[id] else { return }
        MachineAgentsWindow.show(machine: id, name: m.shownName, install: install,
                                 call: { [weak m] meth, p, b in await m?.control(meth, p, b, timeout: 30) })
    }

    /// "Stop Using This Mac…": said plainly what stops and what doesn't.
    func confirmTurnOffThisMac(on window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Stop running agents on This Mac?", comment: "This Mac")
        alert.informativeText = NSLocalizedString("This Mac leaves the sidebar and new sessions start only in VMs. Agents already running on this Mac keep running in the background; they come back here when you turn This Mac on again in Settings › This Mac.", comment: "This Mac")
        alert.addButton(withTitle: NSLocalizedString("Stop Using", comment: "This Mac"))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        let apply: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .alertFirstButtonReturn else { return }
            LocalMachineHost.shared.enabled = false
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: apply) } else { apply(alert.runModal()) }
    }
}
