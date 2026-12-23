import Foundation

/// The command lines agents are started with.
extension SessionEngine {
    // MARK: Launch commands

    /// The agent's command line. Claude gets our hooks through `--settings`
    /// (merged over the user's own settings — theirs are never touched).
    /// `messageWord`: the opening message as one shell word (`launchLine`).
    static func launchCommand(tool: String, messageWord: String?, resume: String?, cloneURL: String?,
                              extraArgs: [String]) -> String {
        var cmd: String
        switch tool {
        case "claude":
            cmd = "claude --settings \(shellQuote(AgentHostPaths.claudeSettings.path))"
                // `=` form: the flag takes several values and would swallow
                // the prompt that follows as another config file.
                + " " + shellQuote("--mcp-config=" + AgentHostPaths.claudeMCPConfig.path)
            if let resume { cmd += resume.isEmpty ? " --continue" : " --resume \(shellQuote(resume))" }
        case "codex":
            cmd = "codex " + codexMCPFlags
            if let resume { cmd += resume.isEmpty ? " resume --last" : " resume \(shellQuote(resume))" }
        case "muse":
            // Both through `__run`, which adds our hooks and MCP servers.
            cmd = "\(shellQuote(AgentHostPaths.stableExecutable)) __run muse"
            if let resume { cmd += resume.isEmpty ? " resume --last" : " resume \(shellQuote(resume))" }
        case "hermes":
            cmd = "\(shellQuote(AgentHostPaths.stableExecutable)) __run hermes chat"
            // Not `--continue`: that reopens the chat this terminal had last,
            // and terminals' names are used again.
            if let resume { cmd += resume.isEmpty ? " --in . --resume latest" : " --resume \(shellQuote(resume))" }
        default:
            cmd = tool
        }
        for f in AgentApprovals.flags(tool) { cmd += " \(shellQuote(f))" }
        for a in extraArgs { cmd += " \(shellQuote(a))" }
        if let messageWord { cmd += tool == "hermes" ? " --query=\(messageWord)" : " \(messageWord)" }
        if let cloneURL {
            let folder = ((cloneURL as NSString).lastPathComponent as NSString).deletingPathExtension
            // `--`: a URL that starts with "-" is never read as an option.
            cmd = "git clone -- \(shellQuote(cloneURL)) && cd \(shellQuote(folder)) && \(cmd)"
        }
        return cmd
    }

    /// Codex's delegation, display and browser MCPs, as per-launch `-c` overrides (the user's
    /// ~/.codex/config.toml is never touched). Codex hands MCP servers a
    /// filtered environment: TMUX + TMUX_PANE must be allow-listed, or the
    /// shim can't say which window it runs in and every call is refused.
    static var codexMCPFlags: String {
        func json(_ v: Any) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data()
            return String(decoding: d, as: UTF8.self)
        }
        let prefix = "mcp_servers.delegation.", display = "mcp_servers.display."
        let browser = "mcp_servers.browser."
        return ([
            prefix + "command=" + json(AgentHostPaths.stableExecutable),
            prefix + "args=" + json(["__mcp-delegation"]),
            prefix + "env_vars=" + json(["TMUX", "TMUX_PANE"]),
            // Agent-to-agent traffic never waits on an approval prompt.
            prefix + "default_tools_approval_mode=" + json("approve"),
            display + "command=" + json(AgentHostPaths.stableExecutable),
            display + "args=" + json(["__mcp-display"]),
            display + "default_tools_approval_mode=" + json("approve"),
            browser + "command=" + json(AgentHostPaths.stableExecutable),
            browser + "args=" + json(["__mcp-browser"]),
        ] + AgentApprovals.codexOverrides().map { $0.key + "=" + json($0.value) }).map { "-c " + shellQuote($0) }.joined(separator: " ")
    }

    /// Run `inner` under the user's interactive login shell (their PATH,
    /// nvm, …), leaving a shell in the tab when the agent exits.
    static func wrap(_ inner: String) -> String {
        let sh = Tmux.userShell
        return "exec \(shellQuote(sh)) -l -i -c \(shellQuote(inner + "; exec \(shellQuote(sh)) -l"))"
    }

    static func title(for message: String, tool: String, cwd: String) -> String {
        let first = message.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !first.isEmpty else { return defaultTitle(tool: tool, cwd: cwd) }
        return first.count > 60 ? String(first.prefix(57)) + "…" : first
    }

    static func expand(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.isEmpty || path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        if path.hasPrefix("/home/ubuntu") { return home + String(path.dropFirst("/home/ubuntu".count)) }
        if path.hasPrefix("/") { return path }
        return home + "/" + path
    }
}

