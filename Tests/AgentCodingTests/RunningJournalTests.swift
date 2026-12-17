import Foundation
import Testing
@testable import bromure_ac

@Suite("Crash restore: the running-workspace journal")
struct RunningJournalTests {
    func dir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("running-journal-\(UUID().uuidString)")
    }
    let a = RunningJournal.Entry(profileID: UUID(), name: "alpha")
    let b = RunningJournal.Entry(profileID: UUID(), name: "beta")

    @Test("a journal whose process is gone is offered once, then never again")
    func crashedOnce() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a, b], in: d, pid: 4242)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(!FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))
        #expect(RunningJournal.takeCrashed(in: d) == [a, b])
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
    }

    @Test("a crash file that can't be written keeps the journal for the next start")
    func failedCrashWriteKeepsJournal() throws {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a, b], in: d, pid: 4242)
        // A directory where crashed.json goes: its write fails, as on a full disk.
        let crashed = RunningJournal.crashedURL(in: d)
        try FileManager.default.createDirectory(at: crashed, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: crashed.appendingPathComponent("blocker"))
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))

        // The next start, with room again: offered after all.
        try FileManager.default.removeItem(at: crashed)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(RunningJournal.takeCrashed(in: d) == [a, b])
        #expect(!FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))
    }

    @Test("a live process's journal (the other Bromure process) stays where it is")
    func liveStays() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a], in: d, pid: 4242, processStart: 100)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { $0 == 4242 }, startTime: { _ in 100 })
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
        #expect(FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))
    }

    @Test("a crashed process's pid, now another process's, doesn't make its journal look live")
    func pidReused() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a, b], in: d, pid: 4242, processStart: 100)
        // Alive under that pid -- but started later: someone else.
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in true }, startTime: { _ in 250 })
        #expect(RunningJournal.takeCrashed(in: d) == [a, b])
        #expect(!FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))
    }

    @Test("a journal from before the start time was recorded: the pid alone decides, as it did")
    func legacyJournalByPID() throws {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let old = #"{"pid":4242,"savedAt":"\#(ISO8601DateFormatter().string(from: Date()))","workspaces":[{"profileID":"\#(a.profileID.uuidString)","name":"alpha"}]}"#
        try Data(old.utf8).write(to: RunningJournal.url(pid: 4242, in: d))
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in true }, startTime: { _ in 250 })
        #expect(FileManager.default.fileExists(atPath: RunningJournal.url(pid: 4242, in: d).path))
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false }, startTime: { _ in nil })
        #expect(RunningJournal.takeCrashed(in: d) == [a])
    }

    @Test("this process's start time reads, and is what its journal records")
    func ownStartTime() throws {
        let t = try #require(RunningJournal.processStartTime(getpid()))
        #expect(t == RunningJournal.myStart)
        #expect(t <= Date().timeIntervalSince1970 && t > Date().timeIntervalSince1970 - 7 * 24 * 3600)
        #expect(RunningJournal.processStartTime(-1) == nil)
        // The real check: this process's own journal looks live to another.
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a], in: d)
        RunningJournal.adoptOrphans(in: d, myPID: 1)
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
        #expect(FileManager.default.fileExists(atPath: RunningJournal.url(pid: getpid(), in: d).path))
    }

    @Test("a journal under this process's own pid is a predecessor's")
    func samePID() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a], in: d, pid: 7)
        RunningJournal.adoptOrphans(in: d, myPID: 7, isAlive: { _ in true })
        #expect(RunningJournal.takeCrashed(in: d) == [a])
    }

    @Test("a clean quit, or nothing left running, leaves nothing to offer")
    func cleanQuit() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a], in: d, pid: 10)
        RunningJournal.remove(in: d, pid: 10)
        RunningJournal.write([b], in: d, pid: 11)
        RunningJournal.write([], in: d, pid: 11)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
    }

    @Test("two dead processes' workspaces merge, each once; a stale crash isn't offered")
    func mergeAndAge() {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        RunningJournal.write([a, b], in: d, pid: 20)
        RunningJournal.write([b], in: d, pid: 21)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(Set(RunningJournal.takeCrashed(in: d).map(\.profileID)) == [a.profileID, b.profileID])

        let old = Date().addingTimeInterval(-RunningJournal.maxAge - 60)
        RunningJournal.write([a], in: d, pid: 22, now: old)
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
    }

    @Test("an unreadable journal is dropped, not offered")
    func unreadable() throws {
        let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: RunningJournal.url(pid: 30, in: d))
        RunningJournal.adoptOrphans(in: d, myPID: 1, isAlive: { _ in false })
        #expect(RunningJournal.takeCrashed(in: d).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: RunningJournal.url(pid: 30, in: d).path))
    }

    @Test("the app and its login agent adopting at once lose nothing")
    func concurrentAdopt() {
        for _ in 0..<20 {
            let d = dir(); defer { try? FileManager.default.removeItem(at: d) }
            let entries = (0..<8).map { RunningJournal.Entry(profileID: UUID(), name: "w\($0)") }
            for (i, e) in entries.enumerated() { RunningJournal.write([e], in: d, pid: Int32(100 + i)) }
            DispatchQueue.concurrentPerform(iterations: 4) { i in
                RunningJournal.adoptOrphans(in: d, myPID: Int32(1 + i), isAlive: { _ in false })
            }
            #expect(Set(RunningJournal.takeCrashed(in: d).map(\.profileID)) == Set(entries.map(\.profileID)))
        }
    }

    @Test("this process is alive; pid 0 and negatives are not")
    func alive() {
        #expect(RunningJournal.processAlive(getpid()))
        #expect(!RunningJournal.processAlive(0))
        #expect(!RunningJournal.processAlive(-1))
    }
}

