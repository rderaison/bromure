import Foundation
import Testing
@testable import bromure_ac

// Board task: "codex update still doesn't update codex" -- the image bakes
// Codex as a root npm install, and its own updater updates that copy, so only
// root could update it. The guest bashrc's codex() runs the update as an npm
// install into the user's ~/.npm-global (the .npmrc prefix, first on PATH),
// held to the 12-hour release cutoff like every other agent install.
@Suite("codex update in a workspace")
struct CodexUpdateWrapperTests {

    /// `name`'s bashrc wrapper, run with stub tools; its output and status.
    private func run(_ name: String, _ args: String, cutoff: String = "_bromure_npm_cutoff() { printf 2026-12-17T08:00:00Z; }",
                     npmStatus: Int32 = 0, toolStatus: Int32 = 0,
                     options: String = "", after: String = "exit $?") throws -> (out: String, status: Int32) {
        let lines = ProfileStore.bashrcContent.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "\(name)() {" })
        let indent = lines[start].prefix(while: { $0 == " " })
        let end = try #require(lines[start...].firstIndex { $0 == indent + "}" })
        let fn = lines[start...end].joined(separator: "\n")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wrap-\(UUID().uuidString)")
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (tool, status) in [(name, toolStatus), ("npm", npmStatus)] {
            let stub = bin.appendingPathComponent(tool)
            try "#!/bin/sh\necho \"\(tool):$*\"\nexit \(status)\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.environment = ["HOME": dir.path, "PATH": bin.path + ":/usr/bin:/bin"]
        // The wrapper's own status, before anything else runs.
        p.arguments = ["-c", options + "\n" + cutoff + "\n" + fn + "\n\(name) " + args + "\n" + after]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try p.run(); p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (out, p.terminationStatus)
    }

    // Regression (CWE-393): the wrappers ended in `hash -r || true`, so
    // `codex update && …` went on with the old version still installed —
    // the cutoff refused, or npm failed, and the update still said 0.
    @Test("An update's status is the install's: no cutoff or a failed install is a failure", arguments: ["codex", "kimi"])
    func npmUpdateStatus(_ name: String) throws {
        let ok = try run(name, "update")
        #expect(ok.status == 0 && ok.out.hasPrefix("npm:install -g --before=2026-12-17T08:00:00Z "))
        let noCut = try run(name, "upgrade", cutoff: "_bromure_npm_cutoff() { return 1; }")
        #expect(noCut.status == 1 && noCut.out.isEmpty)
        let npmFails = try run(name, "update", npmStatus: 42)
        #expect(npmFails.status == 42)
        // Everything else passes through, status and all.
        #expect(try run(name, "--version", toolStatus: 3) == ("\(name):--version", 3))
    }

    // Regression (CWE-393): a successful update ended in a bare `hash -r`,
    // which fails with hashing off — under `set -e` the script stopped right
    // after an update that worked.
    @Test("A successful update doesn't stop a `set -e; set +h` script", arguments: ["codex", "kimi", "claude"])
    func errexitNoHash(_ name: String) throws {
        let r = try run(name, "update", options: "set -e; set +h", after: "echo next; exit 0")
        #expect(r.status == 0)
        #expect(r.out.hasSuffix("next"))
        // A failed one still stops it.
        let failed = try run(name, "update", npmStatus: 5, toolStatus: 5,
                             options: "set -e; set +h", after: "echo next; exit 0")
        #expect(failed.status == 5 && !failed.out.contains("next"))
    }

    @Test("`claude update`'s status is the native install's")
    func claudeUpdateStatus() throws {
        #expect(try run("claude", "update") == ("claude:install stable", 0))
        #expect(try run("claude", "update", toolStatus: 7).status == 7)
    }

    @Test("`codex update` installs into the user's npm prefix with the release cutoff; every other call passes through")
    func codexUpdateWrapper() throws {
        let rc = ProfileStore.bashrcContent
        let lines = rc.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "codex() {" })
        let indent = lines[start].prefix(while: { $0 == " " })
        let end = try #require(lines[start...].firstIndex { $0 == indent + "}" })
        let fn = lines[start...end].joined(separator: "\n")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codexwrap-\(UUID().uuidString)")
        let bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, tag) in [("codex", "CODEX"), ("npm", "NPM")] {
            let stub = bin.appendingPathComponent(name)
            try "#!/bin/sh\necho \"\(tag):$*\"\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        func call(_ args: String, cutoff: String = "_bromure_npm_cutoff() { printf 2026-12-17T08:00:00Z; }") throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.environment = ["HOME": dir.path, "PATH": bin.path + ":/usr/bin:/bin"]
            p.arguments = ["-c", cutoff + "\n" + fn + "\ncodex " + args + "\necho \"cut=[${cut:-}]\""]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try p.run(); p.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let install = "NPM:install -g --before=2026-12-17T08:00:00Z @openai/codex\ncut=[]"
        #expect(try call("update") == install)
        #expect(try call("upgrade") == install)
        // No cutoff: nothing installed (npm would take an empty --before as "latest").
        #expect(try call("update", cutoff: "_bromure_npm_cutoff() { return 1; }") == "cut=[]")
        // Everything else reaches Codex as typed.
        #expect(try call("--version") == "CODEX:--version\ncut=[]")
        #expect(try call("exec 'update the readme'") == "CODEX:exec update the readme\ncut=[]")
        #expect(try call("app-server daemon update") == "CODEX:app-server daemon update\ncut=[]")
        #expect(try call("--dangerously-bypass-approvals-and-sandbox resume --last")
                == "CODEX:--dangerously-bypass-approvals-and-sandbox resume --last\ncut=[]")
    }
}
