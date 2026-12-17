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
