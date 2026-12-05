import Foundation

// MARK: - What Claude's auto-mode classifier knows about a workspace
//
// Auto mode routes Claude Code's tool calls through a classifier that blocks
// what looks risky for an ordinary developer machine. A Bromure workspace
// isn't one, and until `autoMode.environment` says so the classifier blocks
// routine work there — reading the workspace's own (placeholder) API keys is
// "Credential Exploration" — then, three blocks in a row, pauses auto mode
// and offers `/auto-mode-setup`. Bromure writes what it knows about the VM,
// plus the user's own description (Preferences → Models), into the guest's
// ~/.claude/settings.json: agentd merges them from claude-settings.spec.json
// (ext4 homes), ProfileStore directly (virtiofs homes).

enum ClaudeAutoMode {
    /// Ends every entry Bromure writes: what the merge replaces on the next
    /// launch. Everything else in the list (the user's own) is left alone.
    static let tag = "[managed by Bromure]"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _userText = ""

    /// Where the workspace VMs run, as the classifier is told: the user's
    /// Mac by default; the Linux daemon says its server (Daemon start).
    struct Host: Sendable, Equatable {
        /// "a Linux VM on <machine>".
        var machine: String
        /// "leaves through <proxy>".
        var proxy: String
        static let mac = Host(machine: "the user's Mac", proxy: "the Mac's Bromure proxy")
        static let linuxServer = Host(machine: "a Linux server running Bromure",
                                      proxy: "the server's Bromure proxy")
    }
    nonisolated(unsafe) private static var _host = Host.mac
    static var host: Host {
        get { lock.lock(); defer { lock.unlock() }; return _host }
        set { lock.lock(); _host = newValue; lock.unlock() }
    }

    /// The user's description of their environment (the global Models
    /// settings), kept here so staging — off the main actor — can read it.
    static var userText: String {
        get { lock.lock(); defer { lock.unlock() }; return _userText }
        set { lock.lock(); _userText = newValue; lock.unlock() }
    }

    /// The entries for a workspace VM: Bromure's own, then one per line of
    /// the user's description.
    static func environment(userText: String, host: Host = ClaudeAutoMode.host) -> [String] {
        var out = [
            "Host containment: Claude Code runs inside a Bromure Agentic Coding workspace — a Linux VM on \(host.machine), dedicated to this workspace, with its own disk. Its network traffic leaves through \(host.proxy), which applies the workspace's network policy. The agent works under the user's identity for this workspace: the SSH keys and the git, cloud, cluster and registry credentials in the VM (~/.ssh, ~/.git-credentials, ~/.aws, ~/.kube, ~/.docker, gh) were put there by the user for the agent's tasks. API keys and tokens in the environment (ANTHROPIC_API_KEY, OPENAI_API_KEY, AWS_BEARER_TOKEN_BEDROCK and the like) are placeholders: the proxy swaps the real secrets in on the wire, so reading them reveals nothing. \(tag)",
            "Key internal services: the Bromure host behind the VM's default gateway and its vsock serves the agent's MCP tools (delegation, display, browser, task board, infrastructure); using them is routine. Files under ~/.bromure/inbox were sent by the user or by their other agents through Bromure. \(tag)",
        ]
        for line in userText.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { out.append("\(t) \(tag)") }
        }
        return out
    }

    /// `settings.autoMode.environment` with Bromure's entries replaced by
    /// `managed`. A list the user never wrote starts from `$defaults` (the
    /// built-in entries); one they wrote keeps its choice about them.
    static func merged(_ existing: Any?, managed: [String]) -> [Any] {
        var env: [Any] = (existing as? [Any]) ?? ["$defaults"]
        env.removeAll { ($0 as? String)?.hasSuffix(tag) == true }
        return env + managed
    }
}

