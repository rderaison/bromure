import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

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

    /// Finding: "Codex config rewrite corrupts multiline TOML strings
    /// containing a managed section header". A header-shaped line inside a
    /// user's multiline string was read as a table: it and every line after
    /// it to the next "header" were dropped, the string's closing quotes
    /// with them, and Codex couldn't parse its config. Strings are text now.
    @Test("A header-shaped line inside the user's strings is text: kept, with everything around it")
    func headersInsideStringsStay() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-mcp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let meta = dir.appendingPathComponent("meta"), home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: meta.appendingPathComponent("mcp"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try managed.write(to: meta.appendingPathComponent("mcp/codex.toml"), atomically: true, encoding: .utf8)
        let cfg = home.appendingPathComponent(".codex/config.toml")
        let user = #"""
            model = "gpt-5"
            [profiles.demo]
            description = """
            How to set it up:
            [mcp_servers.browser]
            command = "kept, it is text"
            an escaped \""" is not the end
            """
            note = '''
            [mcp_servers.delegation.env]
            '''
            inline = "[mcp_servers.browser]" # [mcp_servers.browser]
            closing = """tight"""""
            # the old block was marked "# >>> bromure-mcp" -- a comment, kept
            [tui]
            seen = true

            """#
        let stray = """
            [mcp_servers.browser]
            command = "stale"
            [mcp_servers.delegation.env]
            OLD = "1"

            """
        try (user + stray).write(to: cfg, atomically: true, encoding: .utf8)
        let block = try codexBlock(meta: meta.path)
        try run(block, home: home, path: "/usr/bin:/bin")
        let once = try String(contentsOf: cfg, encoding: .utf8)
        try run(block, home: home, path: "/usr/bin:/bin")
        #expect(try String(contentsOf: cfg, encoding: .utf8) == once)    // idempotent
        // The user's text whole; the bare managed tables after it gone.
        let expected = user + "# >>> bromure-mcp\n" + managed + "# <<< bromure-mcp\n"
        #expect(once == expected, Comment(rawValue: once))
    }

    @Test("The rewrite's python, inside a bash single-quoted string, has no quote or backslash to break it")
    func pythonIsShellSafe() throws {
        let rc = ProfileStore.bashrcContent
        let start = try #require(rc.range(of: "if python3 -c 'if 1:"))
        let end = try #require(rc.range(of: "' \"$HOME/.codex/config.toml\" ", range: start.upperBound..<rc.endIndex))
        let body = rc[start.upperBound..<end.lowerBound]
        #expect(!body.contains("'"))
        #expect(!body.contains("\\"))
    }
}
