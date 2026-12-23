import Foundation
import Testing
@testable import bromure_ac

/// A chat at work has its transcript read at every line the agent writes.
/// Only the new records are parsed, and it must say what a whole read says.
@Suite("A growing transcript, read record by record")
struct GrowingTranscriptTests {
    static let names = ["/mnt/bromure-share-1": "~/shop"]

    static func whole(_ data: Data, extra: Data = Data()) -> [TranscriptItem] {
        GuestSharePaths.rewrite(AgentTranscript.parse(data + extra), names: names)
    }

    static func line(_ o: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self)
    }

    static func message(_ role: String, _ content: Any, _ n: Int, _ more: [String: Any] = [:]) -> String {
        line(["type": role, "timestamp": String(format: "2026-12-23T10:%02d:%02d.000Z", n / 60, n % 60),
              "message": ["role": role, "content": content]].merging(more) { $1 })
    }

    static let question: [String: Any] = ["questions": [["question": "Which one?", "header": "Pick", "multiSelect": false,
                                                         "options": [["label": "A", "description": "a"]]]]]

    /// Everything that reaches back or forward: tool names, answers, a dump, `/clear`.
    static var records: [String] {
        [line(["type": "summary", "summary": "x"]),
         message("user", "Fix é\u{2028}the 日本 total 🎉", 1),
         message("assistant", [["type": "thinking", "thinking": "hm"], ["type": "text", "text": "In /mnt/bromure-share-1/a.ts"]], 2),
         message("assistant", [["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/home/ubuntu/a.ts"]]], 3),
         "", "not json",
         message("user", [["type": "tool_result", "tool_use_id": "t1", "content": "/mnt/bromure-share-1/b"]], 4),
         message("assistant", [["type": "tool_use", "id": "q1", "name": "AskUserQuestion", "input": question]], 5),
         message("assistant", [["type": "text", "text": "same second"]], 5),
         message("user", [["type": "tool_result", "tool_use_id": "q1", "content": "ok"]], 6,
                 ["toolUseResult": ["answers": ["Which one?": "A"]]]),
         line(["tool_name": "AskUserQuestion", "tool_input": question]),
         message("user", "<command-name>/clear</command-name>", 7),
         message("user", "Again", 8),
         message("assistant", [["type": "text", "text": "Done"]], 9)]
    }

    @Test("cut anywhere, it says what a whole read says", arguments: ["\n", "\r\n"])
    func everyCut(_ end: String) {
        let data = Data((Self.records.joined(separator: end) + end).utf8)
        let dump = Data(("\n" + Self.line(["tool_name": "AskUserQuestion", "tool_input": Self.question]) + "\n").utf8)
        for step in [1, 7, 64, 333] {
            let growing = GrowingTranscript()
            for n in stride(from: 0, through: data.count, by: step) + [data.count] {
                let extra = n % 3 == 0 ? dump : Data()
                #expect(growing.items(data.prefix(n), extra: extra, names: Self.names)
                        == Self.whole(data.prefix(n), extra: extra), "\(n) by \(step)")
            }
            #expect(growing.bytesRead == data.count, "each record once")
        }
    }

    @Test("an earlier page in front, another file, a shorter one, other names: read again")
    func changedInFront() {
        let growing = GrowingTranscript()
        let r = Self.records
        func d(_ a: ArraySlice<String>) -> Data { Data((a.joined(separator: "\n") + "\n").utf8) }
        for data in [d(r[3...6]), d(r[0...6]), d(r[0...3]), d(r[7...9]), Data(), (d(r[0...2]) + d(r[3...6]))[5...]] {
            #expect(growing.items(data, names: Self.names) == Self.whole(data))
        }
        let all = d(r[0...6])
        _ = growing.items(all, names: Self.names)
        #expect(growing.items(all, names: [:]) == GuestSharePaths.rewrite(AgentTranscript.parse(all), names: [:]))
    }

    @Test("another agent's transcript reads as it does whole, and Claude's after it")
    func otherAgents() {
        let codex = Data((Self.line(["timestamp": "2026-12-23T10:00:00.000Z", "type": "response_item",
                                     "payload": ["type": "message", "role": "assistant",
                                                 "content": [["type": "output_text", "text": "hi"]]]]) + "\n").utf8)
        let claude = Data((Self.records[1] + "\n").utf8)
        let growing = GrowingTranscript()
        for data in [claude, codex, codex + codex, claude] {
            let items = growing.items(data, names: Self.names)
            #expect(!items.isEmpty)
            #expect(items == Self.whole(data))
        }
    }

    @Test("records end where they did when the text was split by character")
    func recordEnds() {
        func reference(_ t: String) -> [Substring] { t.split { $0 == "\n" || $0 == "\r\n" } }
        var g = SystemRandomNumberGenerator()
        let parts = ["\n", "\n", "\r\n", "\r", "a", "é", "\u{301}", "\u{2028}", "\u{85}", "🎉", " "]
        for _ in 0..<500 {
            let t = (0..<Int.random(in: 0..<40, using: &g)).map { _ in parts.randomElement(using: &g)! }.joined()
            #expect(transcriptRecords(t) == reference(t), "\(t.debugDescription)")
            #expect(transcriptRecords(t, limit: 3) == Array(reference(t).prefix(3)))
        }
    }

    @Test("a chat nobody can see is read as seldom as one off stage")
    func unseenChat() {
        #expect(BeautifiedSessionModel.pollWait(working: true, background: false, unseen: false) == .milliseconds(400))
        #expect(BeautifiedSessionModel.pollWait(working: false, background: false, unseen: false) == .milliseconds(1200))
        #expect(BeautifiedSessionModel.pollWait(working: true, background: false, unseen: true) == .seconds(5))
        #expect(BeautifiedSessionModel.pollWait(working: true, background: true, unseen: false) == .seconds(5))
    }
}
