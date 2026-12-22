import Foundation
import Testing
@testable import bromure_ac

@Suite("Stores survive an entry they can't read")
struct StoreResilienceTests {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("sr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("store.json")
    }
    private func kept(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
            .filter { $0.contains(".unreadable-") }
    }
    /// Damage the first entry of the list at `path` in a JSON file.
    private func damage(_ url: URL, _ list: String, drop key: String) throws {
        var root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var items = try #require(root[list] as? [[String: Any]])
        items[0][key] = ["from": "a newer build"]
        root[list] = items
        try JSONSerialization.data(withJSONObject: root).write(to: url)
    }

    @Test("Automations: one bad record costs itself only, and the file is kept")
    @MainActor func automations() throws {
        let url = try temp()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ScheduledAutomationStore(fileURL: url)
        let a = ScheduledAutomation(profileID: UUID(), trigger: .githubIssue)
        let b = ScheduledAutomation(profileID: UUID(), trigger: .schedule)
        store.upsert(a); store.upsert(b)
        store.record(AutomationRunRecord(automationID: b.id, firedAt: Date(), outcome: .launched, detail: "x"))
        try damage(url, "automations", drop: "id")
        let again = ScheduledAutomationStore(fileURL: url)
        #expect(again.automations.map(\.id) == [b.id])
        #expect(again.runs.count == 1)
        #expect(kept(url).count == 1)
        // Garbage: nothing to read, and still nothing lost.
        try Data("{ half".utf8).write(to: url)
        let empty = ScheduledAutomationStore(fileURL: url)
        #expect(empty.automations.isEmpty)
        empty.upsert(a)
        #expect(try kept(url).contains { try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent($0), encoding: .utf8) == "{ half" })
    }

    @Test("Two damaged versions with one date are both kept, and each once")
    func sameDate() throws {
        let url = try temp()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        for text in ["one", "two", "two"] {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            StoreFile.setAside(url, "test")
        }
        #expect(kept(url).count == 2)
    }

    @Test("Tasks: the readable ones load")
    @MainActor func tasks() throws {
        let url = try temp()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = CodingTaskStore(fileURL: url)
        let p = UUID()
        store.upsert(CodingTask(title: "one", profileID: p)); store.upsert(CodingTask(title: "two", profileID: p))
        let first = try #require(store.tasks.first)
        try damage(url, "tasks", drop: "id")
        #expect(CodingTaskStore(fileURL: url).tasks.map(\.id) == store.tasks.map(\.id).filter { $0 != first.id })
        #expect(kept(url).count == 1)
    }

    @Test("A good file is read whole, with nothing set aside")
    @MainActor func good() throws {
        let url = try temp()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        ScheduledAutomationStore(fileURL: url).upsert(ScheduledAutomation(profileID: UUID(), trigger: .schedule))
        #expect(ScheduledAutomationStore(fileURL: url).automations.count == 1)
        #expect(kept(url).isEmpty)
    }
}

@Suite("Automations: which events are done with")
struct AutomationHandledKeysTests {
    @MainActor private func setup(_ repo: String = "me/one") -> (ScheduledAutomationStore, ScheduledAutomation) {
        let store = ScheduledAutomationStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("hk-\(UUID().uuidString).json"))
        var a = ScheduledAutomation(profileID: UUID(), trigger: .githubPullRequest)
        a.githubRepo = repo
        store.upsert(a)
        return (store, a)
    }
    private func run(_ a: ScheduledAutomation, _ key: String?, _ o: AutomationRunRecord.Outcome = .launched,
                     at: Date = Date(), retries: Bool? = nil) -> AutomationRunRecord {
        var r = AutomationRunRecord(automationID: a.id, firedAt: at, outcome: o, detail: "d", itemKey: key)
        r.retries = retries
        return r
    }

    @Test("Another repository's #7 is not this one's")
    @MainActor func perRepository() {
        var (store, a) = setup()
        store.record(run(a, "pr:7"))
        #expect(store.handledItemKeys(for: a.id) == ["pr:7"])
        a.githubRepo = "me/two"
        store.upsert(a)
        #expect(store.handledItemKeys(for: a.id).isEmpty)
        a.githubRepo = "me/ONE"
        store.upsert(a)
        #expect(store.handledItemKeys(for: a.id) == ["pr:7"])
    }

    @Test("A busy automation doesn't push another's handled events out")
    @MainActor func eviction() {
        let (store, a) = setup()
        var b = ScheduledAutomation(profileID: UUID(), trigger: .schedule)
        b.name = "busy"
        store.upsert(b)
        store.record(run(a, "pr:7"))
        store.record(run(a, "pr:8", .failed, retries: true))
        for _ in 0..<1000 { store.record(run(b, nil)) }
        #expect(!store.runs.contains { $0.itemKey == "pr:7" })
        #expect(store.handledItemKeys(for: a.id) == ["pr:7"])
        store.markHandled(["pr:31", "pr:31"], for: a.id)
        #expect(store.handledItemKeys(for: a.id) == ["pr:7", "pr:31"])
        store.remove(a.id)
        #expect(store.handledItemKeys(for: a.id).isEmpty)
    }

    @Test("An event whose launch failed is tried again, later each time, until dismissed or done")
    @MainActor func backoff() throws {
        let (store, a) = setup()
        let t = Date()
        store.record(run(a, "pr:7", .failed, at: t, retries: true))
        #expect(store.handledItemKeys(for: a.id).isEmpty)
        #expect(store.waitingItemKeys(for: a.id, now: t.addingTimeInterval(299)) == ["pr:7"])
        #expect(store.waitingItemKeys(for: a.id, now: t.addingTimeInterval(301)).isEmpty)
        store.record(run(a, "pr:7", .failed, at: t.addingTimeInterval(301), retries: true))
        #expect(store.waitingItemKeys(for: a.id, now: t.addingTimeInterval(700)) == ["pr:7"])
        #expect(store.waitingItemKeys(for: a.id, now: t.addingTimeInterval(902)).isEmpty)
        store.record(run(a, "pr:7"))
        #expect(store.handledItemKeys(for: a.id) == ["pr:7"])
    }

    @Test("The plan reviewer's folder may hold spaces and quotes")
    func reviewer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("my pro'ject \(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cmd = CodingTaskEngine.reviewerCommand(folder: dir.path, prompt: "it's \"fine\"")
            .replacingOccurrences(of: "bash -ilc", with: "bash -c")
            .replacingOccurrences(of: "claude -p --dangerously-skip-permissions", with: "printf \"%s|%s\" \"$PWD\"")
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", cmd]; p.standardOutput = o
        try p.run()
        let out = String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        #expect(out.hasSuffix(dir.lastPathComponent + "|it's \"fine\""), "\(out)")
    }
}
