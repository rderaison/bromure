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
        }
        // npm's cache is the run's own: the home's may hold files cut short
        // by a power-off, and npm then fails on every try.
        let script = """
        export PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.grok/bin:$HOME/.cargo/bin:$HOME/.bun/bin:$PATH"
        tmp=$(mktemp -d) || exit 1
        trap 'rm -rf "$tmp"' EXIT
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

/// One update of every workspace: what the window shows.
@MainActor @Observable
final class AgentUpdateModel {
    struct AgentRow: Identifiable, Equatable {
        enum Phase: Equatable {
            case waiting, updating
            case done(before: String?, after: String)
            case failed(String)
        }
        let tool: Profile.Tool
        var phase = Phase.waiting
        var id: String { tool.rawValue }
    }
    struct Row: Identifiable, Equatable {
        enum Phase: Equatable { case queued, starting, updating, restarting, finished, failed(String), skipped }
        let id: UUID
        let name: String
        let accentHex: String
        var phase = Phase.queued
        var agents: [AgentRow] = []
        var restarted = 0
        /// Agents to restart once they're idle.
        var pending = 0
        var failed: Bool {
            if case .failed = phase { return true }
            return agents.contains { if case .failed = $0.phase { return true } else { return false } }
        }
    }
    var rows: [Row] = []
    var running = false
    var cancelled = false
    /// Why what's shown may be out of date, or never began (a server's update).
    var note: String?

    func edit(_ id: UUID, _ change: (inout Row) -> Void) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        change(&rows[i])
    }

    // MARK: Over the wire (POST /agent-update): a client's window shows its server's update.

    var snapshot: [String: Any] {
        ["running": running, "cancelled": cancelled, "rows": rows.map(\.wire)]
    }

    /// Show a server's answer; false when it isn't one.
    func apply(_ o: [String: Any]) -> Bool {
        guard let running = o["running"] as? Bool, let rows = o["rows"] as? [[String: Any]] else { return false }
        self.running = running
        cancelled = o["cancelled"] as? Bool ?? false
        self.rows = rows.compactMap(Row.init(wire:))
        return true
    }
}

extension AgentUpdateModel.AgentRow {
    var wire: [String: Any] {
        var o: [String: Any] = ["tool": tool.rawValue]
        switch phase {
        case .waiting: o["phase"] = "waiting"
        case .updating: o["phase"] = "updating"
        case .done(let before, let after): o["phase"] = "done"; o["before"] = before; o["after"] = after
        case .failed(let why): o["phase"] = "failed"; o["why"] = why
        }
        return o
    }

    /// nil for an agent this build doesn't know.
    init?(wire o: [String: Any]) {
        guard let tool = (o["tool"] as? String).flatMap(Profile.Tool.init(rawValue:)) else { return nil }
        self.init(tool: tool)
        switch o["phase"] as? String {
        case "updating": phase = .updating
        case "done": phase = .done(before: o["before"] as? String, after: o["after"] as? String ?? "")
        case "failed": phase = .failed(o["why"] as? String ?? "")
        default: phase = .waiting
        }
    }
}

extension AgentUpdateModel.Row {
    var wire: [String: Any] {
        var o: [String: Any] = ["id": id.uuidString, "name": name, "color": accentHex, "agents": agents.map(\.wire),
                                "restarted": restarted, "pending": pending]
        switch phase {
        case .queued: o["phase"] = "queued"
        case .starting: o["phase"] = "starting"
        case .updating: o["phase"] = "updating"
        case .restarting: o["phase"] = "restarting"
        case .finished: o["phase"] = "finished"
        case .skipped: o["phase"] = "skipped"
        case .failed(let why): o["phase"] = "failed"; o["why"] = why
        }
        return o
    }

    init?(wire o: [String: Any]) {
        guard let id = (o["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.init(id: id, name: o["name"] as? String ?? "", accentHex: o["color"] as? String ?? "")
        agents = (o["agents"] as? [[String: Any]] ?? []).compactMap(AgentUpdateModel.AgentRow.init(wire:))
        restarted = o["restarted"] as? Int ?? 0
        pending = o["pending"] as? Int ?? 0
        switch o["phase"] as? String {
        case "starting": phase = .starting
        case "updating": phase = .updating
        case "restarting": phase = .restarting
        case "finished": phase = .finished
        case "skipped": phase = .skipped
        case "failed": phase = .failed(o["why"] as? String ?? "")
        default: phase = .queued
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
    /// Put a workspace started for the update back as it was.
    func agentUpdateStop(_ id: Profile.ID, suspend: Bool) async
}

@MainActor
final class AgentUpdater {
    /// Running workspaces updated at the same time. Stopped ones are booted
    /// one by one: each takes its full memory while it's up.
    static let parallel = 3
    private static let pendingKey = "agentUpdate.pendingRestarts"

    let model = AgentUpdateModel()
    private unowned let app: any AgentUpdateHost
    private var watcher: Task<Void, Never>?
    /// Sessions being stopped and started again right now.
    private var restarting: Set<UUID> = []
    /// Sessions whose terminal holds a message the user hasn't sent.
    private var drafting: Set<UUID> = []
    /// Workspaces being updated: Memory saver leaves them up.
    private(set) var updating: Set<UUID> = []

    init(app: any AgentUpdateHost) {
        self.app = app
        if !pending.isEmpty { watchPending() }   // from before the app quit
    }

    private var pending: Set<UUID> {
        get { Set((UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? []).compactMap(UUID.init)) }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue.map(\.uuidString).sorted(), forKey: Self.pendingKey) }
    }

    /// Update every workspace, or only `ids` (a retry).
    func start(_ ids: [UUID]? = nil) {
        guard !model.running else { return }
        let targets = app.agentUpdateTargets().filter { ids?.contains($0.id) ?? true }
        let isUp = { (p: Profile) in self.app.agentUpdateIsUp(p.id) }
        let ordered = targets.filter(isUp) + targets.filter { !isUp($0) }
        let fresh = ordered.map { AgentUpdateModel.Row(id: $0.id, name: $0.name, accentHex: $0.color.hexInUI) }
        if ids == nil { model.rows = fresh } else { for r in fresh { model.edit(r.id) { $0 = r } } }
        model.running = true
        model.cancelled = false
        let up = targets.filter(isUp).map(\.id), off = targets.filter { !isUp($0) }.map(\.id)
        Task {
            await withTaskGroup(of: Void.self) { group in
                var next = up.makeIterator()
                for _ in 0..<Self.parallel { if let id = next.next() { group.addTask { await self.update(id) } } }
                while await group.next() != nil { if let id = next.next() { group.addTask { await self.update(id) } } }
            }
            for id in off { await update(id) }
            model.running = false
        }
    }

    func cancel() { model.cancelled = true }

    /// POST /agent-update, from a client's window: {action: start | stop |
    /// status, workspaces?: [id]}, answered with where the update stands.
    func handle(_ body: [String: Any]) -> (Int, [String: Any]) {
        switch body["action"] as? String {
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
            start(ids)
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
        // Oh My Pi can run on any provider, so it always counts as ready:
        // only where it was chosen or used.
        let chosen = Set(profile.allToolSpecs.map(\.tool))
            .union(app.agentSessionStore.sessions.filter { $0.profileID == id && !$0.isDeleted }.map(\.tool))
        let inUse = chosen.union(app.agentUpdateReadyTools(profile).filter { $0 != .omp })
        let tools = Profile.Tool.allCases.filter(inUse.contains)
        model.edit(id) { $0.phase = .updating; $0.agents = tools.map { .init(tool: $0) } }
        var updated: Set<Profile.Tool> = []
        for tool in tools where !model.cancelled {
            set(id, tool, .updating)
            do {
                let out = try await app.guestExec(profileID: id, command: AgentUpdate.command(for: tool), timeout: 900)
                guard let v = AgentUpdate.versions(in: out) else { throw GuestExecError.connectionFailed }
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
        model.edit(id) { $0.phase = .restarting; $0.pending = toRestart.count }
        pending.formUnion(toRestart)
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

    private static func reason(_ error: Error) -> String {
        if case GuestExecError.commandFailed(_, let stderr) = error,
           let last = stderr.split(separator: "\n").last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            return String(last.prefix(200))
        }
        return NSLocalizedString("The workspace stopped answering.", comment: "agent update")
    }

    func readiness(_ id: UUID) -> AgentUpdate.Readiness {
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
            while let self, !self.pending.isEmpty {
                for id in self.pending where !self.restarting.contains(id) {
                    switch self.readiness(id) {
                    case .gone: self.finish(id, restarted: false)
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

    private func finish(_ id: UUID, restarted: Bool) {
        pending.remove(id)
        guard let pid = app.agentSessionStore.session(id)?.profileID else { return }
        model.edit(pid) { $0.pending = max(0, $0.pending - 1); if restarted { $0.restarted += 1 } }
    }
}
