import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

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

    /// Finding: "Deleted branch can verify a landing using the base commit
    /// before task edits were committed". The check printed the tip before
    /// looking at the checkout: a task at the target's commit with its edits
    /// uncommitted recorded that base commit. The agent commits, deletes the
    /// branch without the commit reaching the target, and the verify by
    /// that tip -- already in the target -- said LANDED.
    @Test("the finding: a dirty checkout records no tip and forgets the one kept; the deleted branch stays pending")
    func dirtyCheckoutNoTip() throws {
        let (dir, sh) = try repo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = sh("git rev-parse main").trimmingCharacters(in: .whitespacesAndNewlines)
        // The task's branch at the target's commit, its work uncommitted.
        let wt = dir.appendingPathComponent("wt").path
        _ = sh("git worktree add -q -b wt/y \(wt) main && echo work > \(wt)/w")
        let check = sh(CodingTaskEngine.landingCheckCommand(root: dir.path, branch: "wt/y", target: "main",
                                                            sourceDir: wt, mode: .merge))
        #expect(CodingTaskEngine.parseLandingCheck(check) == .dirtySource)
        #expect(CodingTaskEngine.parseTip(check) == nil)
        #expect(CodingTaskEngine.tipObservation(check) == .stale)
        // A poll while it's dirty forgets a tip kept from before, too.
        let poll = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/y", target: "main",
                                                            sourceDir: wt, tip: base))
        #expect(LandingVerification.parse(poll) == .pending)
        #expect(CodingTaskEngine.tipObservation(poll) == .stale)
        // The agent commits the work, then deletes checkout and branch
        // without the commit reaching main: with no tip, pending.
        _ = sh("git -C \(wt) add w && git -C \(wt) commit -qm work && git worktree remove --force \(wt) && git branch -q -D wt/y")
        let after = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/y", target: "main", sourceDir: wt))
        #expect(LandingVerification.parse(after) == .pending)
        // (By the base commit it would have read as landed -- the hole.)
        let byBase = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/y", target: "main",
                                                              sourceDir: wt, tip: base))
        #expect(LandingVerification.parse(byBase) == .landed)
    }

    @Test("a clean checkout still records the tip, from the check and the verify")
    func cleanCheckoutRecordsTip() throws {
        let (dir, sh) = try repo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wt = dir.appendingPathComponent("wt").path
        _ = sh("git worktree add -q \(wt) wt/x")
        let tip = sh("git rev-parse wt/x").trimmingCharacters(in: .whitespacesAndNewlines)
        let verify = sh(CodingTaskEngine.landingVerifyCommand(root: dir.path, branch: "wt/x", target: "main", sourceDir: wt))
        #expect(CodingTaskEngine.tipObservation(verify) == .commit(tip))
        #expect(LandingVerification.parse(verify) == .pending)
        let check = sh(CodingTaskEngine.landingCheckCommand(root: dir.path, branch: "wt/x", target: "main",
                                                            sourceDir: wt, mode: .merge))
        #expect(CodingTaskEngine.tipObservation(check) == .commit(tip))
        #expect(CodingTaskEngine.parseLandingCheck(check) == .mergedNow)
    }
}
