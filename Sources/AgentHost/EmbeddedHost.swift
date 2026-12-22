import AppKit
import Darwin

/// Bromure Sidecar inside Bromure AC: "This Mac". Bromure AC ships this
/// binary in Contents/Helpers and runs it as `__embedded <pid>` so the Mac
/// itself is a machine beside the VMs — agents run on it directly, in tmux,
/// with none of a VM's isolation — for users who want the orchestration
/// without the sandbox.
///
/// The same engine as the menu-bar app, minus what only a standalone app
/// needs: no menu-bar item, no Dock icon, no updater (Bromure AC updates
/// it), no login item, no SSH server and no bromure.io enrollment — remote
/// devices reach these agents through Bromure AC, which proxies them like
/// any attached machine. It attaches to the Bromure AC that started it and
/// exits with it; the agents keep running in tmux and the next launch picks
/// them up again.
@MainActor
final class EmbeddedHost: NSObject, NSApplicationDelegate {
    /// Set before anything starts: names, messages and the attach target
    /// follow it.
    nonisolated(unsafe) static var isEmbedded = false

    /// Exit status when another Sidecar (the standalone app) already serves
    /// this Mac: the parent leaves it be rather than restarting this one.
    nonisolated static let exitAnotherInstance: Int32 = 75

    private let parent: pid_t
    private var parentWatch: DispatchSourceProcess?

    init(parent: pid_t) {
        self.parent = parent
    }

    /// Run until the parent quits.
    nonisolated static func run(parent: pid_t) -> Never {
        isEmbedded = true
        // The same long-lived sockets as the menu-bar app, whose raw writes
        // count on SIGPIPE being ignored -- but main.swift ignores it only
        // after the subcommands, and this is one: a client closing between
        // its request and the reply ended This Mac with the write (Finding
        // CWE-248, "Embedded Sidecar exits on a closed socket because SIGPIPE
        // remains enabled"). Before anything listens or dials. (A terminal
        // this spawns gets the default back: `PTYSpawn`.)
        signal(SIGPIPE, SIG_IGN)
        AgentHostPaths.ensure()
        // One Sidecar per Mac: the tmux server, sessions file and control
        // socket are shared. Held from here until exit, so a standalone app
        // launching at the same moment can't start beside this one.
        if !SidecarInstance.claim() {
            AgentHostLog.log("embedded: another Bromure Sidecar serves this Mac; leaving it be")
            exit(exitAnotherInstance)
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = EmbeddedHost(parent: parent)
            app.delegate = delegate
            app.setActivationPolicy(.prohibited)
            withExtendedLifetime(delegate) { app.run() }
        }
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchParent()
        HostEnvironment.writeShims()
        HostEnvironment.captureLoginPath()
        ClaudeHooks.writeSettings()
        Tmux.ensureServer()
        do { try ControlServer.shared.start() } catch {
            AgentHostLog.log("embedded: control: \(error)")
            exit(1)
        }
        SessionEngine.shared.startBranchLoop()
        do { try DelegationHub.shared.start() } catch {
            AgentHostLog.log("embedded: delegation: \(error)")
        }
        // What's installed: the session guard's knowledge, and Bromure AC's
        // first look at the Agents sheet.
        AgentInstaller.shared.scan()
        MachineLinker.shared.attach(.local, persist: false)
        AgentHostLog.log("embedded: This Mac up for Bromure AC pid \(parent) (tmux \(Tmux.binary))")
    }

    /// Leave with the app that started us. The agents stay in tmux.
    private func watchParent() {
        guard parent > 1, kill(parent, 0) == 0 else {
            AgentHostLog.log("embedded: parent \(parent) is gone")
            exit(0)
        }
        let src = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
        src.setEventHandler {
            AgentHostLog.log("embedded: Bromure AC quit; leaving the agents running")
            exit(0)
        }
        src.resume()
        parentWatch = src
    }
}

/// The agents on this Mac over the control API, so Bromure AC (and through
/// it, any device) can show and install them without the Sidecar's own
/// window:
///   GET  /agents            — each agent: install state, version, approvals
///   POST /agents/scan       — look again (after an install outside Bromure)
///   POST /agents/install    — {ids: [..]}: run the makers' installers
///   POST /agents/approvals  — {tool, level}: ask | auto | full
enum AgentsControl {
    static func route(_ method: String, _ path: String, _ body: [String: Any]) -> (status: Int, body: [String: Any])? {
        switch (method, path) {
        case ("GET", "/agents"):
            return (200, onMain { snapshot() })
        case ("POST", "/agents/scan"):
            onMain { AgentInstaller.shared.scan() }
            return (200, ["ok": true])
        case ("POST", "/agents/install"):
            let ids = ((body["ids"] as? [String]) ?? []).filter { AgentSpec.spec($0) != nil }
            guard !ids.isEmpty else { return (400, ["error": "Name the agents to install (ids)"]) }
            let started: Bool = onMain {
                guard !AgentInstaller.shared.busy else { return false }
                AgentInstaller.shared.install(ids)
                return true
            }
            return started ? (200, ["ok": true]) : (409, ["error": "An install is already running"])
        case ("POST", "/agents/approvals"):
            guard let tool = body["tool"] as? String, AgentSpec.spec(tool) != nil,
                  let level = (body["level"] as? String).flatMap(AgentApprovals.init(rawValue:)),
                  AgentApprovals.levels(tool).contains(level) else {
                return (400, ["error": "tool and level (ask, auto, full) required"])
            }
            AgentApprovals.set(level, for: tool)
            AgentHostLog.log("approvals: \(tool) set to \(level.rawValue)")
            return (200, ["ok": true])
        default:
            return nil
        }
    }

    @MainActor private static func snapshot() -> [String: Any] {
        let installer = AgentInstaller.shared
        let agents: [[String: Any]] = AgentSpec.all.map { spec in
            var d: [String: Any] = [
                "id": spec.id, "name": spec.name, "maker": spec.maker, "blurb": spec.blurb,
                "installCommand": spec.installCommand, "fullyIntegrated": spec.fullyIntegrated,
                "approvals": AgentApprovals.current(spec.id).rawValue,
                "approvalLevels": AgentApprovals.levels(spec.id).map(\.rawValue),
            ]
            switch installer.phase(spec.id) {
            case .unknown: d["phase"] = "unknown"
            case .unchecked: d["phase"] = "unchecked"   // the scan timed out: no verdict
            case .missing: d["phase"] = "missing"
            case .installed(let version, let path):
                d["phase"] = "installed"; d["version"] = version; d["path"] = path
                d["error"] = installer.installErrors[spec.id]   // the last install failed; the older copy stays
            case .queued: d["phase"] = "queued"
            case .installing(let line):
                d["phase"] = "installing"; d["line"] = line
            case .failed(let why):
                d["phase"] = "failed"; d["error"] = why
            }
            if let log = installer.logs[spec.id], !log.isEmpty {
                d["log"] = String(log.suffix(8000))
            }
            return d
        }
        return ["agents": agents, "busy": installer.busy, "scanning": installer.scanning,
                "machine": ControlServer.machineName]
    }

    /// Off the control thread onto the main one (the installer's model is
    /// main-actor; the app's run loop is up in both modes).
    private static func onMain<T>(_ work: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { work() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { work() } }
    }
}