/// How each agent asks before acting on this Mac — the user's choice per
/// agent in the Sidecar menu (the agent's own default unless they pick
/// otherwise). Applied as launch flags on every start and resume; the
/// agents' own config files are never touched.
enum AgentApprovals: String, CaseIterable {
    /// The agent's default: it asks.
    case ask
    /// The agent's middle mode: routine work runs, risky actions still ask
    /// (Codex: never asks, but its sandbox confines commands).
    case auto
    /// Never asks, no limits.
    case full

    static func key(_ tool: String) -> String { "approvals.\(tool)" }

    static func current(_ tool: String) -> AgentApprovals {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: key(tool)), let v = AgentApprovals(rawValue: raw) { return v }
        // fb916c3e stored Codex's under its own key.
        if tool == "codex", let old = d.string(forKey: "codex.approvals") {
            return old == "sandboxed" ? .auto : old == "unrestricted" ? .full : .ask
        }
        return .ask
    }

    static func set(_ level: AgentApprovals, for tool: String) {
        UserDefaults.standard.set(level.rawValue, forKey: key(tool))
        if tool == "codex" { UserDefaults.standard.removeObject(forKey: "codex.approvals") }
    }

    /// The levels `tool` has (Oh My Pi and Hermes have no middle mode).
    static func levels(_ tool: String) -> [AgentApprovals] {
        ["omp", "hermes"].contains(tool) ? [.ask, .full] : allCases
    }

    /// Flags after the agent's command. Codex's go in as `-c` overrides
    /// (codexOverrides) so `codex resume` gets them too.
    static func flags(_ tool: String) -> [String] {
        switch (tool, current(tool)) {
        case (_, .ask): return []
        case ("claude", .auto): return ["--permission-mode", "auto"]
        case ("claude", .full): return ["--dangerously-skip-permissions"]
        case ("grok", .auto): return ["--permission-mode", "auto"]
        case ("grok", .full): return ["--always-approve"]
        case ("kimi", .auto): return ["--yolo"]
        case ("kimi", .full): return ["--auto"]
        case ("omp", .full): return ["--auto-approve"]
        case ("muse", .auto): return ["--disable-approval"]
        case ("muse", .full), ("hermes", .full): return ["--yolo"]
        default: return []
        }
    }

    static func codexOverrides() -> [(key: String, value: String)] {
        switch current("codex") {
        case .ask: return []
        case .auto: return [("approval_policy", "never"), ("sandbox_mode", "workspace-write")]
        case .full: return [("approval_policy", "never"), ("sandbox_mode", "danger-full-access")]
        }
    }

    func title(_ tool: String) -> String {
        switch (self, tool) {
        case (.ask, _): return "Ask Before Acting (Default)"
        case (.auto, "codex"): return "Never Ask, Keep Codex’s Sandbox"
        case (.auto, "muse"): return "Never Ask, Keep Muse’s Sandbox"
        case (.auto, "kimi"): return "Ask Only When Needed"
        case (.auto, _): return "Auto Mode (Asks Only When Risky)"
        case (.full, _): return "Never Ask, No Limits"
        }
    }
}
