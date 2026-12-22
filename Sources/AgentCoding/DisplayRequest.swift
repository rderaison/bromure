import Foundation

/// What an agent asked to show, read from its tool call.
enum DisplayRequest: Equatable {
    case media(path: String, title: String?, caption: String?)
    case chart(spec: String, title: String?, caption: String?)
    /// A file handed to the user to download (`send_file`).
    case file(path: String, note: String?)

    /// A display-MCP call, whatever the agent calls MCP tools
    /// (`mcp__display__show_chart`, `display__show_chart`, `display.show_chart`…).
    static func parse(name: String, detail: String) -> DisplayRequest? {
        if EaselChart.isEasel(name) { return EaselChart.request(detail: detail) }
        let n = name.lowercased()
        let media = n.hasSuffix("show_media"), chart = n.hasSuffix("show_chart"), send = n.hasSuffix("send_file")
        guard media || chart || send,
              n.contains("display") || n == "show_media" || n == "show_chart" || n == "send_file",
              let d = detail.data(using: .utf8),
              let input = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return nil }
        if send {
            guard let path = input["path"] as? String, path.hasPrefix("/") else { return nil }
            return .file(path: path, note: (input["note"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
        let title = (input["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let caption = (input["caption"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if media {
            guard let path = input["path"] as? String, path.hasPrefix("/") else { return nil }
            return .media(path: path, title: title, caption: caption)
        }
        // The spec may come as an object or as a JSON string.
        var spec: Any? = input["spec"]
        if let s = spec as? String, let d = s.data(using: .utf8) { spec = try? JSONSerialization.jsonObject(with: d) }
        guard let obj = spec as? [String: Any],
              let json = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: json, encoding: .utf8) else { return nil }
        return .chart(spec: text, title: title, caption: caption)
    }

    var title: String? {
        switch self {
        case .media(_, let t, _), .chart(_, let t, _): return t
        case .file(let path, _): return (path as NSString).lastPathComponent
        }
    }
    var caption: String? {
        switch self {
        case .media(_, _, let c), .chart(_, _, let c): return c
        case .file(_, let note): return note
        }
    }
}

// MARK: Claude Code's chart tool (easel)

/// Claude Code's chart tool (`mcp__easel__chart`, a mod's tool) draws the
/// chart in Claude's own terminal and answers the agent with text only. The
/// call's input is all a chat has to draw from, so it's read here into a
/// Vega-Lite spec and shown as a chart card, like the display MCP's.
/// Only a table passed in the call can be drawn: when `data` is left out
/// (the previous tool result) or names an earlier result by id, the call
/// stays a plain tool row.
enum EaselChart {
    static func isEasel(_ name: String) -> Bool {
        let n = name.lowercased()
        return n == "easel__chart" || n.hasSuffix("__easel__chart")
            || n == "easel.chart" || n.hasSuffix(".easel.chart")
    }

    /// A row is drawn again and again (and asked whether it's activity):
    /// the table is read once per call.
    private final class Box { let request: DisplayRequest?; init(_ r: DisplayRequest?) { request = r } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 64; return c }()

    static func request(detail: String) -> DisplayRequest? {
        if let hit = cache.object(forKey: detail as NSString) { return hit.request }
        let r = read(detail: detail)
        cache.setObject(Box(r), forKey: detail as NSString)
        return r
    }

    private static func read(detail: String) -> DisplayRequest? {
        guard let d = detail.data(using: .utf8),
              let input = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let (spec, note) = spec(input),
              JSONSerialization.isValidJSONObject(spec),
              let json = try? JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys]),
              let text = String(data: json, encoding: .utf8) else { return nil }
        let title = (input["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .chart(spec: text, title: title, caption: note)
    }

    // MARK: The table

    struct Table {
        var columns: [String]
        var rows: [[String: Any]]
    }

    /// `data` as records, or as text: CSV, TSV, a markdown or SQL table, or
    /// aligned shell output. nil for anything else (an earlier result's id).
    static func table(_ data: Any?) -> Table? {
        if let records = data as? [[String: Any]], !records.isEmpty {
            var columns: [String] = [], seen = Set<String>()
            for r in records { for k in r.keys.sorted() where seen.insert(k).inserted { columns.append(k) } }
            return Table(columns: columns, rows: records)
        }
        if let text = data as? String { return parse(text: text) }
        return nil
    }

    static func parse(text: String) -> Table? {
        var lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // Rules and borders (markdown's |---|, psql's ---+---, mysql's
        // +---+), and psql's "(3 rows)".
        lines.removeAll { l in
            l.allSatisfy { "-+=:| ".contains($0) }
                || l.range(of: #"^\(\d+ rows?\)$"#, options: .regularExpression) != nil
        }
        guard lines.count >= 2 else { return nil }
        let split: (String) -> [String]
        if lines[0].contains("|") {
            split = { l in
                var cells = l.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if cells.first == "" { cells.removeFirst() }
                if cells.last == "" { cells.removeLast() }
                return cells
            }
        } else if lines[0].contains("\t") {
            split = { $0.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) } }
        } else if lines[0].contains(",") {
            split = csvFields
        } else {
            // Aligned output: columns two spaces apart, or one where the
            // header has no wider gap.
            let gap = lines[0].range(of: #"\S\s{2,}\S"#, options: .regularExpression) != nil ? #"\s{2,}"# : #"\s+"#
            split = { $0.replacingOccurrences(of: gap, with: "\u{1F}", options: .regularExpression)
                        .components(separatedBy: "\u{1F}") }
        }
        let header = split(lines[0])
        guard header.count >= 2, !header.contains(""), Set(header).count == header.count else { return nil }
        var rows: [[String: Any]] = []
        for l in lines.dropFirst() {
            let cells = split(l)
            guard cells.count == header.count else { continue }
            var row: [String: Any] = [:]
            for (k, v) in zip(header, cells) { row[k] = v }
            rows.append(row)
        }
        return rows.isEmpty ? nil : Table(columns: header, rows: rows)
    }

    static func csvFields(_ line: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false
        let cs = Array(line)
        var i = 0
        while i < cs.count {
            let c = cs[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < cs.count, cs[i + 1] == "\"" { cur.append("\""); i += 1 } else { quoted = false }
                } else {
                    cur.append(c)
                }
            } else if c == "\"" {
                quoted = true
            } else if c == "," {
                out.append(cur.trimmingCharacters(in: .whitespaces)); cur = ""
            } else {
                cur.append(c)
            }
            i += 1
        }
        out.append(cur.trimmingCharacters(in: .whitespaces))
        return out
    }

    // MARK: Values

    /// A number, bare or with its unit ("1,234", "12 ms", "45%", "$3.20").
    static func number(_ v: Any?) -> Double? {
        if let s = v as? String {
            let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
            guard let r = t.range(of: #"^[-+]?[$€£]?\s*[-+]?(\d+(\.\d*)?|\.\d+)([eE][-+]?\d+)?"#,
                                  options: .regularExpression),
                  t[r.upperBound...].range(of: #"^\s*[A-Za-z%/µ°]*\s*$"#, options: .regularExpression) != nil,
                  let d = Double(t[r].filter { "0123456789.eE+-".contains($0) }), d.isFinite
            else { return nil }
            return d
        }
        guard let n = v as? NSNumber else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    static func label(_ v: Any?) -> String {
        if let s = v as? String { return s.trimmingCharacters(in: .whitespaces) }
        if let n = v as? NSNumber {
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : "\(d)"
        }
        return ""
    }

    /// A time along x as Vega-Lite reads it: an ISO 8601 string, or epoch
    /// milliseconds. A time naming no zone is shown as written: read as
    /// UTC on the UTC scale, as local time on the local one.
    static func time(_ v: Any?, local: Bool) -> Any? {
        func epoch(_ d: Double) -> Double? {
            if d >= 1e9 && d < 1e10 { return d * 1000 }
            if d >= 1e12 && d < 1e13 { return d }
            return nil
        }
        if v is String == false, let n = v as? NSNumber { return epoch(n.doubleValue) }
        guard let raw = v as? String else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.range(of: #"^\d{10}(\d{3})?$"#, options: .regularExpression) != nil, let d = Double(s) { return epoch(d) }
        guard s.range(of: #"^\d{4}-\d{2}(-\d{2}([T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?)?)?$"#,
                      options: .regularExpression) != nil else { return nil }
        var t = s.replacingOccurrences(of: " ", with: "T")
        if t.contains("T") {
            let zoned = t.hasSuffix("Z") || t.range(of: #"[+-]\d{2}:?\d{2}$"#, options: .regularExpression) != nil
            if !zoned && !local { t += "Z" }
            return t
        }
        if t.count == 7 { t += "-01" }
        return local ? t + "T00:00" : t
    }

    /// Sorts times as they fall: ISO strings of one form sort as text.
    static func earlier(_ a: Any?, _ b: Any?) -> Bool {
        if let x = a as? Double, let y = b as? Double { return x < y }
        if let x = a as? String, let y = b as? String { return x < y }
        return false
    }

    // MARK: The spec

    private struct Point {
        var x: String
        var t: Any?
        var s: String
        var values: [Double]
    }

    /// The Vega-Lite spec for an easel call, and a note on what was left out.
    static func spec(_ input: [String: Any]) -> ([String: Any], String?)? {
        guard let table = table(input["data"]) else { return nil }
        /// A list of columns, or one alone.
        func columns(_ v: Any?) -> [String]? { (v as? [String]) ?? (v as? String).map { [$0] } }
        let by = columns(input["by"]) ?? []
        guard by.allSatisfy(table.columns.contains) else { return nil }
        func isNumeric(_ c: String) -> Bool {
            table.rows.contains { number($0[c]) != nil }
                && table.rows.allSatisfy { $0[c] == nil || number($0[c]) != nil }
        }
        // Left out where there is one way to read the table.
        var xName = input["x"] as? String
        if xName == nil {
            let names = table.columns.filter { !by.contains($0) && !isNumeric($0) }
            guard names.count == 1 else { return nil }
            xName = names[0]
        }
        guard let x = xName, table.columns.contains(x) else { return nil }
        let askedY = columns(input["y"]) ?? []
        var ys = askedY.filter { table.columns.contains($0) && $0 != x }
        if askedY.isEmpty {
            ys = table.columns.filter { $0 != x && !by.contains($0) && isNumeric($0) }
        }
        guard !ys.isEmpty else { return nil }

        let local = (input["zone"] as? String) == "local"
        let times = table.rows.map { time($0[x], local: local) }
        let isTime = times.allSatisfy { $0 != nil }
        let combine = input["combine"] as? String
        let unit = (input["unit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let log = (input["log"] as? Bool) ?? false
        let top = (input["top"] as? Int).map { max(1, $0) }
        var form = (input["form"] as? String) ?? (isTime ? "line" : "bars")
        if !["line", "columns", "bars", "sparks", "share"].contains(form) { form = isTime ? "line" : "bars" }
        // Lines, columns and sparks run over times: over names, bars.
        if ["line", "columns", "sparks"].contains(form), !isTime,
           !table.rows.contains(where: { label($0[x]).contains(where: \.isNumber) }) { form = "bars" }

        // One value per x and series. A series is its by values and its y
        // column, not its label: ("North · East", "Retail") and ("North",
        // "East · Retail") read alike joined, and stay two series, the
        // second's label told apart.
        struct PointKey: Hashable { let x: String; let series: [String] }
        var order: [PointKey] = [], points: [PointKey: Point] = [:]
        var seriesLabels: [[String]: String] = [:], usedLabels = Set<String>()
        func seriesName(_ id: [String], _ base: String) -> String {
            if let known = seriesLabels[id] { return known }
            var name = base, n = 2
            while usedLabels.contains(name) { name = "\(base) (\(n))"; n += 1 }
            usedLabels.insert(name)
            seriesLabels[id] = name
            return name
        }
        for (i, row) in table.rows.enumerated() {
            let xl = label(row[x])
            guard !xl.isEmpty else { continue }
            let groupValues = by.map { label(row[$0]) }
            let group = groupValues.joined(separator: " · ")
            for y in ys {
                guard let v = number(row[y]) else { continue }
                let id = ys.count > 1 ? groupValues + [y] : groupValues
                let s = seriesName(id, ys.count > 1 ? (group.isEmpty ? y : group + " · " + y) : group)
                let key = PointKey(x: xl, series: id)
                if points[key] == nil {
                    order.append(key)
                    points[key] = Point(x: xl, t: isTime ? times[i] : nil, s: s, values: [])
                }
                points[key]?.values.append(v)
            }
        }
        // A share is the parts of a whole, its values summed: rows that
        // repeat a part add to it, unless the call says how they combine.
        let how = combine ?? (form == "share" ? "sum" : nil)
        func combined(_ v: [Double]) -> Double {
            switch how {
            case "sum": return v.reduce(0, +)
            case "mean": return v.reduce(0, +) / Double(v.count)
            case "max": return v.max() ?? 0
            case "min": return v.min() ?? 0
            default: return v.last ?? 0
            }
        }
        var rows = order.compactMap { points[$0] }.map { ($0, combined($0.values)) }
        guard !rows.isEmpty else { return nil }

        var notes: [String] = []
        if log && form == "line" {
            let dropped = rows.filter { $0.1 <= 0 }.count
            rows.removeAll { $0.1 <= 0 }
            if dropped > 0 {
                notes.append(String(format: NSLocalizedString("%d values at or below zero left out", comment: "chart: a log scale can't draw them"), dropped))
            }
            guard !rows.isEmpty else { return nil }
        }

        func ranked(_ key: (Point) -> String) -> [String] {
            var total: [String: Double] = [:], first: [String] = []
            for (p, v) in rows {
                let k = key(p)
                if total[k] == nil { first.append(k) }
                total[k, default: 0] += abs(v)
            }
            return first.enumerated().sorted {
                let a = total[$0.element] ?? 0, b = total[$1.element] ?? 0
                return a != b ? a > b : $0.offset < $1.offset
            }.map(\.element)
        }
        func keep(_ ranked: [String], _ n: Int) -> Set<String> {
            if ranked.count > n {
                notes.append(String(format: NSLocalizedString("%d more not shown", comment: "chart: the smallest were left out"), ranked.count - n))
            }
            return Set(ranked.prefix(n))
        }
        let hasSeries = rows.contains { !$0.0.s.isEmpty }
        let stacked = hasSeries && combine == "sum"
        let valueTitle: Any = unit ?? (ys.count == 1 ? ys[0] as Any : NSNull())

        if form == "share" {
            // The parts of a whole: one bar, its values summed.
            var sums: [String: Double] = [:], first: [String] = []
            for (p, v) in rows {
                let part = hasSeries ? p.s : p.x
                if sums[part] == nil { first.append(part) }
                sums[part, default: 0] += v
            }
            var parts = first.filter { (sums[$0] ?? 0) > 0 }.sorted { (sums[$0] ?? 0) > (sums[$1] ?? 0) }
            guard !parts.isEmpty else { return nil }
            let n = top ?? 8
            var values = parts.prefix(n).enumerated().map { ["part": $0.element, "v": sums[$0.element] ?? 0, "o": $0.offset] as [String: Any] }
            if parts.count > n {
                let rest = parts.dropFirst(n).reduce(0) { $0 + (sums[$1] ?? 0) }
                let other = String(format: NSLocalizedString("%d others", comment: "chart: the rest of a share, summed"), parts.count - n)
                values.append(["part": other, "v": rest, "o": n])
                parts = Array(parts.prefix(n)) + [other]
            }
            let partTitle = hasSeries ? by.joined(separator: " · ") : x
            return ([
                "data": ["values": values],
                "height": 36,
                "transform": [["joinaggregate": [["op": "sum", "field": "v", "as": "total"]]],
                              ["calculate": "datum.v / datum.total", "as": "share"]],
                "mark": ["type": "bar", "tooltip": true],
                "encoding": [
                    "x": ["field": "v", "type": "quantitative", "stack": "normalize", "title": NSNull(),
                          "axis": ["format": "%"]],
                    "color": ["field": "part", "type": "nominal", "sort": parts, "title": NSNull(),
                              "legend": ["orient": "bottom", "columns": 2, "labelLimit": 260]],
                    "order": ["field": "o", "type": "quantitative"],
                    "tooltip": [["field": "part", "type": "nominal", "title": partTitle.isEmpty ? "part" : partTitle],
                                ["field": "v", "type": "quantitative", "title": unit ?? "value", "format": ","],
                                ["field": "share", "type": "quantitative", "title": "share", "format": ".1%"]],
                ],
            ], notes.isEmpty ? nil : notes.joined(separator: " · "))
        }

        // Fewer series, or fewer bars, the largest kept.
        if form == "bars" {
            let kept = keep(ranked { $0.x }, min(top ?? 24, 40))
            rows.removeAll { !kept.contains($0.0.x) }
        } else if hasSeries {
            let n = form == "line" ? min(top ?? 8, 8)
                : form == "sparks" ? min(top ?? 24, 40)
                : top ?? (stacked ? 4 : 3)
            let kept = keep(ranked { $0.s }, n)
            rows.removeAll { !kept.contains($0.0.s) }
        }
        let series = ranked { $0.s }
        var xs: [String] = [], seenX = Set<String>()
        var xTimes: [String: Any] = [:]
        for (p, _) in rows where seenX.insert(p.x).inserted {
            xs.append(p.x)
            if let t = p.t { xTimes[p.x] = t }
        }
        if isTime { xs.sort { earlier(xTimes[$0], xTimes[$1]) } }

        let values: [[String: Any]] = rows.map { p, v in
            var r: [String: Any] = ["x": p.x, "s": p.s, "v": v]
            if let t = p.t { r["t"] = t }
            return r
        }
        var tooltip: [[String: Any]] = [["field": "x", "type": "nominal", "title": x]]
        if hasSeries {
            tooltip.append(["field": "s", "type": "nominal", "title": by.isEmpty ? "series" : by.joined(separator: " · ")])
        }
        tooltip.append(["field": "v", "type": "quantitative", "title": unit ?? (ys.count == 1 ? ys[0] : "value"), "format": ","])
        let color: [String: Any] = ["field": "s", "type": "nominal", "sort": series, "title": NSNull(),
                                    "legend": ["orient": "bottom", "labelLimit": 260]]
        let timeX: [String: Any] = ["field": "t", "type": "temporal", "title": NSNull(),
                                    "scale": local ? ["type": "time"] : ["type": "utc"]]
        let ordinalX: [String: Any] = ["field": "x", "type": "ordinal", "sort": xs, "title": NSNull()]
        var y: [String: Any] = ["field": "v", "type": "quantitative", "title": valueTitle]

        var spec: [String: Any] = ["data": ["values": values]]
        var encoding: [String: Any] = ["tooltip": tooltip]
        switch form {
        case "bars":
            let order = ranked { $0.x }
            encoding["y"] = ["field": "x", "type": "nominal", "sort": order, "title": NSNull(),
                             "axis": ["labelLimit": 220]]
            y["stack"] = stacked || !hasSeries ? "zero" as Any : NSNull()
            encoding["x"] = y
            if hasSeries {
                encoding["color"] = color
                if !stacked { encoding["yOffset"] = ["field": "s", "type": "nominal", "sort": series] }
            }
            spec["mark"] = ["type": "bar", "tooltip": true]
        case "columns":
            encoding["x"] = ordinalX
            y["stack"] = stacked || !hasSeries ? "zero" as Any : NSNull()
            encoding["y"] = y
            if hasSeries {
                encoding["color"] = color
                if !stacked { encoding["xOffset"] = ["field": "s", "type": "nominal", "sort": series] }
            }
            spec["mark"] = ["type": "bar", "tooltip": true]
        case "sparks":
            encoding["x"] = isTime ? timeX : ordinalX
            y["title"] = NSNull()
            y["axis"] = ["tickCount": 2, "grid": false]
            encoding["y"] = y
            if hasSeries {
                encoding["row"] = ["field": "s", "type": "nominal", "sort": series, "title": NSNull(),
                                   "header": ["labelAngle": 0, "labelAlign": "left", "labelLimit": 200]]
                spec["resolve"] = ["scale": ["y": "shared"]]
            }
            // A cell's size; "container" doesn't size a faceted chart.
            spec["width"] = 420
            spec["height"] = 36
            spec["autosize"] = ["type": "pad"]
            spec["mark"] = ["type": "line", "tooltip": true]
        default: // line
            encoding["x"] = isTime ? timeX : ordinalX
            if log { y["scale"] = ["type": "log"] }
            encoding["y"] = y
            if hasSeries { encoding["color"] = color }
            spec["mark"] = ["type": "line", "point": rows.count <= 60, "tooltip": true]
        }
        spec["encoding"] = encoding

        // Events on a chart over time: a rule and a label each.
        if form == "line", isTime, let marks = input["marks"] as? [[String: Any]] {
            let events: [[String: Any]] = marks.prefix(12).compactMap { m in
                guard let t = time(m["at"], local: local) else { return nil }
                return ["t": t, "label": (m["label"] as? String) ?? ""]
            }
            if !events.isEmpty {
                let main: [String: Any] = ["mark": spec["mark"] as Any, "encoding": encoding]
                spec.removeValue(forKey: "mark")
                spec.removeValue(forKey: "encoding")
                spec["layer"] = [
                    main,
                    ["data": ["values": events],
                     "mark": ["type": "rule", "strokeDash": [4, 3], "opacity": 0.6],
                     "encoding": ["x": timeX]],
                    ["data": ["values": events],
                     "mark": ["type": "text", "align": "left", "dx": 3, "baseline": "top", "fontSize": 10],
                     "encoding": ["x": timeX, "y": ["value": 2], "text": ["field": "label"]]],
                ]
            }
        }
        return (spec, notes.isEmpty ? nil : notes.joined(separator: " · "))
    }
}

// A Mod is data, not agent-supplied code. Repeating the same id publishes
// a new revision. A client may receive this without the guest validator.
struct AgentMod: Decodable, Equatable, Identifiable {
    var localHTML: String? = nil
    struct Row: Decodable, Equatable {
        let label: String
        let value: String
        let percent: Int?
        let tone: String?
    }
    struct Action: Decodable, Equatable {
        let label: String
        let prompt: String
    }
    let id: String
    let title: String
    struct Plot: Decodable, Equatable {
        enum Kind: String, Decodable { case line, area, bar, point, donut, heatmap, table, sankey, gantt }
        struct Series: Decodable, Equatable {
            let name: String
            let values: [Double]
        }
        let title: String
        let kind: Kind
        let unit: String?
        let labels: [String]
        let series: [Series]

        // Each series is a column. Reorder by label, retaining exact numbers.
        func matrix(heat: Bool) -> Widget {
            Widget(kind: heat ? "heatmap" : "table", id: nil, parent: nil, label: nil, layout: nil,
                   color: nil, style: nil, href: nil, when: nil, target: nil, value: nil, text: nil,
                   options: nil, columns: series.map(\.name), labels: labels,
                   values: labels.indices.flatMap { i in series.map { $0.values[i] } })
        }

        struct Link: Decodable, Equatable {
            let source, target: String
            let value: Double
        }
        struct Task: Decodable, Equatable {
            let name, start, end: String
            let progress: Int?
            let dependsOn: [String]?
        }
        let links: [Link]
        let tasks: [Task]

        private enum Keys: String, CodingKey { case title, kind, unit, labels, series, links, tasks }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            title = try c.decode(String.self, forKey: .title)
            kind = try c.decode(Kind.self, forKey: .kind)
            unit = try c.decodeIfPresent(String.self, forKey: .unit)
            labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
            series = try c.decodeIfPresent([Series].self, forKey: .series) ?? []
            links = try c.decodeIfPresent([Link].self, forKey: .links) ?? []
            tasks = try c.decodeIfPresent([Task].self, forKey: .tasks) ?? []
        }

        /// Longest distance from any source. An empty frontier means a cycle.
        static func levels(_ inputs: [String: Set<String>]) -> [String: Int]? {
            var levels = [String: Int]()
            while levels.count < inputs.count {
                let ready = inputs.filter { name, deps in levels[name] == nil && deps.allSatisfy { levels[$0] != nil } }
                if ready.isEmpty { return nil }
                for (name, deps) in ready {
                    levels[name] = (deps.compactMap { levels[$0] }.max() ?? -1) + 1
                }
            }
            return levels
        }

        var flowLevels: [String: Int]? {
            var inputs = [String: Set<String>]()
            for link in links {
                if inputs[link.source] == nil { inputs[link.source] = [] }
                inputs[link.target, default: []].insert(link.source)
            }
            guard inputs.count <= 40, let result = Self.levels(inputs), (result.values.max() ?? 0) < 8 else { return nil }
            return result
        }

        /// A donut's parts, in the order given: at most six. The smallest of
        /// more than six are one part, `name` nil. nil: not parts of a whole.
        var slices: [(name: String?, value: Double)]? {
            guard series.count == 1, series[0].values.count == labels.count,
                  series[0].values.allSatisfy({ $0 >= 0 }), series[0].values.contains(where: { $0 > 0 }) else { return nil }
            let values = series[0].values
            guard values.count > 6 else { return Array(zip(labels, values)).map { ($0, $1) } }
            let kept = Set(values.indices.sorted { values[$0] == values[$1] ? $0 < $1 : values[$0] > values[$1] }.prefix(5))
            let rest = values.indices.filter { !kept.contains($0) }.reduce(0.0) { $0 + values[$1] }
            return values.indices.filter(kept.contains).map { (labels[$0], values[$0]) } + [(nil, rest)]
        }

        static func day(_ value: String) -> Int? {
            let parts = value.split(separator: "-")
            guard parts.map(\.count) == [4,2,2], value.utf8.count == 10,
                  value.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) }),
                  let year = Int(parts[0]), year >= 1000, let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let fields = DateComponents(year: year, month: month, day: day)
            guard fields.isValidDate(in: calendar), let date = calendar.date(from: fields) else { return nil }
            return Int(date.timeIntervalSince1970 / 86400)
        }

        var isValid: Bool {
            guard AgentMod.valid(title, 100), unit.map({ AgentMod.valid($0, 24) }) ?? true else { return false }
            if kind == .sankey {
                return labels.isEmpty && series.isEmpty && tasks.isEmpty && (1...64).contains(links.count)
                    && links.allSatisfy { AgentMod.valid($0.source, 64) && AgentMod.valid($0.target, 64)
                        && $0.value >= 1e-12 && $0.value <= 1e15 } && flowLevels != nil
            }
            if kind == .gantt {
                guard labels.isEmpty, series.isEmpty, links.isEmpty, (1...64).contains(tasks.count) else { return false }
                var inputs = [String: Set<String>]()
                for task in tasks {
                    let deps = task.dependsOn ?? []
                    guard AgentMod.valid(task.name, 64), inputs[task.name] == nil,
                          let start = Self.day(task.start), let end = Self.day(task.end), start <= end,
                          (0...100).contains(task.progress ?? 0), deps.count <= 8, Set(deps).count == deps.count else { return false }
                    inputs[task.name] = Set(deps)
                }
                return Self.levels(inputs) != nil
            }
            return links.isEmpty && tasks.isEmpty && (1...128).contains(labels.count) && Set(labels).count == labels.count
                && labels.allSatisfy { AgentMod.valid($0, 64) }
                && (1...6).contains(series.count) && Set(series.map(\.name)).count == series.count
                && (kind != .donut || slices != nil)
                && series.allSatisfy { line in
                    AgentMod.valid(line.name, 64) && line.values.count == labels.count
                        && line.values.allSatisfy { $0.isFinite && abs($0) <= 1e15 }
                }
        }
    }
    struct Media: Decodable, Equatable {
        let path: String
        let title: String?
        let caption: String?
    }
    struct File: Decodable, Equatable {
        let path: String
        let note: String?
    }
    let note: String?
    let rows: [Row]
    let charts: [Plot]
    struct Widget: Codable, Equatable {
        let kind: String
        let id, parent, label, layout, color, style, href, when, target, value: String?
        var text: String?
        let options: [String]?
        var columns, labels: [String]?
        var values: [Double]?

        static func valid(_ widgets: [Self]) -> Bool {
            guard widgets.count <= 64 else { return false }
            var ids = Set<String>(), boxes = Set<String>()
            for w in widgets {
                if let parent = w.parent, !boxes.contains(parent) { return false }
                if let key = w.id, !ids.insert(key).inserted || !AgentMod.valid(key, 48) { return false }
                switch w.kind {
                case "box":
                    guard let id = w.id else { return false }
                    boxes.insert(id)
                case "input": guard w.id != nil else { return false }
                case "select", "tabs":
                    guard w.id != nil, let options = w.options, (1...64).contains(options.count),
                          w.value.map(options.contains) ?? true else { return false }
                case "button":
                    guard w.label != nil, w.target != nil, w.value != nil else { return false }
                case "link":
                    guard let href = w.href, href.hasPrefix("https://"), URL(string: href)?.host != nil else { return false }
                case "raster", "heatmap":
                    guard let rows = w.labels, let cols = w.columns, let data = w.values,
                          (1...128).contains(rows.count), (1...128).contains(cols.count),
                          data.count == rows.count * cols.count, data.count <= 4096,
                          data.allSatisfy({ abs($0) <= 1e15 }) else { return false }
                case "image": guard w.text?.hasPrefix("data:image/png;base64,") == true else { return false }
                case "table": guard w.columns?.isEmpty == false, w.values == nil, w.text != nil else { return false }
                case "text", "markdown", "code", "diff", "svg", "client", "shader":
                    guard let text = w.text, AgentMod.valid(text, 48000) else { return false }
                default: return false
                }
            }
            return true
        }
    }
    let widgets: [Widget]

    // Older panels supplied a bitmap alongside a single plot. Use only the
    // structured series for the grid. Never infer numbers from the picture.
    var preferHeatmap: Bool {
        guard charts.count == 1, !charts[0].series.isEmpty, widgets.isEmpty else { return false }
        return Self.heatmapTitle(charts[0].title) || media.contains { Self.heatmapTitle($0.title ?? "") }
    }

    static func heatmapTitle(_ title: String) -> Bool {
        title.range(of: #"\bheat[ -]?map\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    let media: [Media]
    let files: [File]
    let actions: [Action]?

    init(original: AgentMod, note: String?, rows: [Row], charts: [Plot], widgets: [Widget] = []) {
        id = original.id
        title = original.title
        self.note = note
        self.rows = rows
        self.charts = charts
        // A feed can update the data behind a named widget without
        // replacing the published controls, layout or visibility rules.
        if original.widgets.isEmpty {
            self.widgets = widgets
        } else {
            self.widgets = original.widgets.enumerated().map { index, widget in
                let next = widget.id.map { id in widgets.first { $0.id == id } }
                    ?? (widgets.indices.contains(index) ? widgets[index] : nil)
                guard let next, next.kind == widget.kind else { return widget }
                var merged = widget
                merged.text = next.text
                merged.values = next.values
                merged.labels = next.labels
                merged.columns = next.columns
                return merged
            }
        }
        media = original.media
        files = original.files
        actions = original.actions
    }

    enum CodingKeys: CodingKey { case id, title, note, rows, charts, media, files, actions, widgets }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        rows = try c.decodeIfPresent([Row].self, forKey: .rows) ?? []
        widgets = try c.decodeIfPresent([Widget].self, forKey: .widgets) ?? []
        charts = try c.decodeIfPresent([Plot].self, forKey: .charts) ?? []
        media = try c.decodeIfPresent([Media].self, forKey: .media) ?? []
        files = try c.decodeIfPresent([File].self, forKey: .files) ?? []
        actions = try c.decodeIfPresent([Action].self, forKey: .actions)
    }

    private static func absolute(_ path: String) -> Bool {
        valid(path, 4096) && path.hasPrefix("/") && !path.hasPrefix("//")
            && !path.contains("\0") && !path.split(separator: "/").contains("..")
    }

    static func parse(_ name: String, _ detail: String) -> Self? {
        guard name.lowercased().hasSuffix("show_mod"),
              ["show_mod", "display__show_mod", "display.show_mod", "mcp__display__show_mod",
               "mcp__display_show_mod", "mcp.display.show_mod"].contains(name.lowercased()),
              detail.utf8.count <= 65536,
              let mod = try? JSONDecoder().decode(Self.self, from: Data(detail.utf8)),
              !mod.id.isEmpty, mod.id.utf8.count <= 48,
              mod.id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || [45, 95].contains($0) }),
              valid(mod.title, 100), mod.rows.count <= 64,
              Widget.valid(mod.widgets),
              !mod.widgets.isEmpty || mod.note != nil || !mod.rows.isEmpty || !mod.charts.isEmpty || !mod.media.isEmpty || !mod.files.isEmpty,
              mod.note.map({ valid($0, 2000) }) ?? true,
              mod.charts.count <= 4, mod.charts.allSatisfy(\.isValid),
              mod.media.count <= 4, mod.media.allSatisfy({ item in
                  absolute(item.path) && DisplayMediaKind(path: item.path) != nil
                      && (item.title.map { valid($0, 100) } ?? true)
                      && (item.caption.map { valid($0, 500) } ?? true)
              }),
              mod.files.count <= 4, mod.files.allSatisfy({ item in
                  absolute(item.path) && (item.note.map { valid($0, 500) } ?? true)
              }),
              mod.rows.allSatisfy({ valid($0.label, 100) && valid($0.value, 500)
                  && (0...100).contains($0.percent ?? 0)
                  && ["normal", "good", "warning", "bad"].contains($0.tone ?? "normal") }),
              (mod.actions ?? []).count <= 8,
              (mod.actions ?? []).allSatisfy({ valid($0.label, 60) && valid($0.prompt, 2000) })
        else { return nil }
        return mod
    }

    private static func valid(_ s: String, _ length: Int) -> Bool {
        !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.unicodeScalars.count <= length
    }

#if !AGENT_HOST   // the Sidecar checks calls (DisplayMCP); it reads no conversation
    /// Recognize a Claude terminal plugin from the Write tool's path only.
    /// Resolve only the fixed plugin path after an explicit user action.
    static func terminalPlugin(_ items: [TranscriptItem]) -> String? {
        pluginSource(items)?.name
    }

    static func pluginSource(_ items: [TranscriptItem]) -> (name: String, path: String)? {
        for item in items.reversed() {
            guard case .toolUse(let name, let summary, let detail) = item.kind else { continue }
            if parse(name, detail) != nil { return nil }
            guard name == "Write" || name == "Edit",
                  summary.hasPrefix("~/.claude/dev-mods/") || summary.hasPrefix("/home/ubuntu/.claude/dev-mods/"),
                  summary.hasSuffix("/hooks/register.tsx") else { continue }
            let parts = summary.split(separator: "/")
            guard parts.count == (summary.hasPrefix("~") ? 7 : 8),
                  UUID(uuidString: String(parts[parts.count - 4])) != nil else { continue }
            let plugin = String(parts[parts.count - 3])
            guard plugin.range(of: #"^[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil else { continue }
            return (plugin, "/home/ubuntu/.claude/dev-mods/\(parts[parts.count - 4])/\(plugin)/hooks/register.tsx")
        }
        return nil
    }

    static func latest(_ items: [TranscriptItem]) -> [Self] {
        var seen = Set<String>(), result = [Self]()
        for item in items.reversed() {
            guard case .toolUse(let name, _, let detail) = item.kind,
                  let mod = parse(name, detail), seen.insert(mod.id).inserted else { continue }
            result.append(mod)
            if result.count == 24 { break }
        }
        return result
    }
#endif
}

/// What a file shown in a card is, by its extension (nil: neither).
/// Here, not with the card's views: the request's check uses it, and the
/// Linux daemon builds this file without them.
enum DisplayMediaKind {
    case image, video

    static let imageExt: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"]
    static let videoExt: Set<String> = ["mp4", "m4v", "mov"]

    init?(path: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        if Self.imageExt.contains(ext) { self = .image }
        else if Self.videoExt.contains(ext) { self = .video }
        else { return nil }
    }
}
