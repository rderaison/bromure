import Foundation

/// Which agent a command line runs.
enum AgentProgram {
    static let tools = ["claude", "codex", "grok", "kimi", "omp"]

    /// Its program (first word, or the script an interpreter runs) named
    /// after a known agent, a packaged binary named for one
    /// (codex-aarch64-apple-darwin), or Claude's versioned native binary.
    /// The Windows Sidecar's AgentTool; both read
    /// Tests/Fixtures/protocol/foreground-agent.json.
    static func tool(_ args: String) -> String? {
        let words = args.split(separator: " ").map(String.init)
        guard let first = words.first else { return nil }
        if first.contains("/claude/versions/") { return "claude" }
        var candidates = [first]
        if ["node", "bun"].contains((first as NSString).lastPathComponent),
           let script = words.dropFirst().first(where: { !$0.hasPrefix("-") }) {
            candidates.append(script)
        }
        for c in candidates {
            let base = (c as NSString).lastPathComponent
            if let t = tools.first(where: { base == $0 || base.hasPrefix($0 + "-x86_64-") || base.hasPrefix($0 + "-aarch64-") }) {
                return t
            }
            if c.contains("/claude-code/") { return "claude" }
            if c.contains("/@openai/codex/") { return "codex" }
        }
        return nil
    }
}

/// What holds a terminal's foreground, from `ps`.
enum ForegroundGroup {
    /// `ps -A -o tty= -o tpgid= -o pgid= -o args=` read for `tty` (as ps
    /// names it, "ttys003"): the agent among the processes in its foreground
    /// group (tpgid == pgid), if any.
    static func agent(ps: String, tty: String) -> String? {
        for line in ps.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, f[0] == tty, let tpgid = Int(f[1]), let pgid = Int(f[2]),
                  tpgid > 0, tpgid == pgid else { continue }
            if let tool = AgentProgram.tool(String(f[3])) { return tool }
        }
        return nil
    }
}
