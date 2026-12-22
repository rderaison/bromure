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

extension AgentModTests {
    @Test func shortcutsAndLiveData() throws {
        let mod = try #require(AgentMod.parse("show_mod", panel))
        let session = UUID()
        let link = ModLink(session: session, mod: mod)
        let roundTrip = try #require(ModLink(URL(string: link.address)!))
        #expect(roundTrip.session == session && roundTrip.id == mod.id)
        #expect(link.path != ModLink(session: UUID(), mod: mod).path)
        for bad in [link.address + "?x=1", link.address + "/foo", "bromure://mod/invalid/ci",
                    "bromure://mod/\(session)/%2F", "bromure://mod/\(session)/.."] {
            #expect(ModLink(URL(string: bad)!) == nil)
        }
        let good = try #require(mod.updating(from: Data(#"{"id":"ci","title":"other","note":"fresh"}"#.utf8)))
        #expect(good.title == mod.title && good.actions == mod.actions && good.note == "fresh")
        for bad in [#"{"id":"another","title":"CI","note":"x"}"#,
                    #"{"id":"ci","title":"CI","media":[{"path":"/tmp/image.png"}]}"#,
                    #"{"id":"ci","title":"CI","rows":[{"label":"X","value":"Y","percent":123}]}"#] {
            #expect(mod.updating(from: Data(bad.utf8)) == nil)
        }
    }
}

extension AgentModTests {
    @Test func diagrams() throws {
        func panelWith(_ chart: String) -> AgentMod? {
            AgentMod.parse("show_mod", #"{"id":"report","title":"Release","charts":["# + chart + "]}")
        }
        let flow = #"{"title":"Flow","kind":"sankey","links":[{"source":"A","target":"B","value":12},{"source":"B","target":"C","value":10}]}"#
        let schedule = #"{"title":"Launch","kind":"gantt","tasks":[{"name":"A","start":"2028-02-29","end":"2028-02-29","progress":50},{"name":"B","start":"2028-03-01","end":"2028-03-03","dependsOn":["A"]}]}"#
        let report = try #require(panelWith(flow + "," + schedule))
        #expect(report.charts.first?.flowLevels == ["A":0, "B":1, "C":2])
        #expect(report.charts.last?.tasks.first?.progress == 50)
        #expect(report.charts.last?.tasks.last?.dependsOn == ["A"])
        for (input, old, replacement) in [(flow,"12","0"),(flow,"C","A"),(flow,"links","tasks"),
                                           (schedule,"2028","2027"),(schedule,"50","110"),
                                           (schedule,"2028-03-03","2028-01-01"),
                                           (schedule,#"["A"]"#,#"["B"]"#),(schedule,#"["A"]"#,#"["X"]"#)] {
            #expect(panelWith(input.replacingOccurrences(of: old, with: replacement)) == nil)
        }
    }
}

extension AgentModTests {
    private func donut(_ values: [Double], series: Int = 1) -> AgentMod? {
        let one = "{\"name\":\"S%\",\"values\":\(values)}"
        let all = (0..<series).map { one.replacingOccurrences(of: "%", with: "\($0)") }.joined(separator: ",")
        let labels = values.indices.map { "\"L\($0)\"" }.joined(separator: ",")
        return AgentMod.parse("show_mod", "{\"id\":\"d\",\"title\":\"T\",\"charts\":[{\"title\":\"Hosts\",\"kind\":\"donut\",\"labels\":[\(labels)],\"series\":[\(all)]}]}")
    }

    @Test func donutParts() throws {
        let six = try #require(donut([3, 0, 1, 2, 5, 4])?.charts.first?.slices)
        #expect(six.map(\.name) == ["L0", "L1", "L2", "L3", "L4", "L5"])
        // The smallest of more than six are one part; the rest keep their order.
        let many = try #require(donut([1, 9, 2, 8, 3, 7, 6, 5])?.charts.first?.slices)
        #expect(many.map(\.name) == ["L1", "L3", "L5", "L6", "L7", nil])
        #expect(many.last?.value == 6)
        #expect(donut([2, -1]) == nil && donut([0, 0]) == nil && donut([1, 2], series: 2) == nil)
    }

    @Test func chartsPairUp() throws {
        func plots(_ kinds: [String]) throws -> [AgentMod.Plot] {
            let all = kinds.map { $0 == "sankey"
                ? "{\"title\":\"F\",\"kind\":\"sankey\",\"links\":[{\"source\":\"A\",\"target\":\"B\",\"value\":1}]}"
                : "{\"title\":\"C\",\"kind\":\"\($0)\",\"labels\":[\"a\"],\"series\":[{\"name\":\"s\",\"values\":[1]}]}" }
            return try #require(AgentMod.parse("show_mod", "{\"id\":\"d\",\"title\":\"T\",\"charts\":[\(all.joined(separator: ","))]}")).charts
        }
        let four = try plots(["line", "donut", "bar", "area"]), mixed = try plots(["line", "sankey", "bar", "donut"])
        #expect(DashboardContent.lines(four, width: 1000) == [[0, 1], [2, 3]])
        #expect(DashboardContent.lines(four, width: 500) == [[0], [1], [2], [3]])
        #expect(DashboardContent.lines(mixed, width: 1000) == [[0], [1], [2, 3]])
    }

    @Test func changeSinceTheLastPoint() {
        #expect(ModStyle.change(from: 0, to: 5) == nil)
        #expect(ModStyle.change(from: 100, to: 100.05) == nil)
        #expect(ModStyle.change(from: 100, to: 112)?.hasPrefix("↑") == true)
        #expect(ModStyle.change(from: -10, to: -12)?.hasPrefix("↓") == true)
    }
}
