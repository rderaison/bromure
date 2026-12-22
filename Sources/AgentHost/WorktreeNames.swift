import Foundation

/// The names a branch and its checkout go by.
enum WorktreeNames {
    /// AgentSession.worktreeSlug: ASCII only, since the agents' stores
    /// mangle the rest (accents folded, other scripts dropped).
    static func slug(_ name: String) -> String {
        var out = ""
        var lastDash = false
        for ch in (name.applyingTransform(.stripDiacritics, reverse: false) ?? name).lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber { out.append(ch); lastDash = false }
            else if !lastDash { out.append("-"); lastDash = true }
        }
        let t = String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return t.isEmpty ? "worktree" : t
    }

    /// A slug the caller made itself (an automation run's) that is safe as
    /// the branch's last part and as a folder name: lowercase ASCII letters,
    /// digits and inner dashes, at most 128 (ScheduledAutomationEngine.machineSlug).
    static func isBranchSlug(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 128 && !s.contains("--") && !s.hasPrefix("-") && !s.hasSuffix("-")
            && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// Where `branch` is checked out, in `git worktree list --porcelain`:
    /// that very branch, not one whose name starts with it.
    static func checkout(of branch: String, in list: String) -> String? {
        list.components(separatedBy: "\n\n").lazy.map { $0.components(separatedBy: "\n") }
            .first { $0.contains("branch refs/heads/\(branch)") }?
            .first { $0.hasPrefix("worktree ") }.map { String($0.dropFirst("worktree ".count)) }
    }
}
