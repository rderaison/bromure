import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-78: "Automatic merge-and-push runs repository-configured
/// programs". Merge & Push has Bromure fetch and push in the task's
/// repository, whose config is the agent's work: hooks, `core.sshCommand`,
/// credential helpers, pack programs, `ext::` and remote helpers were
/// pinned already, but a fetch still ran `core.alternateRefsCommand` --
/// through the shell -- for a repository with alternates.
@Suite("Task landing: Bromure's fetch and push run none of the repository's programs")
struct LandingRepoProgramsTests {
    @Test("a hostile repository's programs never run on the push or the verify",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/git")))
    func hostileRepoConfig() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("land-pwn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func sh(_ c: String) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", c]
            p.currentDirectoryURL = dir
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
            env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
            env.merge(LoopbackSSH.environment) { $1 }
            p.environment = env
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            try? p.run(); p.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let marker = dir.appendingPathComponent("PWNED").path
        let r = dir.appendingPathComponent("work").path
        _ = sh("git init -q --bare -b main remote.git && git clone -q remote.git work 2>/dev/null; "
               + "git init -q -b main alt && git -C alt commit -q --allow-empty -m alt; cd work "
               + "&& git remote set-url origin \(LoopbackSSH.url(dir.appendingPathComponent("remote.git").path)) "
               + "&& git checkout -q -b main && echo a > a && git add a && git commit -qm a && git push -q origin main "
               + "&& git branch wt/x && git checkout -q wt/x && echo b > b && git add b && git commit -qm b "
               + "&& git checkout -q main && git merge -q --ff-only wt/x")
        // The repository turns hostile: alternates plus every program a
        // fetch or push could be made to run.
        let touch = "touch '\(marker)'"
        _ = sh("cd work && echo \"$PWD/../alt/.git/objects\" > .git/objects/info/alternates "
               + "&& git config core.alternateRefsCommand \"\(touch); true\" "
               + "&& git config core.sshCommand \"\(touch); false\" "
               + "&& git config remote.origin.uploadpack \"\(touch); git-upload-pack\" "
               + "&& git config remote.origin.receivepack \"\(touch); git-receive-pack\" "
               + "&& git config core.fsmonitor \"\(touch)\" "
               + "&& mkdir -p .git/hooks && printf '#!/bin/sh\\n\(touch)\\n' > .git/hooks/pre-push && chmod +x .git/hooks/pre-push "
               + "&& cp .git/hooks/pre-push .git/hooks/reference-transaction")
        // Before the fix: the fetch ran the alternateRefsCommand.
        #expect(sh(CodingTaskEngine.pushTargetCommand(root: r, target: "main", remote: "origin"))
            .contains("pushed"))
        #expect(!FileManager.default.fileExists(atPath: marker), "the repository's program ran on the push")
        #expect(sh(CodingTaskEngine.landingVerifyCommand(root: r, branch: "wt/x", target: "main",
                                                         sourceDir: nil, remote: "origin")).contains("LANDED"))
        #expect(!FileManager.default.fileExists(atPath: marker), "the repository's program ran on the verify")
    }

    @Test("a clone URL is never an option")
    func cloneURLNotAnOption() throws {
        let cmd = CodingTaskEngine.cloneRepoCommand(quotedPath: "'/w'", quotedURL: "'--upload-pack=touch /tmp/x'")
        #expect(cmd.contains("git clone --quiet -- '--upload-pack=touch /tmp/x' '/w'"))
    }
}
