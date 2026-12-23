import Foundation

/// Which conversation file is a session's transcript: Claude Code's own, or
/// the one our hook keeps for Muse Code and Hermes in the same format.
enum TranscriptFile {
    static func museRoot(_ home: String) -> URL { URL(fileURLWithPath: home).appendingPathComponent(".bromure/muse-transcripts") }
    static func hermesRoot(_ home: String) -> URL { URL(fileURLWithPath: home).appendingPathComponent(".hermes/bromure-transcripts") }

    /// A folder's directory under those roots, named as Claude names it.
    static func folder(_ cwd: String) -> String { String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }) }

    /// The path its hooks reported; else its Claude session id's file in
    /// `~/.claude/projects/<cwd>`; else -- not `exact` -- the newest there.
    /// `exact` (an automation run's archive) never takes the newest: in a
    /// folder shared with other conversations it may be someone else's.
    static func pick(hookPath: String?, agentID: String?, cwd: String, home: String, tool: String = "claude", exact: Bool) -> String? {
        let fm = FileManager.default
        let projects = tool == "muse" ? museRoot(home) : tool == "hermes" ? hermesRoot(home)
            : URL(fileURLWithPath: home).appendingPathComponent(".claude/projects")
        // Exact: a conversation file, not whatever path a process in
        // the agent's window set (it can set the tmux option too) -- where
        // it really is, symlinks resolved.
        if let hookPath, fm.fileExists(atPath: hookPath), !exact || isConversation(hookPath, in: projects) {
            return hookPath
        }
        let dir = projects.appendingPathComponent(folder(cwd))
        if let agentID, isSessionID(agentID) {
            let f = dir.appendingPathComponent("\(agentID).jsonl").path
            if fm.fileExists(atPath: f), !exact || isConversation(f, in: projects) { return f }
        }
        guard !exact else { return nil }
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { $0.pathExtension == "jsonl" } ?? []
        return files.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }?.path
    }

    /// `path`, symlinks resolved, is a regular .jsonl file under `root`.
    static func isConversation(_ path: String, in root: URL) -> Bool {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let base = root.resolvingSymlinksInPath().path + "/"
        guard real.path.hasPrefix(base), real.pathExtension.lowercased() == "jsonl",
              let v = try? real.resourceValues(forKeys: [.isRegularFileKey]), v.isRegularFile == true
        else { return false }
        return true
    }

    /// A Claude session id as a file name: no path in it.
    static func isSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && !id.hasPrefix(".")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }
}
