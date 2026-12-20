import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Finding: the Switchboard wrote what it hands a session (a finding's brief,
/// a long message) to /home/ubuntu/.bromure/inbox on the session's machine.
/// On an attached Mac that runs through its hostExec, where there is no
/// /home/ubuntu: mkdir failed and nothing was delivered. The inbox is now the
/// one under the Mac's reported home, and the pointer names that same path.
@Suite("Switchboard inbox on the session's machine")
struct SwitchboardInboxTests {
    @Test("a VM's inbox is the ubuntu one; an attached Mac's is under the home it reports")
    func base() {
        #expect(SwitchboardEngine.inboxBase(attached: false, reportedHome: nil) == "/home/ubuntu/.bromure/inbox")
        #expect(SwitchboardEngine.inboxBase(attached: false, reportedHome: "/Users/sam") == "/home/ubuntu/.bromure/inbox")
        #expect(SwitchboardEngine.inboxBase(attached: true, reportedHome: "/Users/sam") == "/Users/sam/.bromure/inbox")
        #expect(SwitchboardEngine.inboxBase(attached: true, reportedHome: "/Users/sam/") == "/Users/sam/.bromure/inbox")
        // Not reported (yet), or not a path: refused, never /home/ubuntu.
        #expect(SwitchboardEngine.inboxBase(attached: true, reportedHome: nil) == nil)
        #expect(SwitchboardEngine.inboxBase(attached: true, reportedHome: "sam") == nil)
    }

    @Test("the write lands at the path the pointer names, even in a home with a space and a quote")
    func writeCommand() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("inbox test \(UUID().uuidString.prefix(6)) it's").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let base = try #require(SwitchboardEngine.inboxBase(attached: true, reportedHome: home))
        let dir = base + "/finding-abcd1234"
        let text = "# brief\nline two — ünïcode\n"
        let cmd = SwitchboardEngine.inboxWriteCommand(dir: dir, name: "finding.md",
                                                base64: Data(text.utf8).base64EncodedString())
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", cmd]
        try sh.run()
        sh.waitUntilExit()
        #expect(sh.terminationStatus == 0)
        #expect(try String(contentsOfFile: dir + "/finding.md", encoding: .utf8) == text)
    }

    /// Finding CWE-362, "Concurrent long inbox replies overwrite each other
    /// in the same workspace": a long reply's folder was named by the
    /// second, so two sent at once shared message.md.
    @Test("the finding: two long messages sent at once each get their own file")
    func messageFoldersAreUnique() throws {
        let a = SwitchboardEngine.messageFolder(.inbox), b = SwitchboardEngine.messageFolder(.inbox)
        #expect(a != b)
        #expect(a.hasPrefix("reply-") && SwitchboardEngine.messageFolder(.switchboard).hasPrefix("switchboard-"))
        // Both written into one inbox, as two sends in one second did.
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-race-\(UUID().uuidString.prefix(6))").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let base = try #require(SwitchboardEngine.inboxBase(attached: true, reportedHome: home))
        for (folder, text) in [(a, "for session one\nstep 1"), (b, "for session two\nstep 2")] {
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: "/bin/sh")
            sh.arguments = ["-c", SwitchboardEngine.inboxWriteCommand(dir: base + "/" + folder, name: "message.md",
                                                                      base64: Data(text.utf8).base64EncodedString())]
            try sh.run(); sh.waitUntilExit()
            #expect(sh.terminationStatus == 0)
        }
        #expect(try String(contentsOfFile: base + "/" + a + "/message.md", encoding: .utf8) == "for session one\nstep 1")
        #expect(try String(contentsOfFile: base + "/" + b + "/message.md", encoding: .utf8) == "for session two\nstep 2")
        // The send names its file through this, not the clock.
        let top = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/Switchboard.swift"), encoding: .utf8)
        #expect(src.contains("writeToInbox(s, folder: Self.messageFolder(via),"))
        #expect(!src.contains("\\(via.folder)-\\(Int(Date().timeIntervalSince1970))"))
        // A finding's brief: by its whole id, not a prefix two could share.
        #expect(src.contains("let folder = \"finding-\\(findingID.uuidString.lowercased())\""))
    }
}
