import Foundation
import Testing
@testable import bromure_ac

struct AgentModTests {
    let panel = #"{"id":"ci","title":"CI","rows":[{"label":"task","value":"green","percent":90}],"actions":[{"label":"Check","prompt":"Refresh"}]}"#

    @Test func transcript() throws {
        let line = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"mcp__display__show_mod","id":"mod1","input":\#(panel)}]}}"#
        let items = AgentTranscript.parse(Data(line.utf8), agent: "claude")
        #expect(AgentMod.latest(items).first?.title == "CI")
        let item = try #require(items.first)
        #expect(!TranscriptRow.isActivity(item))
    }

    @Test func ompDisplayWrite() throws {
        let args = ["path": "xd://mcp__display_show_mod", "content": panel]
        let call: [String: Any] = ["type": "toolCall", "name": "write", "id": "m", "arguments": args]
        let line: [String: Any] = ["type": "message", "message": ["role": "assistant", "content": [call]]]
        let items = AgentTranscript.parse(try JSONSerialization.data(withJSONObject: line), agent: "omp")
        let mod = try #require(AgentMod.latest(items).first)
        #expect(mod.actions?.first?.label == "Check")
        #expect(mod.actions?.first?.prompt == "Refresh")
        let item = try #require(items.first)
        #expect(!TranscriptRow.isActivity(item))
        #expect(AgentMod.parse("mcp__other_show_mod", panel) == nil)
    }

    @Test func richPanel() throws {
        let json = #"{"id":"metrics","title":"Load","charts":[{"title":"Throughput","kind":"area","unit":"req/s","labels":["a","b"],"series":[{"name":"Linux","values":[-1,2.5]}]}],"media":[{"path":"/tmp/frame.png"},{"path":"/tmp/demo.mp4"}],"files":[{"path":"/tmp/log.csv"}]}"#
        let mod = try #require(AgentMod.parse("mcp__display_show_mod", json))
        #expect(mod.rows.isEmpty)
        #expect(mod.charts.first?.series.first?.values == [-1, 2.5])
        #expect(mod.media.count == 2 && mod.files.count == 1)
        for (key, replacement) in [("2.5", "true"), ("-1,2.5", "1"), ("area", "html"),
                                   (#""a","b""#, #""a","a""#), ("/tmp/frame.png", "https://example.org/img.png"),
                                   ("demo.mp4", "page.html"), ("/tmp/log.csv", "../log.csv")] {
            #expect(AgentMod.parse("show_mod", json.replacingOccurrences(of: key, with: replacement)) == nil)
        }
    }

    @Test func revisions() {
        func item(_ id: Int, _ data: String) -> TranscriptItem {
            TranscriptItem(id: id, kind: .toolUse(name: "mcp__display__show_mod", summary: "", detail: data), timestamp: nil)
        }
        let mods = AgentMod.latest([item(1, panel), item(2, panel.replacingOccurrences(of: "green", with: "red")), item(3, "{}")])
        #expect(mods.count == 1)
        #expect(mods.first?.rows.first?.value == "red")
        #expect(mods.first?.actions?.first?.prompt == "Refresh")
        #expect(AgentMod.parse("other__show_mod", panel) == nil)
        for invalid in ["101", "-1", "true", "0.5"] {
            #expect(AgentMod.parse("display.show_mod", panel.replacingOccurrences(of: "90", with: invalid)) == nil)
        }
        #expect(AgentMod.parse("show_mod", panel + String(repeating: " ", count: 65536)) == nil)
    }
}
