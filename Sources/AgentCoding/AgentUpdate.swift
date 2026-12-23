import Foundation
import Observation

// Update the coding agents of every workspace in one go: each one is
// reinstalled in the workspace's home folder (its image's copies are root's),
// then every running agent restarts in its tab, with its conversation, once
// it's idle -- a running agent keeps the version, and the models, it began with.

/// What one update runs in a workspace, and what it answers. Pure.
enum AgentUpdate {
    /// Reinstall `tool` in the workspace's home. npm releases, and Claude
    /// Code's, are the newest at least 12 h old (project policy). A new
    /// version that doesn't start is taken back out, for the one before it.
    /// Prints "bromure-agent <version before> <version after>"; on a failure,
    /// why on stderr.
    static func command(for tool: Profile.Tool) -> String {
        let install: String, undo: String
        func npm(_ package: String, then more: String = "") -> (String, String) {
            ("npm install -g --before=\"$cut\" \(package)" + more, "npm install -g \"\(package)@$before\"")
        }
        switch tool {
        case .claude:
            // Its native build, where `claude update` puts it, by version:
            // the `stable` channel trails by days, and with it new models.
            install = """
            v=$(npm view @anthropic-ai/claude-code time dist-tags --json | node -e '\(pickVersionJS)')
            case "$v" in [0-9]*.[0-9]*.[0-9]*) ;; *) echo "error: no Claude Code release at least 12 hours old was found"; false ;; esac
            newer "$before" "$v" && exit 0
            claude install "$v" || npm install -g --before="$cut" "@anthropic-ai/claude-code@$v"
            """
            undo = "if [ -n \"$link\" ]; then ln -sfn \"$link\" ~/.local/bin/claude; else rm -f ~/.local/bin/claude; fi"
        case .codex: (install, undo) = npm("@openai/codex")
        case .kimi: (install, undo) = npm("@moonshot-ai/kimi-code")
        case .omp:
            // A new omp may need a newer bun than the image's.
            (install, undo) = npm("@oh-my-pi/pi-coding-agent",
                                  then: "\nomp --version || curl -fsSL https://bun.sh/install | bash")
        case .grok: (install, undo) = ("curl -fsSL https://x.ai/cli/install.sh | bash", ":")
        case .hermes:
            // As the shell's `hermes update`: the image's copy is root's, so
            // the user's own takes over; that one updates itself.
            install = """
            case "$(readlink -f "$(command -v hermes)" 2>/dev/null)" in
                "$HOME"/*) hermes update ;;
                *) curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --non-interactive --skip-browser --skip-computer-use ;;
            esac
            """
            undo = ":"
        case .muse:
            // As the shell's `muse update`: Meta's installer, for this user
            // alone (the image's /opt/muse is root's). It leaves a launcher
            // and `muse-bin-<version>`, and deletes the version before: a
            // hard link (half a gigabyte) keeps that one until the new one has started.
            install = """
            mkdir -p "$keep"
            for f in ~/.local/bin/muse ~/.local/bin/muse-bin-* ~/.local/bin/.muse-*; do
                [ -f "$f" ] || continue
                case "$f" in */muse-bin-*) ln "$f" "$keep/" ;; *) cp -p "$f" "$keep/" ;; esac
            done
            curl -fsSL https://dev.meta.ai/install.sh | MUSE_UPGRADE_MODE=1 bash
            """
            undo = "rm -f ~/.local/bin/muse ~/.local/bin/muse-bin-* ~/.local/bin/.muse-*; "
                + "find \"$keep\" -type f -exec mv -f {} ~/.local/bin/ \\;"
        }
        // npm's cache is the run's own: the home's may hold files cut short
        // by a power-off, and npm then fails on every try.
        let script = """
        export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.grok/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
        tmp=$(mktemp -d) || exit 1
        keep=~/.local/bin/.bromure-\(tool.rawValue)-before; rm -rf "$keep"
        trap 'rm -rf "$tmp" "$keep"' EXIT
        export npm_config_cache="$tmp/npm" npm_config_fund=false npm_config_update_notifier=false
        mkdir -p ~/.cache; log=~/.cache/bromure-agent-update-\(tool.rawValue).log; : > "$log"
        ver() { timeout 40 \(tool.rawValue) --version 2>>"$log" </dev/null | grep -oE '[0-9]+([.][0-9]+)+' | head -1; }
        newer() { [ -n "$1" ] && [ "$(printf '%s\\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]; }
        link=$(readlink ~/.local/bin/\(tool.rawValue))
        before=$(ver)
        cut=$(date -u -d '12 hours ago' +%Y-%m-%dT%H:%M:%SZ) || exit 1
        install() (
        set -e -o pipefail
        \(install)
        )
        install >>"$log" 2>&1 </dev/null
        rc=$?
        hash -r
        after=$(ver)
        if [ -z "$after" ] && [ -n "$before" ]; then
            why=$(tail -n 40 "$log")
            { \(undo); } >/dev/null 2>&1 </dev/null
        elif [ "$after" != "$before" ] && newer "$before" "$after"; then
            # Newer than 12 hours, and already here: it stays.
            { \(undo); } >>"$log" 2>&1 </dev/null
            hash -r; after=$(ver)
        fi
        if [ "$rc" -ne 0 ] || [ -z "$after" ]; then
            [ -n "${why:-}" ] || why=$(tail -n 40 "$log")
            said=$(printf '%s\n' "$why" | grep -iE 'error|fail|denied|refused|not found|no space' | grep -v 'complete log' | tail -n 1)
            printf '%s\n' "${said:-$(printf '%s\n' "$why" | tail -n 1)}" >&2
            exit 1
        fi
        echo "bromure-agent ${before:--} $after"
        """
        return "bash -c " + quoted(script)
    }

