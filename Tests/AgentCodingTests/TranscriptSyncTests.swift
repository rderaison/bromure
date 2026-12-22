import Foundation
import Testing
@testable import bromure_ac

@Suite("Sync 2: a conversation read sends only what's missing")
struct TranscriptSyncTests {
    private func z(_ d: Data) -> Data? { try? (d as NSData).compressed(using: .zlib) as Data }
    private func unz(_ d: Data) -> Data? { try? (d as NSData).decompressed(using: .zlib) as Data }
    private func ask(_ server: Data, _ have: TranscriptSync.Copy?, page: Int? = nil) throws -> (reply: [String: Any], copy: TranscriptSync.Copy?) {
        // Over the wire and back, as JSON.
        func wire(_ o: [String: Any]) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: o)) as? [String: Any])
        }
        let r = try wire(TranscriptSync.reply(server, to: wire(TranscriptSync.request(have: have, page: page)), compress: z))
        return (r, TranscriptSync.apply(r, to: have, inflate: unz))
    }

    @Test("all of it, then nothing, then the lines added")
    func incremental() throws {
        let a = Data("one\ntwo\n".utf8), b = a + Data("trois é\n".utf8)
        let first = try #require(try ask(a, nil).copy)
        #expect(first.data == a && first.isWhole)
        let same = try ask(a, first)
        #expect(same.reply["z"] == nil && same.copy == first)
        let more = try ask(b, first)
        #expect(more.reply["from"] as? Int == a.count && more.copy?.data == b)
    }

    @Test("a last page starts at a line, and grows")
    func page() throws {
        let a = Data("one\ntwo\nthree\n".utf8)
        let p = try #require(try ask(a, nil, page: 7).copy)
        #expect(p.data == Data("three\n".utf8) && !p.isWhole)
        let b = a + Data("four\n".utf8)
        #expect(try ask(b, p, page: 7).copy == .init(start: p.start, data: Data("three\nfour\n".utf8)))
    }

    @Test("a conversation rewritten, or now shorter, is sent anew")
    func rewritten() throws {
        let have = TranscriptSync.Copy(start: 0, data: Data("one\ntwo\n".utf8))
        for now in ["ONE\ntwo\nthree\n", "one\n"] {
            #expect(try ask(Data(now.utf8), have).copy?.data == Data(now.utf8))
        }
    }

    @Test("bad requests and bad answers do no harm")
    func hostile() throws {
        let d = Data("one\n".utf8)
        for body: [String: Any] in [["start": -5, "end": 2, "sum": "x"], ["start": 3, "end": 1, "sum": "x"],
                                    ["start": 0, "end": Int.max, "sum": "x"], ["page": -1], ["page": Int.max]] {
            #expect(TranscriptSync.reply(d, to: body, compress: z)["from"] as? Int == 0)
        }
        for r: [String: Any] in [[:], ["size": 4, "from": 9], ["size": 4, "from": -1], ["size": 4, "from": 0],
                                 ["size": 4, "from": 0, "z": "???"], ["size": Int.max, "from": 0]] {
            #expect(TranscriptSync.apply(r, to: nil, inflate: unz) == nil)
        }
    }

    @Test("a client keeps the conversations used last, within its limit")
    func copies() {
        var c = TranscriptCopies(limit: 10)
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { c.put(id, .init(start: 0, data: Data(count: 4))) }
        #expect(c[ids[0]] == nil && c[ids[1]] != nil && c.bytes == 8)
        c.put(ids[0], .init(start: 0, data: Data(count: 50)))
        #expect(c[ids[0]] != nil && c[ids[2]] == nil)
    }

    @Test("a read is not a change; an Inbox message reads a page, never the whole")
    func wiring() throws {
        #expect(!ACAutomationServer.isMutating("POST", path: "/agent-sessions/x/transcript-sync"))
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let inbox = try String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/DecisionInbox+Remote.swift"), encoding: .utf8)
        #expect(inbox.contains("fetchSessionTranscriptTail(s.id, background: true)"))
    }

    @Test("every answer of the route says it's here, refusals too")
    func alwaysFlagged() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (file, end) in [("Sources/AgentCoding/AutomationServer.swift", "// Delegations across hosts."),
                            ("linux/ACLinux/Sources/ACLinux/Daemon.swift", "return await agentSessionTranscriptSync")] {
            let s = try String(contentsOf: top.appendingPathComponent(file), encoding: .utf8)
            let from = try #require(s.range(of: "p.hasSuffix(\"/transcript-sync\"):"))
            let route = s[from.upperBound...].prefix(upTo: try #require(s.range(of: end, range: from.upperBound..<s.endIndex)).lowerBound)
            let refusals = route.split(separator: "\n").filter { $0.contains("\"error\": \"") || $0.contains(".error(") }
            #expect(!refusals.isEmpty && refusals.allSatisfy { $0.contains("\"transcriptSync\": true") }, Comment(rawValue: file))
        }
    }

    @Test("a Sync 2 client isn't sent the security rows it fetches itself")
    func syncBody() {
        let rows = [["seq": 1]]
        let new = StatePushFeed.syncBody(["securityTimeline": rows, "securityTimelineHead": ["last": 1], "vms": []])
        #expect(new["securityTimeline"] == nil && new["vms"] != nil)
        #expect(StatePushFeed.syncBody(["securityTimeline": rows, "securityTimelineHead": NSNull()])["securityTimeline"] != nil)
    }
}
