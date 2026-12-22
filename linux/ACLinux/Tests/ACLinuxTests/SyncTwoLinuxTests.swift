import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux

// Sync 2 on the Linux daemon: typing goes first for a guest connection,
// a Sync 2 subscriber's state leaves out the security rows it fetches by
// itself, and a conversation syncs by what the client is missing.

extension GuestShellTests {
    @Test("a .user waiter gets the next connection before .background ones that came first")
    func aUserWaiterGoesFirst() async throws {
        let (stream, sink) = AsyncStream<VsockConnection>.makeStream()
        let shell = await GuestShell(cid: 42, connections: stream)
        let served = NIOLockedValueBox<[String]>([])
        func waiter(_ name: String, _ priority: GuestPriority) -> Task<Void, Never> {
            Task {
                let c = await GuestPriority.$current.withValue(priority) {
                    await shell.connection(timeout: .seconds(10))
                }
                if c != nil { served.withLockedValue { $0.append(name) } }
            }
        }
        // Two background reads wait first, then what the user typed.
        let first = waiter("background 1", .background)
        try await Task.sleep(for: .milliseconds(50))
        let second = waiter("background 2", .background)
        try await Task.sleep(for: .milliseconds(50))
        let typed = waiter("user", .user)
        try await Task.sleep(for: .milliseconds(50))
        // One connection at a time comes free.
        var far: [Int32] = []
        for _ in 0..<3 {
            let (c, f) = try await pair()
            far.append(f)
            sink.yield(c)
            try await Task.sleep(for: .milliseconds(50))
        }
        for t in [first, second, typed] { await t.value }
        #expect(served.withLockedValue { $0 } == ["user", "background 1", "background 2"],
                "highest priority first, then who came first")
        await shell.stop()
        for f in far { close(f) }
    }
}