    /// npm's own `--before` choice: `latest` when it's old enough, else the
    /// highest release that is.
    static let pickVersionJS = #"let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const j=JSON.parse(s),t=j.time||{},l=(j["dist-tags"]||{}).latest,c=Date.now()-432e5,ok=v=>t[v]&&Date.parse(t[v])<=c,n=v=>v.split(".").map(Number);if(ok(l))return console.log(l);console.log(Object.keys(t).filter(v=>/^\d+\.\d+\.\d+$/.test(v)&&ok(v)).sort((a,b)=>{a=n(a);b=n(b);return a[0]-b[0]||a[1]-b[1]||a[2]-b[2]}).pop()||"")})"#

    static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// The versions a run printed; `before` nil when there was none.
    static func versions(in out: String) -> (before: String?, after: String)? {
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("bromure-agent ") }) else { return nil }
        let w = line.split(separator: " ")
        guard w.count == 3 else { return nil }
        return (w[1] == "-" ? nil : String(w[1]), String(w[2]))
    }

    enum Readiness: Equatable {
        /// Idle at its prompt: restart now.
        case ready
        /// Mid-turn, or a question of its waits for the user.
        case working, asking
        /// Its workspace is off or not reporting: it can't be told.
        case unreachable
        /// Nothing runs there any more: its next start is the new version.
        case gone
    }

    /// Whether `s`'s agent can be stopped without losing anything.
    static func readiness(_ s: AgentSession?, workspaceUp: Bool, status: AgentStatus?) -> Readiness {
        guard let s, s.windowIndex != nil, s.endedAt == nil, !s.isArchived, !s.isDeleted,
              s.needsSignIn == nil, s.agentAlive != false else { return .gone }
        guard workspaceUp, let status else { return .unreachable }
        if s.isLaunching { return .working }
        switch status {
        case .working: return .working
        case .needsInput: return .asking
        case .done: return .ready
        }
    }
}

