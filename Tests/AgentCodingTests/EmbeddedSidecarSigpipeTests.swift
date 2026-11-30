import Foundation
import Testing

/// Finding CWE-248: "Embedded Sidecar exits on a closed socket because
/// SIGPIPE remains enabled". main.swift ignores SIGPIPE for the menu-bar app
/// only after its subcommands, and `__embedded` (Bromure AC's This Mac) is
/// one: its control and delegation sockets and machine links ran with the
/// default, so a write to a connection the far end had just closed ended
/// the whole host. Now EmbeddedHost.run ignores it before anything starts.
@Suite("Sidecar: every long-lived entry point ignores SIGPIPE before its sockets")
struct EmbeddedSidecarSigpipeTests {
    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the embedded host ignores SIGPIPE before it claims, listens or runs the app")
    func embedded() throws {
        let s = try src("Sources/AgentHost/EmbeddedHost.swift")
        let run = try #require(s.range(of: "nonisolated static func run(parent: pid_t) -> Never {"))
        let body = s[run.upperBound...]
        let ignore = try #require(body.range(of: "signal(SIGPIPE, SIG_IGN)"), "EmbeddedHost.run leaves SIGPIPE on")
        let app = try #require(body.range(of: "app.run()"))
        #expect(ignore.lowerBound < app.lowerBound)
        // And before the first socket: the instance check dials the control socket.
        for first in ["SidecarInstance.claim()", "MachineLinker.connectUnix("] {
            if let r = body.range(of: first) { #expect(ignore.lowerBound < r.lowerBound, "\(first)") }
        }
        // The services start from the delegate, which only `app.run()` reaches.
        #expect(s.contains("try ControlServer.shared.start()"))
    }

    @Test("main.swift: each subcommand that serves sockets for long is one that ignores SIGPIPE")
    func entryPoints() throws {
        let main = try src("Sources/AgentHost/main.swift")
        // The menu-bar app: after the subcommands, before it runs.
        let ignore = try #require(main.range(of: "\nsignal(SIGPIPE, SIG_IGN)\n"))
        let app = try #require(main.range(of: "let delegate = AgentHostApp()"))
        #expect(ignore.lowerBound < app.lowerBound)
        // The subcommands that live on with sockets: the embedded host and
        // the delegation MCP shim, each ignoring it itself.
        #expect(main.contains("EmbeddedHost.run(parent:"))
        #expect(main.contains("exit(DelegationShim.run())"))
        #expect(try src("Sources/AgentHost/DelegationHub.swift").contains("signal(SIGPIPE, SIG_IGN)"))
    }
}
