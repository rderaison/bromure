import Foundation
import Testing
@testable import bromure_ac

/// The guest's Python and Perl, tested in Tests/GuestAgentTests (unittest):
/// each file there runs as one test here.
@Suite("Guest agent and helpers")
struct GuestAgentTests {
    static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let python = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

    /// The unittest run's output; its exit code is the verdict.
    static func run(_ module: String, env: [String: String] = [:]) throws -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-B", "-W", "ignore", "-m", "unittest", module]
        p.currentDirectoryURL = repo.appendingPathComponent("Tests/GuestAgentTests")
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test("the scripts' own tests", .enabled(if: python),
          arguments: ["test_agentd", "test_browser_mcp", "test_msgbridge", "test_mcp_relay"])
    func scripts(_ module: String) throws {
        let r = try Self.run(module)
        #expect(r.code == 0, "\(r.output)")
    }

    /// As the guest runs them: with the relay beside it a shim becomes it,
    /// and where that can't be its own loop does the same job.
    @Test("a generated shim, through the relay and on its own", .enabled(if: python), arguments: [true, false])
    func shim(relay: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try SessionDisk.writeGuestMCPShims(into: dir)
        let pl = dir.appendingPathComponent(SessionDisk.mcpRelayFile)
        #expect(FileManager.default.fileExists(atPath: pl.path), "the relay isn't staged")
        if !relay { try FileManager.default.removeItem(at: pl) }
        for name in ["delegation", "task"] {
            let r = try Self.run("test_mcp_relay",
                                 env: ["BROMURE_TEST_SHIM": dir.appendingPathComponent("bromure-\(name)-mcp.py").path])
            #expect(r.code == 0, "\(name): \(r.output)")
        }
    }

    /// The home seed's omp hook reports in order: each report waits for the
    /// one before it, or a turn that failed at once ends on its "working".
    @Test("omp's status reports run one at a time")
    func ompReportsInOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("omp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let seed = root.appendingPathComponent("seed")
        try ProfileStore(rootDir: root).writeHomeSeedFiles(for: Profile(name: "ws", tool: .omp, authMode: .token),
                                                           into: seed, terminalDefaults: .fallback)
        let hook = try String(contentsOf: seed.appendingPathComponent("files/.omp/agent/hooks/agent-status.ts"),
                              encoding: .utf8)
        #expect(hook.components(separatedBy: "pi.exec(").count == 2, "every report goes through the one queue")
        #expect(hook.contains(#"last = last.then(() => pi.exec("sh", ["-c", cmd])).catch(() => {});"#))
    }

    @Test("a status written while the host collects the last one survives")
    func statusTaken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("take-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-status-1.txt")
        // A writer renaming a new report over the file as fast as it can:
        // the last one must always be collected.
        for round in 0..<200 {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                // As the guest's hooks do: a plain rename. (Foundation's atomic
                // write follows the old file to where `take` moved it.)
                for s in ["working", "done \(round)"] {
                    let tmp = dir.appendingPathComponent(".new")
                    #expect(throws: Never.self) { try s.write(to: tmp, atomically: false, encoding: .utf8) }
                    #expect(rename(tmp.path, file.path) == 0)
                }
                done.signal()
            }
            var last: String?
            while done.wait(timeout: .now()) == .timedOut { last = UbuntuSandboxVM.take(file) ?? last }
            last = UbuntuSandboxVM.take(file) ?? last
            #expect(last == "done \(round)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }
}
