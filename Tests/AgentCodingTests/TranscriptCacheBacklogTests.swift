import Foundation
import Testing
@testable import bromure_ac

// A user's app reached 19 GB in eight minutes: every open chat handed its
// whole history (up to 24 MB) to the transcript cache every 5 s, each write
// re-parsed every large record of the stored copy, the one queue fell
// minutes behind, and every save waiting on it held its own copy of the
// buffer — while the main thread's `load` waited on the same queue.

@Suite("Transcript cache backlog")
struct TranscriptCacheBacklogTests {

    private func line(_ i: Int, pad: Int = 0) -> String {
        #"{"type":"user","uuid":"u\#(i)","timestamp":"2026-12-18T10:00:\#(String(format: "%02d", i % 60)).000Z","message":{"role":"user","content":"\#(String(repeating: "word ", count: pad / 5))\#(i)"}}"#
    }

    private func buffer(_ n: Int) -> Data {
        Data((0..<n).map { line($0) }.joined(separator: "\n").appending("\n").utf8)
    }

    private func tempCache() -> (SessionTranscriptCache, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-tests-\(UUID().uuidString)", isDirectory: true)
        return (SessionTranscriptCache(directory: dir), dir)
    }

    @Test("saves that only grow the one still waiting take its place")
    func grownSavesCoalesce() throws {
        let (cache, dir) = tempCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let resume = cache.holdQueue()
        for n in stride(from: 10, through: 200, by: 10) { cache.save(id, buffer(n)) }
        #expect(cache.waitingSaves(id) == 1)
        // Another conversation's buffer doesn't grow the waiting one: queued apart.
        cache.save(id, buffer(5).dropFirst(3))
        #expect(cache.waitingSaves(id) == 2)
        resume()
        cache.flush()
        #expect(cache.waitingSaves(id) == 0)
        let held = try #require(cache.load(id))
        #expect(SessionTranscriptCache.lines(held).count == 200)
        #expect(held == buffer(200))
    }

    @Test("a save waiting when the copy is removed is dropped; one after it lands")
    func removeDropsWaiting() throws {
        let (cache, dir) = tempCache()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let resume = cache.holdQueue()
        cache.save(id, buffer(10))
        cache.remove(id)
        cache.save(id, buffer(20))   // grows the dropped one: queued after the removal
        #expect(cache.waitingSaves(id) == 1)
        resume()
        cache.flush()
        #expect(cache.load(id) == buffer(20))
    }

    // (Long records of prose: a long base64-looking run would be stripped,
    // and the cache's copy never holds one — it was stripped going in.)
    @Test("the cache's own copy is only split, not parsed again — same merge")
    func historyIsCopySameResult() throws {
        let big = (0..<30).map { line($0, pad: SessionTranscriptCache.lineScanThreshold + 10) }
        let history = Data((big.joined(separator: "\n") + "\n").utf8)
        let incoming = Data(([line(29, pad: SessionTranscriptCache.lineScanThreshold + 10), line(30)]
            .joined(separator: "\n") + "\n").utf8)
        for mode in [SessionTranscriptCache.MergeMode.related, .continuation, .overlapOnly] {
            let a = SessionTranscriptCache.merge(history: history, incoming: incoming, mode: mode)
            let b = SessionTranscriptCache.merge(history: history, incoming: incoming, mode: mode, historyIsCopy: true)
            #expect(a != nil && a == b)
        }
    }

    @Test("grows: same head, and the old end where it was")
    func growsCheck() {
        let a = buffer(10), b = buffer(20)
        #expect(SessionTranscriptCache.grows(a, into: b))
        #expect(SessionTranscriptCache.grows(a, into: a))
        #expect(!SessionTranscriptCache.grows(b, into: a))
        #expect(!SessionTranscriptCache.grows(a, into: Data(buffer(20).dropFirst(1))))
        #expect(!SessionTranscriptCache.grows(Data(), into: a))
    }

    @Test("writes drain their autorelease pool")
    func workItemPools() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/AgentSessions.swift"), encoding: .utf8)
        #expect(src.contains("label: \"io.bromure.ac.transcript-cache\", qos: .utility,\n                                             autoreleaseFrequency: .workItem"))
        #expect(src.contains("historyIsCopy: true) else {"))
    }
}
