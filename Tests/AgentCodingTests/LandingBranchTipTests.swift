import Foundation
import Testing
@testable import bromure_ac

/// An agent that deletes a task's branch once it's merged -- before the
/// board looked -- left nothing to verify: the card stayed in Review
/// ("isn't in the target yet") although the work had landed. The landing
/// keeps the branch's last commit and verifies by it once the branch is gone.
@Suite("Task landing: a branch deleted once merged still verifies")
struct LandingBranchTipTests {
    private func repo() throws -> (dir: URL, sh: (String) -> String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sh: (String) -> String = { c in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", c]
            p.currentDirectoryURL = dir
            var env = ProcessInfo.processInfo.environment
            env["GIT_AUTHOR_NAME"] = "t"; env["GIT_AUTHOR_EMAIL"] = "t@t"
            env["GIT_COMMITTER_NAME"] = "t"; env["GIT_COMMITTER_EMAIL"] = "t@t"
            p.environment = env
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            try? p.run(); p.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        _ = sh("git init -q -b main && echo a > a && git add a && git commit -qm a "
               + "&& git checkout -qb wt/x && echo b > b && git add b && git commit -qm b && git checkout -q main")
        return (dir, sh)
    }

    @Test("the check and each verify record the branch's tip")
    func recordsTip() throws {
        let (dir, sh) = try repo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tip = sh("git rev-parse wt/x").trimmingCharacters(in: .whitespacesAndNewlines)
        let check = sh(CodingTaskEngine.landingCheckCommand(root: dir.path, branch: "wt/x", target: "main",
                                                            sourceDir: nil, mode: .merge))
        #expect(CodingTaskEngine.parseTip(check) == tip)
        #expect(CodingTaskEngine.parseLandingCheck(check) == .mergedNow)
        let verify = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/x", target: "main", sourceDir: nil))
        #expect(CodingTaskEngine.parseTip(verify) == tip)
        #expect(LandingVerification.parse(verify) == .landed)
    }

    @Test("merged, then the branch deleted: landed by its recorded tip; unknown without one")
    func deletedAfterMerge() throws {
        let (dir, sh) = try repo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tip = sh("git rev-parse wt/x").trimmingCharacters(in: .whitespacesAndNewlines)
        _ = sh("git merge -q --no-edit wt/x && git branch -q -D wt/x")
        let byTip = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/x", target: "main",
                                                             sourceDir: nil, tip: tip))
        #expect(LandingVerification.parse(byTip) == .landed)
        let without = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/x", target: "main", sourceDir: nil))
        #expect(LandingVerification.parse(without) == .pending)
    }

    @Test("deleted WITHOUT being merged: its tip isn't in the target -- pending")
    func deletedUnmerged() throws {
        let (dir, sh) = try repo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tip = sh("git rev-parse wt/x").trimmingCharacters(in: .whitespacesAndNewlines)
        _ = sh("git branch -q -D wt/x")
        let out = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/x", target: "main",
                                                           sourceDir: nil, tip: tip))
        #expect(LandingVerification.parse(out) == .pending)
    }

    @Test("only a full hex commit id is ever used as a tip")
    func tipIsChecked() {
        #expect(CodingTaskEngine.parseTip("TIP \(String(repeating: "a", count: 40))\nLANDED") != nil)
        #expect(CodingTaskEngine.parseTip("TIP --exec=./p\nLANDED") == nil)
        #expect(CodingTaskEngine.parseTip("TIP \n") == nil)
        let cmd = CodingTaskEngine.landingVerifyCommand(root: "/r", branch: "wt/x", target: "main",
                                                        sourceDir: nil, tip: "$(touch /tmp/x)")
        #expect(!cmd.contains("touch"))
    }
}