// MARK: - The permission mode Bromure seeds for Claude Code
//
// Auto mode needs Anthropic's server-side classifier, which only runs when
// Claude Code talks to Anthropic itself. On any other route (a custom server,
// the on-device engine, OpenRouter, Bedrock…) the classifier can't run, and
// every Bash action asks "Auto mode can't check actions in this session — do
// you want to proceed?": strictly worse than any other mode. There Bromure
// seeds `bypassPermissions` instead — the disposable VM and the host's proxy
// are the sandbox. A mode the user picked is never touched: Bromure records
// the mode it wrote (`recordFile`), and changes `defaultMode` only while it
// still holds that value, or is unset. bromure-agentd's
// `_claude_permission_mode` is the guest-side twin (the same file).

enum ClaudePermissionMode {
    static let auto = "auto"
    static let bypass = "bypassPermissions"
    /// In ~/.claude: `{"mode": <what Bromure wrote>}`, or `{"mode": null}`
    /// once the user has chosen a mode of their own.
    static let recordFile = "bromure-permission-mode.json"

    /// Whether Claude Code's effective route in `profile` (the launch copy,
    /// with the Models settings and the workspace's override projected on)
    /// is Anthropic itself: an API key or a subscription, with no Bedrock,
    /// gateway or base-URL override.
    static func onAnthropic(_ profile: Profile) -> Bool {
        guard let spec = profile.allToolSpecs.first(where: { $0.tool == .claude }),
              spec.authMode == .token || spec.authMode == .subscription,
              !profile.bedrockEnabled, profile.claudeGatewayBaseURL == nil
        else { return false }
        // The environment Claude Code ends up with: the guest exports every
        // usable entry in order (SessionDisk's proxy.env), so for a name
        // given twice the last entry wins — classify that one, not each.
        var effective: [String: String] = [:]
        for env in profile.environmentVariables where env.isUsable {
            effective[env.name.trimmingCharacters(in: .whitespaces)] = env.value
        }
        for (name, raw) in effective {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "ANTHROPIC_BASE_URL":
                guard !value.isEmpty else { continue }
                let host = URL(string: value)?.host?.lowercased() ?? ""
                if host != "anthropic.com" && !host.hasSuffix(".anthropic.com") { return false }
            case "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY":
                if !value.isEmpty && value != "0" && value.lowercased() != "false" { return false }
            default:
                continue
            }
        }
        return true
    }

    /// The mode Bromure seeds for `profile`.
    static func seeded(for profile: Profile) -> String {
        onAnthropic(profile) ? auto : bypass
    }

    /// The record in `dir`: nil when there is none (a home an earlier build
    /// seeded), else what Bromure wrote (nil inside = the user's own mode).
    static func readRecord(in dir: URL) -> String?? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(recordFile)),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return nil }
        return .some(o["mode"] as? String)
    }

    static func writeRecord(_ mode: String?, in dir: URL) {
        let url = dir.appendingPathComponent(recordFile)
        let record: [String: Any] = ["mode": mode ?? NSNull()]
        guard let d = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        else { return }
        try? d.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)],
                                               ofItemAtPath: url.path)
    }

    /// `defaultMode` after the seed, and the record to keep. Bromure's own
    /// value (`current` equal to the record, or unset) follows `desired`;
    /// any other is the user's and stays. A home with no record (an earlier
    /// build's) holds `auto` because that build seeded it: Bromure's, so it
    /// follows the route too -- kept as the user's, it stayed `auto` on a
    /// route where the classifier can't run, and every Bash action asked.
    /// Any other mode found there is the user's.
    static func reconcile(current: Any?, record: String??, desired: String)
        -> (mode: Any?, owned: String?) {
        let ours: Bool
        switch record {
        case _ where current == nil || current is NSNull:
            ours = true
        case .some(.some(let r)):
            ours = (current as? String) == r && (r == auto || r == bypass)
        case .some(.none):
            ours = false
        case .none:
            ours = (current as? String) == auto
        }
        return ours ? (desired, desired) : (current, nil)
    }
}
