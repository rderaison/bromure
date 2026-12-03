import Foundation
import Testing
@testable import bromure_ac

/// The guest rc's Codex MCP install: Bromure's tables live between the
/// bromure-mcp markers, and the bare copies builds before the markers left
/// in ~/.codex/config.toml go — Codex won't start on a duplicate table.
@Suite("Codex MCP config")
struct CodexMCPConfigTests {
    /// The Codex block of the rc as the guest gets it (through the Swift
    /// string, so its escapes are the guest's), pointed at `meta`.
    private func codexBlock(meta: String) throws -> String {
        let lines = ProfileStore.bashrcContent.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.contains("# Codex — marker-guarded install") })
        let open = try #require(lines[start...].firstIndex { $0.contains("[ -r /mnt/bromure-meta/mcp/codex.toml ]") })
        let indent = lines[open].prefix(while: { $0 == " " })
        let end = try #require(lines[open...].firstIndex { $0 == indent + "fi" })
        return lines[start...end].joined(separator: "\n")
            .replacingOccurrences(of: "/mnt/bromure-meta", with: meta)
    }

    private func run(_ script: String, home: URL, path: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.environment = ["HOME": home.path, "PATH": path]
        p.arguments = ["-c", script]
        try p.run(); p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    private let managed = """
        [mcp_servers.browser]
        command = "python3"
        args = ["/mnt/bromure-meta/bromure-browser-mcp.py"]

        [mcp_servers.delegation]
        command = "python3"
        [mcp_servers.delegation.env]
        X = "1"

        """

    @Test("Bare tables an older build left outside the markers are dropped; the user's own stay")
    func dropsStrayTables() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = dir.appendingPathComponent("meta"), home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: meta.appendingPathComponent("mcp"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try managed.write(to: meta.appendingPathComponent("mcp/codex.toml"), atomically: true, encoding: .utf8)
        let cfg = home.appendingPathComponent(".codex/config.toml")
        try """
            model = "gpt-5"
            [mcp_servers.browser]
            command = "python3"
            args = ["/mnt/bromure-meta/bromure-browser-mcp.py"]

            [mcp_servers.delegation.env]
            OLD = "1"

            [projects."/Users/me/proj"]
            trust_level = "trusted"

            [mcp_servers.mine]
            command = "foo"

            # >>> bromure-mcp
            [mcp_servers.browser]
            command = "stale"
            # <<< bromure-mcp
            [tui.model_availability_nux]
            seen = true

            """.write(to: cfg, atomically: true, encoding: .utf8)
        let block = try codexBlock(meta: meta.path)
        try run(block, home: home, path: "/usr/bin:/bin")
        let once = try String(contentsOf: cfg, encoding: .utf8)
        try run(block, home: home, path: "/usr/bin:/bin")
        #expect(try String(contentsOf: cfg, encoding: .utf8) == once)    // idempotent

        let expected = """
            model = "gpt-5"
            [projects."/Users/me/proj"]
            trust_level = "trusted"

            [mcp_servers.mine]
            command = "foo"

            [tui.model_availability_nux]
            seen = true
            # >>> bromure-mcp
            """ + "\n" + managed + "# <<< bromure-mcp\n"
        #expect(once == expected, Comment(rawValue: once))
    }
}