@Suite("Crash restore: wiring")
struct CrashRestoreWiringTests {
    static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    @Test("a restore as it was skips the accepted reset and the drift question")
    func asIsGates() throws {
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        #expect(app.contains("let asIs = restoringAsIs.contains(profile.id)\n        if !asIs, acceptedBaseImageUpgradeDue("))
        #expect(app.contains("if unattended || asIs {"))
    }

    @Test("the crash offer comes before the image check, which waits for it; the journal follows the registry")
    func ordering() throws {
        let app = try Self.src("Sources/AgentCoding/BromureAC.swift")
        let offer = try #require(app.range(of: "crashRestore = Task { @MainActor [weak self] in await self?.offerCrashRestore(crashed) }"))
        let check = try #require(app.range(of: "launchImageCheck = Task { @MainActor in\n                await self.crashRestore?.value"))
        #expect(offer.lowerBound < check.lowerBound)
        // Set aside before anything this process runs could write its own.
        let adopt = try #require(app.range(of: "RunningJournal.adoptOrphans()"))
        let didFinish = try #require(app.range(of: "func applicationDidFinishLaunching("))
        #expect(didFinish.lowerBound < adopt.lowerBound && adopt.lowerBound < offer.lowerBound)
        #expect(app.contains("runningSessions[profile.id] = session\n        journalRunningWorkspacesSoon()"))
        #expect(app.contains("releaseLeaseIfIdle(id)\n        journalRunningWorkspacesSoon()"))
        #expect(app.contains("journalClosed = true\n        RunningJournal.remove()"))
        let restore = try Self.src("Sources/AgentCoding/LaunchRestore.swift")
        #expect(restore.contains("await runLaunchRestore(plan, asIs: true)"))
        // Asked as a sheet, never a modal run from the offer's task.
        #expect(restore.contains("await presentStartupPrompt(alert)"))
        #expect(!restore.contains("runModal()"))
        #expect(restore.contains("if asIs { self.restoringAsIs.insert(w.profileID) }"))
    }
}