extension StateFeedTests {
    @Test("a Sync 2 subscriber's whole frame and deltas leave out securityTimeline; an older one's keep it")
    func aSync2SubscriberGetsNoSecurityRows() async throws {
        let feed = StateFeed(), src = Source()
        src.set("securityTimelineHead", ["seq": 1])
        src.set("securityTimeline", .array([["id": 1, "what": "blocked"]]))
        feed.subscribe { src.build() }
        feed.subscribe(compact: true) { src.build() }
        defer { feed.unsubscribe(); feed.unsubscribe(compact: true) }
        let first = await feed.wait(after: 0, timeout: .seconds(5))

        let older = try Self.decode(try #require(feed.wholeFrame()).frame).json
        let sync2 = try Self.decode(try #require(feed.wholeFrame(compact: true)).frame).json
        #expect(older["securityTimeline"] != nil)
        #expect(sync2["securityTimeline"] == nil, "Sync 2 fetches the rows by itself")
        #expect(sync2["securityTimelineHead"] != nil && sync2["tasks"] == .array([]), "the rest is there")

        // The rows change, and another section with them.
        src.set("securityTimelineHead", ["seq": 2])
        src.set("securityTimeline", .array([["id": 1, "what": "blocked"], ["id": 2, "what": "allowed"]]))
        src.set("tasks", .array(["t1"]))
        let end = await feed.wait(after: first, timeout: .seconds(5))
        #expect(end == first + 1)

        let olderDelta = try #require(feed.deltas(after: first, through: end)?.first)
        let od = try Self.decode(olderDelta)
        #expect(od.delta && od.json["set"]?["securityTimeline"] != nil && od.json["set"]?["tasks"] == .array(["t1"]))

        let syncDelta = try #require(feed.deltas(after: first, through: end, compact: true)?.first)
        let sd = try Self.decode(syncDelta)
        let text = String(decoding: try JSONEncoder().encode(sd.json), as: UTF8.self)
        #expect(sd.delta && !text.contains("\"securityTimeline\""), "no rows in a Sync 2 delta: \(text)")
        #expect(text.contains("t1"), "the other change still comes: \(text)")
        // Applied to its whole frame, it gives the new state without the rows.
        if sd.json["set"] == nil, let packet = sd.json.foundationObject as? [String: Any],
           let base = sync2.foundationObject as? [String: Any] {
            let state = try #require(StatePatch.apply(packet, to: base))
            #expect(state["securityTimeline"] == nil)
            #expect(JSONValue(foundation: state)?["tasks"] == .array(["t1"]))
        }
    }
}

/// POST /agent-sessions/{id}/transcript-sync: the client says which bytes
/// it holds and gets only what came after them.
@Suite("Sync 2: transcript-sync")
struct TranscriptSyncLinuxTests {
    static func body(_ r: ControlResponse) throws -> [String: Any] {
        try #require(r.body.foundationObject as? [String: Any])
    }
    static func inflate(_ z: Data) -> Data? { NPMRegistryTransforms.inflateRaw(z, limit: 1 << 24) }

    @Test("only the bytes added since the client's copy come back, and they apply to it")
    func onlyTheAddedBytes() throws {
        let start = Data("{\"a\":1}\n{\"b\":2}\n".utf8)
        let added = Data("{\"c\":3}\n".utf8)

        // Nothing held: all of it.
        let r0 = Daemon.transcriptSyncReply(start, TranscriptSync.request(have: nil))
        #expect(r0.status == 200 && r0.body["transcriptSync"] == .bool(true))
        let held = try #require(TranscriptSync.apply(try Self.body(r0), to: nil, inflate: Self.inflate))
        #expect(held.data == start)

        // It grew: only the new line.
        let r1 = Daemon.transcriptSyncReply(start + added, TranscriptSync.request(have: held))
        let o1 = try Self.body(r1)
        #expect((o1["from"] as? NSNumber)?.intValue == start.count)
        #expect((o1["size"] as? NSNumber)?.intValue == start.count + added.count)
        let z = try #require((o1["z"] as? String).flatMap { Data(base64Encoded: $0) })
        #expect(Self.inflate(z) == added, "just the added bytes")
        let now = try #require(TranscriptSync.apply(o1, to: held, inflate: Self.inflate))
        #expect(now.data == start + added)

        // Up to date: nothing to send.
        let o2 = try Self.body(Daemon.transcriptSyncReply(start + added, TranscriptSync.request(have: now)))
        #expect((o2["from"] as? NSNumber)?.intValue == start.count + added.count && o2["z"] == nil)

        // What the client holds no longer stands (same length, other bytes): all of it again.
        let stale = TranscriptSync.Copy(start: 0, data: Data("{\"a\":9}\n{\"b\":2}\n".utf8))
        let o3 = try Self.body(Daemon.transcriptSyncReply(start + added, TranscriptSync.request(have: stale)))
        #expect((o3["from"] as? NSNumber)?.intValue == 0)
        #expect(TranscriptSync.apply(o3, to: stale, inflate: Self.inflate)?.data == start + added)

        // No conversation: 404, still marked as a transcript-sync answer.
        let none = Daemon.transcriptSyncReply(nil, [:])
        #expect(none.status == 404 && none.body["transcriptSync"] == .bool(true))
    }

    @Test("a transcript read isn't a mutation")
    func notAMutation() {
        #expect(!StateGeneration.isMutating("POST", path: "/agent-sessions/\(UUID())/transcript-sync"))
        #expect(StateGeneration.isMutating("POST", path: "/agent-sessions/\(UUID())/resume"))
    }
}

extension DaemonGlobalSuites {
    @Suite("Sync 2: the transcript-sync route", .serialized)
    struct TranscriptSyncRouteTests {
        @Test("the route answers for a session id, and refuses a bad one")
        func theRoute() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let unknown = await d.handle(ControlRequest(method: "POST", path: "/agent-sessions/\(UUID())/transcript-sync",
                                                        body: .object(["start": 0, "end": 0])))
            #expect(unknown.status == 404 && unknown.body["transcriptSync"] == .bool(true), "\(unknown.body)")
            let bad = await d.handle(ControlRequest(method: "POST", path: "/agent-sessions/nope/transcript-sync",
                                                    body: .object([:])))
            #expect(bad.status == 400)
            await d.shutdown()
        }
    }
}
