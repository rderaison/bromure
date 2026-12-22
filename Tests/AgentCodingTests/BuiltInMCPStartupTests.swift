import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Codex waits 10 s for an MCP server's handshake unless told otherwise,
/// then leaves that server's tools out for the whole session. Bromure's
/// built-in servers answer from the host (guest shim → vsock → the app), so
/// a busy host overran it and a review run had no findings_* tools.
@Suite("Codex: Bromure's own MCP servers get time to start")
struct BuiltInMCPStartupTests {
    /// The table `[mcp_servers.<name>]` of `toml`, up to the next table.
    private func table(_ name: String, in toml: String) -> String? {
        let parts = toml.components(separatedBy: "[mcp_servers.\(name)]\n")
        guard parts.count == 2 else { return nil }
        return parts[1].components(separatedBy: "\n[").first
    }

    @Test("Every built-in server's table sets startup_timeout_sec")
    func everyBuiltIn() {
        let toml = SessionDisk.codexMCPConfig(servers: [])
        let line = "startup_timeout_sec = \(SessionDisk.builtInMCPStartupTimeoutSec)"
        for name in ["browser", "automations", "infrastructure", "delegation", "display"] {
            let t = table(name, in: toml)
            #expect(t != nil, "no [mcp_servers.\(name)] table")
            #expect(t?.contains(line) == true, "[mcp_servers.\(name)] has no \(line)")
        }
        #expect(SessionDisk.builtInMCPStartupTimeoutSec > 10)
    }

    @Test("Without the browser, the others still set it")
    func browserOff() {
        let toml = SessionDisk.codexMCPConfig(servers: [], browser: false)
        #expect(table("browser", in: toml) == nil)
        #expect(table("automations", in: toml)?.contains("startup_timeout_sec = ") == true)
    }
}
