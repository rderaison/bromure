import Foundation

/// What holds a terminal's foreground, from `ps`.
enum ForegroundGroup {
    /// `ps -A -o tty= -o tpgid= -o pgid= -o args=` read for `tty` (as ps
    /// names it, "ttys003"): the agent (`agentTool`) among the processes in
    /// its foreground group (tpgid == pgid), if any.
    static func agent(ps: String, tty: String, agentTool: (String) -> String?) -> String? {
        for line in ps.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard f.count == 4, f[0] == tty, let tpgid = Int(f[1]), let pgid = Int(f[2]),
                  tpgid > 0, tpgid == pgid else { continue }
            if let tool = agentTool(String(f[3])) { return tool }
        }
        return nil
    }
}
