import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Claude Code's chart tool (`mcp__easel__chart`) answers the agent with
/// text only: the chat draws the chart from the call's input.
@Suite("Easel chart cards")
struct EaselChartTests {
    /// The call as Claude Code logged it (a session on ark).
    static let arkCall = #"""
    {"by":["kind"],"combine":"sum","data":[
      {"kind":"App code","lines":96521,"part":"Shared (macOS + Linux)"},
      {"kind":"App code","lines":129586,"part":"macOS only"},
      {"kind":"App code","lines":30836,"part":"Linux only"},
      {"kind":"Tests","lines":9275,"part":"Shared (macOS + Linux)"},
      {"kind":"Tests","lines":64389,"part":"macOS only"},
      {"kind":"Tests","lines":21608,"part":"Linux only"}],
     "form":"bars","title":"Bromure AC Swift lines: shared vs. platform-only","unit":"lines","x":"part","y":["lines"]}
    """#

    private func spec(_ input: String) throws -> [String: Any] {
        guard case .chart(let text, _, _)? = DisplayRequest.parse(name: "mcp__easel__chart", detail: input) else {
            Issue.record("not a chart card"); return [:]
        }
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func values(_ spec: [String: Any]) -> [[String: Any]] {
        ((spec["data"] as? [String: Any])?["values"] as? [[String: Any]]) ?? []
    }

    private func encoding(_ spec: [String: Any]) -> [String: Any] {
        (spec["encoding"] as? [String: Any])
            ?? (((spec["layer"] as? [[String: Any]])?.first)?["encoding"] as? [String: Any]) ?? [:]
    }

    @Test("the chart from ark is a card: stacked bars, one per part, a series per kind")
    func arkChart() throws {
        let request = DisplayRequest.parse(name: "mcp__easel__chart", detail: Self.arkCall)
        guard case .chart(_, let title, let caption)? = request else { Issue.record("no card"); return }
        #expect(title == "Bromure AC Swift lines: shared vs. platform-only")
        #expect(caption == nil)
        let s = try spec(Self.arkCall)
        #expect(values(s).count == 6)
        let e = encoding(s)
        #expect((e["y"] as? [String: Any])?["field"] as? String == "x")
        #expect((e["y"] as? [String: Any])?["sort"] as? [String] == ["macOS only", "Shared (macOS + Linux)", "Linux only"])
        #expect((e["x"] as? [String: Any])?["stack"] as? String == "zero")
        #expect((e["x"] as? [String: Any])?["title"] as? String == "lines")
        #expect((e["color"] as? [String: Any])?["sort"] as? [String] == ["App code", "Tests"])
        #expect(e["yOffset"] == nil)
        #if !canImport(ACLinux)   // the chat's rows: no chat on screen on a Linux server
        // A card, not activity folded into "3 commands · …".
        let item = TranscriptItem(id: 1, kind: .toolUse(name: "mcp__easel__chart", summary: "", detail: Self.arkCall))
        #expect(!TranscriptRow.isActivity(item))
        #endif
    }

    @Test("easel is read whatever the agent calls MCP tools; someone else's chart isn't")
    func names() {
        for n in ["mcp__easel__chart", "easel__chart", "easel.chart", "MCP__Easel__Chart"] {
            #expect(DisplayRequest.parse(name: n, detail: Self.arkCall) != nil, Comment(rawValue: n))
        }
        #expect(DisplayRequest.parse(name: "mcp__other__chart", detail: Self.arkCall) == nil)
        #expect(DisplayRequest.parse(name: "mcp__noteasel__chart", detail: Self.arkCall) == nil)
        #expect(DisplayRequest.parse(name: "mcp__my_easel__chart", detail: Self.arkCall) == nil)
    }

    @Test("a chart of the previous result, or of one named by id, stays a tool row")
    func nothingToDraw() throws {
        for detail in [#"{"x":"day","y":["n"]}"#, #"{"data":"r3","x":"day"}"#, #"{"data":[]}"#, "not json"] {
            #expect(DisplayRequest.parse(name: "mcp__easel__chart", detail: detail) == nil, Comment(rawValue: detail))
        }
        // y and by as one column rather than a list.
        let lone = try spec(#"{"data":[{"d":"a","k":"p","v":1},{"d":"b","k":"q","v":2}],"x":"d","y":"v","by":"k"}"#)
        #expect(values(lone).map { $0["s"] as? String } == ["p", "q"])
        // A column that isn't in the table: nothing guessed.
        #expect(DisplayRequest.parse(name: "mcp__easel__chart",
                                     detail: #"{"data":[{"a":"x","b":1}],"x":"nope","y":["b"]}"#) == nil)
    }

    @Test("a table as text: CSV, TSV, markdown, psql, mysql, aligned output")
    func textTables() throws {
        let tables = [
            "name,n\nalpha,3\n\"be, ta\",5\n",
            "name\tn\nalpha\t3\nbe, ta\t5",
            "| name | n |\n|---|--:|\n| alpha | 3 |\n| be, ta | 5 |",
            " name   | n\n--------+---\n alpha  | 3\n be, ta | 5\n(2 rows)",
            "+--------+---+\n| name   | n |\n+--------+---+\n| alpha  | 3 |\n| be, ta | 5 |\n+--------+---+",
            "name     n\nalpha    3\nbe, ta   5",
        ]
        for t in tables {
            let table = try #require(EaselChart.table(t), Comment(rawValue: t))
            #expect(table.columns == ["name", "n"], Comment(rawValue: t))
            #expect(table.rows.map { $0["name"] as? String } == ["alpha", "be, ta"], Comment(rawValue: t))
            #expect(table.rows.map { EaselChart.number($0["n"]) } == [3, 5], Comment(rawValue: t))
        }
        // x and y left out: one column of names beside one of numbers.
        let s = try spec(#"{"data":"name,n\nalpha,3\nbeta,5"}"#)
        #expect(values(s).map { $0["v"] as? Double } == [3, 5])
        #expect(s["mark"] as? [String: Any] != nil)
    }

    @Test("numbers keep their units; a date isn't a number")
    func numbers() {
        #expect(EaselChart.number("1,234") == 1234)
        #expect(EaselChart.number("12 ms") == 12)
        #expect(EaselChart.number("45%") == 45)
        #expect(EaselChart.number("$3.20") == 3.2)
        #expect(EaselChart.number("-2.5e3") == -2500)
        #expect(EaselChart.number(7) == 7)
        #expect(EaselChart.number("2026-09-07") == nil)
        #expect(EaselChart.number("n/a") == nil)
    }

    @Test("times: ISO dates and epochs on a UTC line, shown as written")
    func timeline() throws {
        let call = #"""
        {"data":[{"day":"2026-09-08 12:00","p50":"9 ms"},{"day":"2026-09-07 12:00","p50":"7 ms"},
                 {"day":"2026-09-09T12:00:00+02:00","p50":"8 ms"}],
         "x":"day","y":["p50"],"unit":"ms","marks":[{"at":"2026-09-08","label":"deploy"},{"at":"soon"}]}
        """#
        let s = try spec(call)
        let layers = try #require(s["layer"] as? [[String: Any]])
        #expect(layers.count == 3)
        let x = try #require(encoding(s)["x"] as? [String: Any])
        #expect(x["type"] as? String == "temporal")
        #expect((x["scale"] as? [String: Any])?["type"] as? String == "utc")
        let main = try #require(layers.first)
        #expect((main["mark"] as? [String: Any])?["type"] as? String == "line")
        #expect(values(s).map { $0["t"] as? String } == ["2026-09-08T12:00Z", "2026-09-07T12:00Z", "2026-09-09T12:00:00+02:00"])
        let events = (layers[1]["data"] as? [String: Any])?["values"] as? [[String: Any]]
        #expect(events?.count == 1)
        #expect(EaselChart.time("2026-09-07 12:00", local: true) as? String == "2026-09-07T12:00")
        #expect(EaselChart.time("2026-09", local: true) as? String == "2026-09-01T00:00")
        #expect(EaselChart.time(1_788_739_200, local: false) as? Double == 1_788_739_200_000)
        #expect(EaselChart.time("2026-W37", local: false) == nil)
    }

    @Test("a share: the largest parts and one for the rest")
    func share() throws {
        let rows = (1...10).map { #"{"k":"p\#($0)","v":\#($0)}"# }.joined(separator: ",")
        let call = #"{"data":[\#(rows)],"x":"k","y":["v"],"form":"share","top":3}"#
        guard case .chart(_, _, let caption)? = DisplayRequest.parse(name: "mcp__easel__chart", detail: call) else {
            Issue.record("no card"); return
        }
        #expect(caption == nil)
        let v = values(try spec(call))
        #expect(v.map { $0["part"] as? String } == ["p10", "p9", "p8", "7 others"])
        #expect(v.map { $0["v"] as? Double } == [10, 9, 8, 28])
    }

    @Test("series whose joined labels read alike stay apart, told apart by their labels")
    func seriesIdentity() throws {
        let data = #"[{"d":"a","region":"North · East","segment":"Retail","v":4},"#
            + #"{"d":"a","region":"North","segment":"East · Retail","v":9}]"#
        let v = values(try spec(#"{"data":\#(data),"x":"d","y":["v"],"by":["region","segment"],"combine":"sum"}"#))
        #expect(v.map { $0["v"] as? Double } == [4, 9])
        #expect(v.map { $0["s"] as? String } == ["North · East · Retail", "North · East · Retail (2)"])
        // With several ys the y column joins the label too: ("p · v", w) and
        // ("p", "v · w") both read "p · v · w".
        let multi = #"[{"d":"a","k":"p · v","w":1,"v · w":2},{"d":"a","k":"p","w":3,"v · w":4}]"#
        let m = values(try spec(#"{"data":\#(multi),"x":"d","y":["w","v · w"],"by":["k"],"combine":"sum"}"#))
        #expect(m.map { $0["v"] as? Double } == [1, 2, 3, 4])
        #expect(m.map { $0["s"] as? String } == ["p · v · w", "p · v · v · w", "p · w", "p · v · w (2)"])
    }

    @Test("a share sums the rows that repeat a part (no combine)")
    func shareSumsRepeats() throws {
        let data = #"[{"k":"A","v":5},{"k":"A","v":5},{"k":"B","v":5}]"#
        let v = values(try spec(#"{"data":\#(data),"x":"k","y":["v"],"form":"share"}"#))
        #expect(v.map { $0["part"] as? String } == ["A", "B"])
        #expect(v.map { $0["v"] as? Double } == [10, 5])
        // Said how they combine: as said.
        let max = values(try spec(#"{"data":\#(data),"x":"k","y":["v"],"form":"share","combine":"max"}"#))
        #expect(max.map { $0["v"] as? Double } == [5, 5])
    }

    @Test("bars: the largest 24, and a note on the rest")
    func topBars() throws {
        let rows = (1...30).map { #"{"k":"c\#($0)","v":\#($0)}"# }.joined(separator: ",")
        let call = #"{"data":[\#(rows)],"x":"k","y":["v"]}"#
        guard case .chart(_, _, let caption)? = DisplayRequest.parse(name: "mcp__easel__chart", detail: call) else {
            Issue.record("no card"); return
        }
        #expect(caption == "6 more not shown")
        let s = try spec(call)
        #expect(values(s).count == 24)
        #expect(((encoding(s)["y"] as? [String: Any])?["sort"] as? [String])?.first == "c30")
    }

    @Test("a log scale leaves out values at or below zero, and says so")
    func logScale() throws {
        let call = #"{"data":[{"t":"2026-01-01","v":0},{"t":"2026-01-02","v":10},{"t":"2026-01-03","v":-1}],"x":"t","y":["v"],"log":true}"#
        guard case .chart(_, _, let caption)? = DisplayRequest.parse(name: "mcp__easel__chart", detail: call) else {
            Issue.record("no card"); return
        }
        #expect(caption == "2 values at or below zero left out")
        let s = try spec(call)
        #expect(values(s).count == 1)
        #expect(((encoding(s)["y"] as? [String: Any])?["scale"] as? [String: Any])?["type"] as? String == "log")
    }

    @Test("rows sharing an x and a series combine as asked")
    func combine() throws {
        let data = #"[{"d":"a","v":2},{"d":"a","v":6},{"d":"b","v":1}]"#
        for (how, a) in [("sum", 8.0), ("mean", 4), ("max", 6), ("min", 2)] {
            let v = values(try spec(#"{"data":\#(data),"x":"d","y":["v"],"combine":"\#(how)"}"#))
            #expect(v.first { $0["x"] as? String == "a" }?["v"] as? Double == a, Comment(rawValue: how))
        }
    }

    // MARK: Every form draws

    static let forms: [String] = {
        let days = (1...12).map { String(format: "2026-09-%02d", $0) }
        let series = (1...12).flatMap { d in ["api", "db", "web"].map { #"{"day":"\#(days[d - 1])","svc":"\#($0)","ms":\#(d * 3)}"# } }
            .joined(separator: ",")
        let ts = #"{"data":[\#(series)],"x":"day","y":["ms"],"by":["svc"],"unit":"ms""#
        return [
            arkCall,
            #"{"data":[{"a":"x","b":1},{"a":"y","b":2}],"x":"a","y":["b"],"form":"bars"}"#,
            ts + "}",
            ts + #","form":"line","log":true,"marks":[{"at":"2026-09-05","label":"deploy"}],"zone":"local"}"#,
            ts + #","form":"columns","combine":"sum"}"#,
            ts + #","form":"columns","combine":"max"}"#,
            ts + #","form":"sparks"}"#,
            ts + #","form":"share"}"#,
            #"{"data":[{"r":"eu","a":1,"b":2},{"r":"us","a":3,"b":4}],"x":"r","y":["a","b"]}"#,
            #"{"data":"week,n\n2026-W36,3\n2026-W37,5","x":"week","y":["n"],"form":"line"}"#,
        ]
    }()

    #if canImport(JavaScriptCore)
    /// Each form's spec, compiled and rendered by the Vega-Lite and Vega the
    /// app bundles, with no error and no warning.
    @Test("every form's spec compiles and renders in the bundled Vega-Lite", arguments: forms)
    func compiles(_ call: String) throws {
        guard case .chart(let spec, _, _)? = DisplayRequest.parse(name: "mcp__easel__chart", detail: call) else {
            Issue.record("no card"); return
        }
        let ctx = try #require(Self.vega())
        ctx.setObject(spec, forKeyedSubscript: "specText" as NSString)
        ctx.evaluateScript("""
        var warnings = [], svg = null, failure = null;
        try {
          // As the card does (VegaRenderer.initScript): no warning with them.
          var s = JSON.parse(specText);
          if (s.width === undefined) s.width = 'container';
          if (s.autosize === undefined) s.autosize = { type: 'fit', contains: 'padding' };
          // Bars down the side are as tall as they are many: fit sizes the
          // width only, which Vega-Lite says of any such chart.
          var benign = ['Dropping "fit-y" because spec has discrete height.'];
          var logger = { level: function() { return this; },
                         warn: function() { var w = [].slice.call(arguments).join(' '); if (benign.indexOf(w) < 0) warnings.push(w); return this; },
                         info: function() { return this; }, debug: function() { return this; },
                         error: function() { warnings.push('error: ' + [].slice.call(arguments).join(' ')); return this; } };
          vegaLite.compile(s, { logger: logger });
          // Drawn, at a width (there's no page here to size a container).
          if (s.width === 'container') s.width = 400;
          var compiled = vegaLite.compile(s).spec;
          new vega.View(vega.parse(compiled), { renderer: 'none' }).toSVG()
            .then(function(t) { svg = t; }, function(e) { failure = String(e); });
        } catch (e) { failure = String(e); }
        """)
        #expect(ctx.exception == nil, Comment(rawValue: String(describing: ctx.exception)))
        #expect(ctx.objectForKeyedSubscript("failure").isNull, Comment(rawValue: ctx.objectForKeyedSubscript("failure").toString()))
        #expect(ctx.objectForKeyedSubscript("warnings").toArray().isEmpty,
                Comment(rawValue: ctx.objectForKeyedSubscript("warnings").toString()))
        let svg = ctx.objectForKeyedSubscript("svg")
        #expect(svg?.isString == true && (svg?.toString().contains("<svg") ?? false))
    }

    private static func vega() -> JSContext? {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding/Resources/vega")
        guard let ctx = JSContext() else { return nil }
        ctx.evaluateScript("""
        var self = this, window = this;
        var structuredClone = function(o) { return JSON.parse(JSON.stringify(o)); };
        """)
        for lib in ["vega.min", "vega-lite.min"] {
            guard let js = try? String(contentsOf: dir.appendingPathComponent(lib + ".js"), encoding: .utf8) else { return nil }
            ctx.evaluateScript(js)
        }
        return ctx.exception == nil ? ctx : nil
    }
    #endif
}