/// The machine whose workspaces are updated: this app, or a Linux server.
@MainActor
protocol AgentUpdateHost: AgentSessionHost {
    var agentSessionStore: AgentSessionStore { get }
    var agentSessionEngine: AgentSessionEngine { get }
    /// Its own lasting workspaces: no automation clones, attached Macs or
    /// cluster machines.
    func agentUpdateTargets() -> [Profile]
    /// Whether the workspace's VM is up now.
    func agentUpdateIsUp(_ id: Profile.ID) -> Bool
    /// The agents signed in and ready to run there.
    func agentUpdateReadyTools(_ p: Profile) -> [Profile.Tool]
    func workspaceOpenElsewhere(_ id: Profile.ID) -> Bool
    func hasSuspendedState(_ profile: Profile) -> Bool
    /// The native machines attached here (Bromure Sidecar), connected or not.
    func agentUpdateMachines() -> [AttachedMachine]
    /// Put a workspace started for the update back as it was.
    func agentUpdateStop(_ id: Profile.ID, suspend: Bool) async
}

@MainActor
final class AgentUpdater {
    /// Running workspaces updated at the same time. Stopped ones are booted
    /// one by one: each takes its full memory while it's up.
    static let parallel = 3
    private static let pendingKey = "agentUpdate.pendingRestarts"
    private static let pendingMachinesKey = "agentUpdate.pendingMachineRestarts"

    let model = AgentUpdateModel()
    private unowned let app: any AgentUpdateHost
    private var watcher: Task<Void, Never>?
    /// Sessions being stopped and started again right now.
    private var restarting: Set<UUID> = []
    /// Machine sessions not in their machine's list at the last look.
    private var missing: Set<UUID> = []
    /// The agents this update is for; nil: every one.
    private var only: Set<Profile.Tool>?
    private var absences = MachineAbsences()
    /// Restarts a machine didn't answer: when each had last been resumed.
    private var unanswered: [UUID: Date?] = [:]
    /// Sessions whose terminal holds a message the user hasn't sent.
    private var drafting: Set<UUID> = []
    /// Workspaces being updated: Memory saver leaves them up.
    private(set) var updating: Set<UUID> = []

    init(app: any AgentUpdateHost) {
        self.app = app
        if !pending.isEmpty || !pendingMachines.isEmpty { watchPending() }   // from before the app quit
    }

