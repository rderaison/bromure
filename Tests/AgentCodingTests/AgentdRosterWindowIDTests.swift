import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// E2E 31.6: the host told a launch's new tab apart by its window index, which
/// tmux reuses once a window closes. agentd's roster now carries each window's
/// id ("@12", never reused), as an 11th tabs.txt column the host parses
/// (`UbuntuSandboxVM.parseRoster`).
@Suite("agentd's roster carries the tmux window id",
       .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")))
struct AgentdRosterWindowIDTests {
    /// The tabs.txt agentd publishes for a stubbed `list-windows` output.
    private func publish(_ listWindows: String) throws -> String {
        let agentd = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-agentd.py")
        let py = Process()
        py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        py.arguments = ["-I", "-c", """
            import importlib.util, sys, json, types
            s = importlib.util.spec_from_file_location('agentd', sys.argv[1])
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            m.log = lambda tag, msg: None
            formats = []
            def tmux(*args):
                formats.append(args[-1])
                return types.SimpleNamespace(returncode=0, stdout=sys.argv[2], stderr="")
            m._tmux = tmux
            m._heal_stuck_mouse = lambda *a: None
            m._resolve_tab_name = lambda label, cmd, tty, title: label or cmd
            m._git_toplevel = lambda cwd: ""
            m._restore_worktrees = lambda *a: None
            m._roster_note = lambda *a: None
            out = {}
            def publish(tmp, name, content):
                out["content"] = content
                return True
            m._atomic_publish = publish
            m.publish_roster()
            out["format"] = formats[0]
            print(json.dumps(out))
            """, agentd.path, listWindows]
        let pipe = Pipe()
        py.standardOutput = pipe
        py.standardError = FileHandle.nullDevice
        try py.run()
        py.waitUntilExit()
        let s = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any], "\(s)")
        let format = try #require(json["format"] as? String)
        // The id sits just before the free-text pane title, which stays last.
        #expect(format.hasSuffix("#{window_id}\t#{pane_title}"))
        return try #require(json["content"] as? String)
    }

    @Test("each published line ends with its window id, a tab in the pane title notwithstanding")
    func publishesWindowID() throws {
        // idx, active, cmd, tty, @label, @container, cwd, @worktree,
        // @parent_branch, @root_repo, @display, mouse_any, window_id, title
        let rows = [
            ["0", "0", "bash", "/dev/pts/0", "", "", "/home/ubuntu", "", "", "", "", "0", "@0", "host"],
            ["2", "1", "claude", "/dev/pts/3", "claude", "", "/home/ubuntu/g", "", "", "", "Gamma", "0", "@7",
             "a title\twith a tab"],
        ]
        let content = try publish(rows.map { $0.joined(separator: "\t") }.joined(separator: "\n") + "\n")
        let lines = content.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.count == 11 })
        #expect(lines.map { String($0[0]) } == ["0", "2"])
        #expect(lines.map { String($0[10]) } == ["@0", "@7"])
        #expect(String(lines[1][8]) == "Gamma")
        // And the host reads it back.
        #expect(UbuntuSandboxVM.parseRoster(content).map(\.windowID) == ["@0", "@7"])
    }
}
