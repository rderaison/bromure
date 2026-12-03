import Foundation

/// Which Claude conversation file is a session's transcript.
enum TranscriptFile {
    /// The path its hooks reported; else its Claude session id's file in
    /// `~/.claude/projects/<cwd>`; else -- not `exact` -- the newest there.
    /// `exact` (an automation run's archive) never takes the newest: in a
    /// folder shared with other conversations it may be someone else's.
    static func pick(hookPath: String?, agentID: String?, cwd: String, home: String, exact: Bool) -> String? {
        let fm = FileManager.default
        let projects = URL(fileURLWithPath: home).appendingPathComponent(".claude/projects").standardizedFileURL.path + "/"
        // Exact: a Claude conversation file, not whatever path a process in
        // the agent's window set (it can set the tmux option too).
        if let hookPath, fm.fileExists(atPath: hookPath),
           !exact || (URL(fileURLWithPath: hookPath).standardizedFileURL.path.hasPrefix(projects)
                      && hookPath.hasSuffix(".jsonl")) {
            return hookPath
        }
        let enc = String(cwd.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let dir = URL(fileURLWithPath: home).appendingPathComponent(".claude/projects/\(enc)")
        if let agentID, isSessionID(agentID) {
            let f = dir.appendingPathComponent("\(agentID).jsonl").path
            if fm.fileExists(atPath: f) { return f }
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

    /// A Claude session id as a file name: no path in it.
    static func isSessionID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && !id.hasPrefix(".")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }
}
