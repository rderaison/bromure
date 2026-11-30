import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-693: "Direct session routing bypasses the flagged-finding
/// confirmation". A finding the prompt-injection screen flagged reached a
/// fix agent through "Ask a Session to Fix It" (and its control route)
/// without the confirmation Fix asks for. Main guards every way a finding
/// is handed to an agent (8875d618); `handOverRefusal` itself is tested in
/// RepoWatchTests. These pin that each entry point still asks it -- the
/// way this one was missed was a new path that didn't.
@Suite("Flagged findings: every hand-over to an agent asks first")
struct FlaggedFindingEntryPointTests {
    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    private func body(_ s: String, after marker: String, _ n: Int = 1200) throws -> Substring {
        let r = try #require(s.range(of: marker), "\(marker) is gone")
        return s[r.upperBound...].prefix(n)
    }

    @Test("the session and Switchboard routes refuse a flagged finding the user hasn't OK'd")
    func routes() throws {
        let w = try src("Sources/AgentCoding/RepoWatchWiring.swift")
        #expect(try body(w, after: "func routeFindingToSession(", 500)
            .contains("if let refusal = f.handOverRefusal(confirmed: confirmed) { return refusal }"))
        #expect(try body(w, after: "func routeFindingToSwitchboard(", 400)
            .contains("f.handOverRefusal(confirmed: confirmed) == nil"))
        // The control socket (a fat client, the debug hooks): fix, switchboard
        // and session all need "confirmed": true for a flagged finding,
        // checked before any of them runs.
        let route = try body(w, after: "case (\"findings\", _, _):", 600)
        #expect(route.contains("[\"fix\", \"switchboard\", \"session\"].contains(action)"))
        #expect(route.contains("finding.handOverRefusal(confirmed: (body[\"confirmed\"] as? Bool) == true)"))
    }

    @Test("the hub's Fix, its Ask-a-Session and Switchboard menus confirm a flagged finding")
    func ui() throws {
        let hub = try src("Sources/AgentCoding/AutomationHubView.swift")
        #expect(hub.contains("if finding.screenWarning != nil { confirmFlagged = true } else { onFix(false) }"))
        #expect(hub.contains("gate { ask(finding.id, peer, $0) }"))
        #expect(hub.contains("guard finding.screenWarning != nil else { return go(false) }"))
        // The host's own Fix action checks again (a stale view can't skip it).
        let win = try src("Sources/AgentCoding/UnifiedSessionWindow.swift")
        #expect(try body(win, after: "fix: { [weak self] id, confirmed, done in", 500)
            .contains("if f.handOverRefusal(confirmed: confirmed) != nil {"))
    }

    @Test("an automatic fix never takes a flagged finding")
    func autoFix() throws {
        let e = try src("Sources/AgentCoding/RepoWatchEngine.swift")
        #expect(try body(e, after: "private func autoFix(", 600).contains("&& f.screenWarning == nil"))
    }
}