    private var pending: Set<UUID> {
        get { Set((UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? []).compactMap(UUID.init)) }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue.map(\.uuidString).sorted(), forKey: Self.pendingKey) }
    }

    /// The same for sessions on native machines: session -> machine.
    private var pendingMachines: [UUID: UUID] {
        get {
            Dictionary(uniqueKeysWithValues: (UserDefaults.standard.dictionary(forKey: Self.pendingMachinesKey) as? [String: String] ?? [:])
                .compactMap { k, v in UUID(uuidString: k).flatMap { key in UUID(uuidString: v).map { (key, $0) } } })
        }
        set {
            UserDefaults.standard.set(newValue.isEmpty ? nil : Dictionary(uniqueKeysWithValues: newValue.map { ($0.uuidString, $1.uuidString) }),
                                      forKey: Self.pendingMachinesKey)
        }
    }

    /// The agents a workspace is set up for or has used. Oh My Pi can run on
    /// any provider, so it always counts as ready: only where it was chosen.
    private func toolsInUse(_ p: Profile) -> [Profile.Tool] {
        let chosen = Set(p.allToolSpecs.map(\.tool))
            .union(app.agentSessionStore.sessions.filter { $0.profileID == p.id && !$0.isDeleted }.map(\.tool))
        let inUse = chosen.union(app.agentUpdateReadyTools(p).filter { $0 != .omp })
        return Profile.Tool.allCases.filter(inUse.contains)
    }

    /// What an update could cover: nothing starts, no workspace boots.
    func plan() async -> [AgentUpdateModel.Row] {
        let vms = app.agentUpdateTargets().map { p in
            AgentUpdateModel.Row(id: p.id, name: p.name, accentHex: p.color.hexInUI, agents: toolsInUse(p).map { .init(tool: $0) },
                                 power: app.agentUpdateIsUp(p.id) ? .on : app.hasSuspendedState(p) ? .suspended : .off)
        }
        let machines = app.agentUpdateMachines()
        let asked = machines.map { m in Task { m.connected ? await m.control("GET", "/agents", nil, timeout: 8) : nil } }
        var native: [AgentUpdateModel.Row] = []
        for (m, ask) in zip(machines, asked) {
            let tools = MachineAgentUpdate.installed(await ask.value)
                ?? Profile.Tool.allCases.filter(Set(m.sessionStore.sessions.map(\.tool)).contains)
            native.append(.init(id: m.id, name: m.name, accentHex: m.accentHex, agents: tools.map { .init(tool: $0) },
                                power: m.connected ? .on : .offline))
        }
        return (vms + native).filter { !$0.agents.isEmpty }
    }

    /// Update every workspace and attached machine, or only `ids`; every
    /// agent there, or only `tools`.
    func start(_ ids: [UUID]? = nil, tools: Set<Profile.Tool>? = nil) {
        guard !model.running else { return }
        only = tools
        let targets = app.agentUpdateTargets().filter { p in
            (ids?.contains(p.id) ?? true) && (tools.map { !$0.isDisjoint(with: toolsInUse(p)) } ?? true)
        }
        let attached = app.agentUpdateMachines()
        let machines = attached.filter { ids?.contains($0.id) ?? true }
        let isUp = { (p: Profile) in self.app.agentUpdateIsUp(p.id) }
        let ordered = targets.filter(isUp) + targets.filter { !isUp($0) }
        let fresh = ordered.map { AgentUpdateModel.Row(id: $0.id, name: $0.name, accentHex: $0.color.hexInUI) }
            + machines.map { AgentUpdateModel.Row(id: $0.id, name: $0.name, accentHex: $0.accentHex) }
        // The failed ones again keep the others' rows.
        let again = ids?.allSatisfy { id in model.rows.contains { $0.id == id && $0.failed } } ?? false
        if !again { model.rows = fresh } else {
            for r in fresh {
                model.edit(r.id) { $0 = r }
            }
        }
        model.running = true
        model.cancelled = false
        let up = targets.filter(isUp).map(\.id), off = targets.filter { !isUp($0) }.map(\.id)
        Task {
            // Each on hardware of its own: all at once, beside the VMs.
            let native = Task { await withTaskGroup(of: Void.self) { g in for m in machines { g.addTask { await self.updateMachine(m) } } } }
            await withTaskGroup(of: Void.self) { group in
                var next = up.makeIterator()
                for _ in 0..<Self.parallel { if let id = next.next() { group.addTask { await self.update(id) } } }
                while await group.next() != nil { if let id = next.next() { group.addTask { await self.update(id) } } }
            }
            for id in off { await update(id) }
            await native.value
            model.running = false
        }
    }

    func cancel() { model.cancelled = true }

    /// POST /agent-update, from a client's window: {action: plan | start |
    /// stop | status, workspaces?: [id], tools?: [agent]}, answered with where
    /// the update stands; a plan, with what it could cover.
    func handle(_ body: [String: Any]) async -> (Int, [String: Any]) {
        switch body["action"] as? String {
        case "plan" where !model.running:
            let rows = await plan()
            if model.running { break }   // started meanwhile
            return (200, ["running": false, "cancelled": false, "plan": true, "rows": rows.map(\.wire)])
        case "plan": break
        case "status": break
        case "stop": if model.running { cancel() }
        case "start":
            var ids: [UUID]?
            if let raw = body["workspaces"] {
                guard let list = raw as? [String] else { return (400, ["error": "workspaces must be a list of ids"]) }
                let known = list.compactMap(UUID.init(uuidString:))
                guard !known.isEmpty, known.count == list.count else { return (400, ["error": "Bad workspace id"]) }
                ids = known
            }
            var tools: Set<Profile.Tool>?
            if let raw = body["tools"] {
                let known = (raw as? [String] ?? []).compactMap(Profile.Tool.init(rawValue:))
                guard !known.isEmpty, known.count == (raw as? [String])?.count else { return (400, ["error": "Bad tools"]) }
                tools = Set(known)
            }
            start(ids, tools: tools)
        default: return (400, ["error": "unknown action"])
        }
        return (200, model.snapshot)
    }

    private func update(_ id: UUID) async {
        guard !model.cancelled, let profile = app.profile(for: id) else {
            model.edit(id) { $0.phase = .skipped }
            return
        }
        guard !app.workspaceOpenElsewhere(id) else {
            model.edit(id) { $0.phase = .failed(NSLocalizedString("Open in another copy of Bromure.", comment: "agent update")) }
            return
        }
        updating.insert(id)
        defer { updating.remove(id) }
        let wasUp = app.agentUpdateIsUp(id)
        let wasSuspended = app.hasSuspendedState(profile)
        let began = Date()
        if !wasUp { model.edit(id) { $0.phase = .starting } }
        guard await app.agentSessionEngine.ensureUp(id, quietly: true) else {
            let why = app.unattendedLaunchRefusal(id)
                ?? NSLocalizedString("The workspace did not start in time", comment: "session resume")
            model.edit(id) { $0.phase = .failed(why) }
            return
        }
        let tools = toolsInUse(profile).filter { only?.contains($0) ?? true }
        model.edit(id) { $0.phase = .updating; $0.agents = tools.map { .init(tool: $0) } }
        var updated: Set<Profile.Tool> = []
        for tool in tools where !model.cancelled {
            set(id, tool, .updating)
            do {
                let out = try await app.guestExec(profileID: id, command: AgentUpdate.command(for: tool), timeout: 900)
                guard let v = AgentUpdate.versions(in: out) else { throw GuestExecError.commandFailed(exitCode: 1, stderr: "") }
                set(id, tool, .done(before: v.before, after: v.after))
                updated.insert(tool)
                BACDebug.log("agent-update", "\(profile.name): \(tool.rawValue) \(v.before ?? "none") -> \(v.after)")
            } catch {
                set(id, tool, .failed(Self.reason(error)))
                BACDebug.log("agent-update", "\(profile.name): \(tool.rawValue) failed: \(error)")
            }
        }
        // Every running one, its version changed or not: it may have begun
        // before an earlier update.
        let toRestart = Set(liveSessions(id).filter { updated.contains($0.tool) }.map(\.id))
        pending.formUnion(toRestart)
        // With what an earlier update still owes there.
        let owed = pending.filter { app.agentSessionStore.session($0)?.profileID == id }.count
        model.edit(id) { $0.phase = .restarting; $0.pending = owed }
        watchPending()
        if !wasUp {
            // Put back as it was, once nothing in it is at work. An agent
            // with a question open or a message half typed keeps it, and
            // restarts another day; so does one that doesn't report.
            let patience = Date().addingTimeInterval(90)
            while pending.contains(where: {
                guard toRestart.contains($0) else { return false }
                switch readiness($0) {
                case .working: return true
                case .ready, .unreachable: return !drafting.contains($0) && Date() < patience
                case .asking, .gone: return false
                }
            }) {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            await settle(toRestart)
            let used = app.agentSessionStore.sessions.contains {
                $0.profileID == id && !toRestart.contains($0.id) && max($0.createdAt, $0.resumedAt ?? .distantPast) > began
                    && $0.isLaunching
            }
            if !used { await app.agentUpdateStop(id, suspend: wasSuspended) }
        }
        model.edit(id) { $0.phase = .finished }
    }

    /// A native machine: its makers' installers, run by its Sidecar.
    private func updateMachine(_ m: AttachedMachine) async {
        let id = m.id
        guard !model.cancelled else { model.edit(id) { $0.phase = .skipped }; return }
        guard m.connected else {
            model.edit(id) { $0.phase = .failed(NSLocalizedString("Not connected", comment: "")) }
            return
        }
        model.edit(id) { $0.phase = .updating }
        let result = await MachineAgentUpdate.run(
            call: { [weak m] method, path, body in await m?.control(method, path, body, timeout: 30) },
            begin: { tools in self.model.edit(id) { $0.agents = tools.map { .init(tool: $0) } } },
            show: { tool, phase in
                self.set(id, tool, phase)
                BACDebug.log("agent-update", "\(m.name): \(tool.rawValue) \(phase)")
            },
            cancelled: { self.model.cancelled }, only: only)
        switch result {
        case .failure(let e): model.edit(id) { $0.phase = .failed(e.message) }
        case .success(let updated):
            let live = m.sessionStore.sessions.filter {
                updated.contains($0.tool) && AgentUpdate.readiness($0, workspaceUp: true, status: .done) != .gone
            }
            let known = live.filter(MachineAgentUpdate.canRestart)
            for s in known { pendingMachines[s.id] = id }
            let owed = pendingMachines.values.filter { $0 == id }.count
            // None of the chosen agents is there after all.
            if only != nil, !model.cancelled { model.rows.removeAll { $0.id == id && $0.agents.isEmpty } }
            model.edit(id) { $0.phase = model.cancelled && updated.isEmpty && !$0.failed ? .skipped : .finished; $0.pending = owed; $0.manual = live.count - known.count; $0.restarted = 0 }
            watchPending()
        }
    }

    /// Wait (a minute at most) for the restarted agents to be up again, so a
    /// suspended workspace is saved with them running.
    private func settle(_ ids: Set<UUID>) async {
        for _ in 0..<30 where ids.contains(where: { app.agentSessionStore.session($0).map { $0.windowIndex != nil && $0.agentAlive == nil } ?? false }) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func set(_ id: UUID, _ tool: Profile.Tool, _ phase: AgentUpdateModel.AgentRow.Phase) {
        model.edit(id) { r in
            if let i = r.agents.firstIndex(where: { $0.tool == tool }) { r.agents[i].phase = phase }
        }
    }

    private func liveSessions(_ id: UUID) -> [AgentSession] {
        app.agentSessionStore.sessions.filter {
            $0.profileID == id && AgentUpdate.readiness($0, workspaceUp: true, status: .done) != .gone
        }
    }

    static func reason(_ error: Error) -> String {
        if case GuestExecError.commandFailed(_, let stderr) = error {
            // Nothing said: the agent doesn't answer --version.
            return stderr.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map { String($0.prefix(200)) }
                ?? NSLocalizedString("The installed version doesn’t start.", comment: "agent update")
        }
        return NSLocalizedString("The workspace stopped answering.", comment: "agent update")
    }

    func readiness(_ id: UUID) -> AgentUpdate.Readiness {
        if let machine = pendingMachines[id] {
            guard let m = app.agentUpdateMachines().first(where: { $0.id == machine }), m.connected else { return .unreachable }
            let s = m.sessionStore.session(id)
            return AgentUpdate.readiness(s, workspaceUp: true, status: s?.windowIndex.flatMap { m.hostTabStatus(window: $0) })
        }
        let s = app.agentSessionStore.session(id)
        var status: AgentStatus?
        if let s, let w = s.windowIndex, let tabs = app.tabsModel(for: s.profileID), tabs.rosterLive {
            status = tabs.tabs.first { $0.index == w }?.agentStatus
        }
        // Not workspaceUp: a Linux server doesn't answer that one.
        let up = s.map { app.agentUpdateIsUp($0.profileID) && !app.workspaceStopping($0.profileID) } ?? false
        return AgentUpdate.readiness(s, workspaceUp: up, status: status)
    }

    /// Restart the pending agents as each comes to rest: mid-turn, nothing is
    /// cut off, and what the user is typing in the terminal stays.
    private func watchPending() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            while let self, !self.pending.isEmpty || !self.pendingMachines.isEmpty {
                let owed = self.pendingMachines
                if !owed.isEmpty {
                    let left = self.absences.left(of: Set(owed.values), attached: Set(self.app.agentUpdateMachines().map(\.id)))
                    for (id, m) in owed where left.contains(m) && !self.restarting.contains(id) { self.finish(id, restarted: false) }
                }
                for id in self.pending.union(self.pendingMachines.keys) where !self.restarting.contains(id) {
                    let now = self.readiness(id)
                    let onMachine = self.pendingMachines[id] != nil
                    if now != .gone { self.missing.remove(id) }
                    switch now {
                    // A machine just back lists its sessions a moment later.
                    case .gone where onMachine && self.missing.insert(id).inserted: break
                    case .gone: self.finish(id, restarted: false)
                    case .ready where onMachine: self.restartOnMachine(id)
                    case .ready: self.restart(id)
                    case .working, .asking, .unreachable: break
                    }
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            self?.watcher = nil
        }
    }

    private func restart(_ id: UUID) {
        guard let s = app.agentSessionStore.session(id) else { return }
        restarting.insert(id)
        Task {
            defer { restarting.remove(id) }
            if let target = AgentSessionEngine.paneTarget(s),
               await CodingTaskEngine.userDraft(in: target, besides: "", exec: { [app] in
                   try? await app.guestExec(profileID: s.profileID, command: $0, timeout: 10)
               }) { drafting.insert(id); return }
            drafting.remove(id)
            guard readiness(id) == .ready else { return }
            if await app.agentSessionEngine.restartInPlace(s) { finish(id, restarted: true) }
        }
    }

    /// The Sidecar closes the agent and starts it again on its conversation;
    /// it looks once more that the agent is idle.
    private func restartOnMachine(_ id: UUID) {
        guard let machine = pendingMachines[id], let m = app.agentUpdateMachines().first(where: { $0.id == machine }),
              let s = m.sessionStore.session(id) else { return }
        if let before = unanswered[id], before != s.resumedAt { finish(id, restarted: true); return }
        restarting.insert(id)
        Task {
            defer { restarting.remove(id) }
            if let target = AgentSessionEngine.paneTarget(s, onMachine: true),
               await CodingTaskEngine.userDraft(in: target, besides: "", exec: { try? await m.hostExec($0, timeout: 20) }) { return }
            guard readiness(id) == .ready else { return }
            let r = await m.control("POST", "/agent-sessions/\(id.uuidString)/restart", ["ifIdle": true], timeout: 60)
            switch r?.status {
            case nil: unanswered[id] = .some(s.resumedAt)
            case 200: finish(id, restarted: true)
            case 409: break   // at work after all
            default:
                BACDebug.log("agent-update", "\(m.name): “\(s.title)” didn't restart: \(r?.json["error"] ?? "")")
                finish(id, restarted: false)
                model.edit(machine) { $0.manual += 1 }
            }
        }
    }

    private func finish(_ id: UUID, restarted: Bool) {
        pending.remove(id)
        let machine = pendingMachines.removeValue(forKey: id)
        missing.remove(id); unanswered[id] = nil
        guard let pid = machine ?? app.agentSessionStore.session(id)?.profileID else { return }
        model.edit(pid) { $0.pending = max(0, $0.pending - 1); if restarted { $0.restarted += 1 } }
    }
}

/// Which machines have left for good. The list of attached ones is empty
/// until each dials in again after this server starts, and one updating its
/// Sidecar leaves it for a moment: only a day away counts.
struct MachineAbsences {
    static let limit: TimeInterval = 24 * 3600
    private var since: [UUID: Date] = [:]

    mutating func left(of owed: Set<UUID>, attached: Set<UUID>, now: Date = Date()) -> Set<UUID> {
        since = since.filter { owed.contains($0.key) && !attached.contains($0.key) }
        for m in owed.subtracting(attached) where since[m] == nil { since[m] = now }
        return Set(since.filter { now.timeIntervalSince($0.value) >= Self.limit }.keys)
    }
}

/// The agents of a native machine, updated through its Sidecar's own API
/// (GET /agents, POST /agents/install). It takes no decision about sessions.
@MainActor
enum MachineAgentUpdate {
    typealias Call = @MainActor (_ method: String, _ path: String, _ body: [String: Any]?) async -> (status: Int, json: [String: Any])?
    struct Failure: Error, Equatable { let message: String }

    /// Whether the machine knows when this session is idle, and which
    /// conversation to bring back. Both come from the agent's hooks, which
    /// not every agent has there: without them one hard at work reads as
    /// idle, and a restart would send its first message again.
    static func canRestart(_ s: AgentSession) -> Bool {
        s.agentTranscriptID?.isEmpty == false && s.replies != 0
    }

    /// The agents a GET /agents answer says are there; nil when it doesn't.
    static func installed(_ r: (status: Int, json: [String: Any])?) -> [Profile.Tool]? {
        guard let r, r.status == 200, let list = r.json["agents"] as? [[String: Any]],
              !list.contains(where: { $0["phase"] as? String == "unknown" }) else { return nil }
        let have = Set(list.filter { $0["phase"] as? String == "installed" }.compactMap { ($0["id"] as? String).flatMap(Profile.Tool.init(rawValue:)) })
        return Profile.Tool.allCases.filter(have.contains)
    }

    private struct Agent { let tool: Profile.Tool; let phase: String; let version: String?; let error: String? }

    /// Install the newest version of every agent the machine has, one after
    /// another. Answers the ones that made it.
    static func run(call: Call, begin: ([Profile.Tool]) -> Void, show: (Profile.Tool, AgentUpdateModel.AgentRow.Phase) -> Void,
                    cancelled: () -> Bool, only: Set<Profile.Tool>? = nil, every: Double = 1, patience: Int = 90) async -> Result<Set<Profile.Tool>, Failure> {
        let silent = Failure(message: NSLocalizedString("The workspace stopped answering.", comment: "agent update"))
        func pause() async { try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000)) }
        /// The list once `done` says so; nil after `patience` silent tries.
        func list(until done: ([Agent], _ busy: Bool, _ scanning: Bool) -> Bool, tries: Int) async -> Result<[Agent], Failure> {
            var misses = 0
            for _ in 0..<tries {
                if let r = await call("GET", "/agents", nil) {
                    guard r.status == 200, let raw = r.json["agents"] as? [[String: Any]] else {
                        return .failure(Failure(message: NSLocalizedString("Update Bromure Sidecar on this machine first.", comment: "agent update")))
                    }
                    misses = 0
                    let agents = raw.compactMap { d -> Agent? in
                        guard let tool = (d["id"] as? String).flatMap(Profile.Tool.init(rawValue:)) else { return nil }
                        return Agent(tool: tool, phase: d["phase"] as? String ?? "", version: d["version"] as? String, error: d["error"] as? String)
                    }
                    if done(agents, r.json["busy"] as? Bool ?? false, r.json["scanning"] as? Bool ?? false) { return .success(agents) }
                } else {
                    misses += 1
                    if misses >= patience { return .failure(silent) }
                }
                await pause()
            }
            return .failure(silent)
        }

        let found: [Agent]
        // Someone may be installing there already: that one first.
        switch await list(until: { a, busy, scanning in cancelled() || !busy && !scanning && !a.contains { $0.phase == "unknown" } }, tries: 1200) {
        case .failure(let e): return .failure(e)
        case .success(let a): found = a.filter { $0.phase == "installed" && only?.contains($0.tool) ?? true }
        }
        begin(found.map(\.tool))
        var updated: Set<Profile.Tool> = []
        for agent in found where !cancelled() {
            let tool = agent.tool
            show(tool, .updating)
            var started = false
            for _ in 0..<1200 where !started {
                guard let r = await call("POST", "/agents/install", ["ids": [tool.rawValue]]) else { break }
                if r.status == 409 {   // another install runs
                    if cancelled() { show(tool, .waiting); return .success(updated) }
                    await pause(); continue
                }
                started = r.status == 200
                break
            }
            guard started else { show(tool, .failed(silent.message)); continue }
            // An installer has 15 minutes there.
            switch await list(until: { a, _, _ in !a.contains { $0.tool == tool && ["queued", "installing"].contains($0.phase) } }, tries: 1200) {
            case .failure(let e): show(tool, .failed(e.message))
            case .success(let a):
                let now = a.first { $0.tool == tool }
                if let now, now.phase == "installed", now.error == nil, let v = now.version {
                    show(tool, .done(before: agent.version, after: v))
                    updated.insert(tool)
                } else {
                    show(tool, .failed(now?.error ?? silent.message))
                }
            }
        }
        return .success(updated)
    }
}
