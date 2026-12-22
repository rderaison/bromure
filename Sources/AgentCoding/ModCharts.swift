import Charts
import SwiftUI

// How a Mod is drawn: its colours, charts, figures and controls. One look for
// the chat, the pinned shelf, the dashboard window and iOS. The web client's
// (chat.css, ModChart.tsx, ModDiagram.tsx) and the widgets' (widget-kit.js)
// use the same values.

enum ModStyle {
    static let radius: CGFloat = 18

    /// The series' colours, in this order and never cycled: neighbours stay
    /// apart for colour-blind readers in both appearances (the dark ones are
    /// chosen for a dark card, not the light ones dimmed).
    static let light: [Int] = [0x5866FE, 0x00B894, 0xF47230, 0x1F9BD1, 0xE24D8B, 0xF2A600]
    static let dark: [Int] = [0x7480FF, 0x00A888, 0xE76624, 0x2B97CC, 0xE24D8B, 0xD28E05]

    static func series(_ i: Int, _ scheme: ColorScheme) -> Color {
        let set = scheme == .dark ? dark : light
        return set.indices.contains(i) ? rgb(set[i]) : neutral
    }
    /// What has no colour of its own (a flow's seventh node and on).
    static let neutral = Color.secondary

    static func rgb(_ v: Int) -> Color {
        Color(red: Double(v >> 16 & 0xFF) / 255, green: Double(v >> 8 & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }

    static func tone(_ tone: String?) -> Color? {
        switch tone {
        case "good": return .green
        case "warning": return .orange
        case "bad": return .red
        default: return nil
        }
    }
    static func toneIcon(_ tone: String?) -> String {
        switch tone {
        case "good": return "checkmark.circle.fill"
        case "bad": return "xmark.octagon.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    /// "↑ 12%", or nil from zero, or when it isn't 0.1% yet.
    static func change(from old: Double, to new: Double) -> String? {
        guard old != 0 else { return nil }
        let part = (new - old) / abs(old)
        guard abs(part) >= 0.001 else { return nil }
        return (part > 0 ? "↑ " : "↓ ") + abs(part).formatted(.percent.precision(.significantDigits(1...3)))
    }

    static func value(_ v: Double, unit: String?) -> String { v.formatted() + (unit.map { " " + $0 } ?? "") }
    static func tick(_ v: Double) -> String {
        v.formatted(.number.notation(abs(v) < 10_000 ? .automatic : .compactName).precision(.significantDigits(1...4)))
    }
}

extension View {
    /// What every part of a Mod sits on.
    func modCard(_ padding: CGFloat = 16) -> some View {
        modifier(ModCard(padding: padding))
    }
}

/// A sheet lifted off the page: a soft shadow in light, a lit top edge in dark.
private struct ModCard: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: ModStyle.radius, style: .continuous), dark = scheme == .dark
        content.padding(padding)
            .background {
                shape.fill(Color.platformControlBackground)
                    .shadow(color: .black.opacity(dark ? 0.22 : 0.05), radius: 10, y: 4)
            }
            .overlay(shape.strokeBorder(LinearGradient(
                colors: dark ? [.white.opacity(0.13), .white.opacity(0.05)] : [.black.opacity(0.05), .black.opacity(0.08)],
                startPoint: .top, endPoint: .bottom)))
    }
}

/// The page a dashboard's cards lie on: the window's colour with a little
/// light of the first series' at the top.
struct ModBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            Color.platformWindowBackground
            RadialGradient(colors: [ModStyle.series(0, scheme).opacity(scheme == .dark ? 0.13 : 0.08), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 720)
        }
        .ignoresSafeArea()
    }
}

/// A Mod's quiet button: a tint of the text colour, no bezel.
struct ModButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, prominent: prominent) }

    private struct Face: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var over = false
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium)).lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .background(prominent ? AnyShapeStyle(Color.accentColor.opacity(configuration.isPressed ? 0.8 : 1))
                            : AnyShapeStyle(Color.primary.opacity(configuration.isPressed ? 0.13 : over ? 0.09 : 0.055)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onHover { over = $0 }
        }
    }
}

/// How much room a chart has.
enum ModDensity { case inline, window, fullScreen }

private struct ModDensityKey: EnvironmentKey { static let defaultValue = ModDensity.inline }
extension EnvironmentValues {
    var modDensity: ModDensity {
        get { self[ModDensityKey.self] }
        set { self[ModDensityKey.self] = newValue }
    }
}

// MARK: - Charts

/// A bounded, ordered categorical plot. No agent-supplied scripts or URLs.
struct ModPlot: View {
    let plot: AgentMod.Plot
    var preferHeatmap = false
    var plotHeight: CGFloat = 150
    /// As tall as the card beside it.
    var fills = false
    @Environment(\.modDensity) private var density
    @Environment(\.colorScheme) private var scheme
    @State private var mode: String?
    @State private var selected: String?
    @State private var width: CGFloat = 480

    private var index: Int {
        selected.flatMap { plot.labels.firstIndex(of: $0) } ?? (plot.labels.count - 1)
    }
    private var view: String {
        mode ?? (plot.kind == .table ? "table" : plot.kind == .heatmap || preferHeatmap ? "heatmap" : "chart")
    }
    private var bars: Bool { plot.kind != .line && plot.kind != .area && plot.kind != .point }

    var body: some View {
        if plot.kind == .gantt || plot.kind == .sankey {
            ModDiagram(plot: plot, preferredHeight: plotHeight)
        } else {
            VStack(alignment: .leading, spacing: density == .window ? 18 : 12) {
                header
                if view == "chart", plot.kind == .donut {
                    ModDonut(plot: plot, size: plotHeight).frame(maxHeight: fills ? .infinity : nil)
                } else if view == "chart" {
                    if density != .fullScreen { readings }
                    graph
                } else {
                    ModWidgets(widgets: [plot.matrix(heat: view == "heatmap")])
                }
            }
            .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
            .modCard(density == .window ? 22 : 16)
            .onChange(of: plot.labels) { _, labels in
                if let selected, !labels.contains(selected) { self.selected = nil }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 14) {
            Text(verbatim: plot.title + (view == "chart" ? "" : plot.unit.map { " · " + $0 } ?? ""))
                .font(.system(size: density == .window ? 15 : 13, weight: .semibold)).lineLimit(2)
            if view == "chart" && plot.kind != .donut && density == .fullScreen { readings }
            Spacer(minLength: 0)
            switcher
        }
    }

    private var switcher: some View {
        HStack(spacing: 2) {
            pick("chart", "Chart", plot.kind == .donut ? "chart.pie.fill" : bars ? "chart.bar.fill" : "chart.xyaxis.line")
            pick("heatmap", "Heat map", "square.grid.3x3.fill")
            pick("table", "Table", "tablecells")
        }
        .padding(2)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func pick(_ tag: String, _ name: LocalizedStringKey, _ icon: String) -> some View {
        Button { mode = tag } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).frame(width: 26, height: 20)
                .foregroundStyle(view == tag ? Color.primary : Color.secondary)
                .background {
                    if view == tag {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(scheme == .dark ? Color.white.opacity(0.14) : Color.white)
                            .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(name).accessibilityLabel(Text(name))
        .accessibilityAddTraits(view == tag ? .isSelected : [])
    }

    /// Each series' value at the point looked at (the last one otherwise):
    /// the legend and the tooltip in one, always in the same place.
    private var readings: some View {
        HStack(alignment: .lastTextBaseline, spacing: 16) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: density == .window ? 30 : 22) {
                    ForEach(plot.series.indices, id: \.self) { i in
                        let line = plot.series[i]
                        VStack(alignment: .leading, spacing: 2) {
                            if plot.series.count > 1 || line.name != plot.title {
                                HStack(spacing: 6) {
                                    if plot.series.count > 1 {
                                        Circle().fill(ModStyle.series(i, scheme)).frame(width: 7, height: 7)
                                    }
                                    Text(verbatim: line.name).font(.system(size: 12)).foregroundStyle(.secondary)
                                }
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text(verbatim: line.values[index].formatted())
                                    .font(.system(size: valueSize, weight: .semibold)).tracking(-0.3)
                                    .contentTransition(.numericText())
                                if let unit = plot.unit {
                                    Text(verbatim: unit).font(.system(size: max(11, valueSize * 0.55), weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                change(line.values)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            Text(verbatim: plot.labels[index]).font(.system(size: 12)).monospacedDigit()
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }
    /// How far a trend moved since the point before. No colour: only the agent
    /// knows whether up is good.
    @ViewBuilder private func change(_ values: [Double]) -> some View {
        if !bars, plot.kind != .point, density != .fullScreen, index > 0,
           let percent = ModStyle.change(from: values[index - 1], to: values[index]) {
            Text(verbatim: percent).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Color.primary.opacity(0.055), in: Capsule())
                .padding(.leading, 5)
                .help(Text("Since \(plot.labels[index - 1])"))
        }
    }
    private var valueSize: CGFloat {
        switch density {
        case .window: return plot.series.count > 2 ? 24 : 34
        case .inline: return plot.series.count > 2 ? 17 : 22
        case .fullScreen: return 18
        }
    }

    // MARK: Plot

    private var graph: some View {
        Chart {
            if let selected, !bars {
                RuleMark(x: .value("Selection", selected)).foregroundStyle(Color.primary.opacity(0.18))
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            if plot.series.contains(where: { $0.values.contains { $0 < 0 } }) {
                RuleMark(y: .value("Value", 0)).foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
            }
            ForEach(plot.series.indices, id: \.self) { s in
                ForEach(plot.labels.indices, id: \.self) { i in marks(s, i) }
            }
        }
        .chartXScale(domain: plot.labels)
        .chartXSelection(value: $selected)
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: ticks) { _ in AxisValueLabel().font(.system(size: 11)).foregroundStyle(Color.secondary) }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 1, dash: [2, 4])).foregroundStyle(Color.primary.opacity(0.10))
                AxisValueLabel {
                    if let v = mark.as(Double.self) {
                        Text(verbatim: ModStyle.tick(v)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        #if os(macOS)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    guard case .active(let point) = phase, let frame = proxy.plotFrame,
                          geo[frame].contains(point) else { selected = nil; return }
                    selected = proxy.value(atX: point.x - geo[frame].minX, as: String.self)
                }
            }
        }
        #endif
        .frame(height: plotHeight)
        .background(GeometryReader { geo in
            Color.clear.onAppear { width = geo.size.width }.onChange(of: geo.size.width) { _, w in width = w }
        })
    }

    private var ticks: [String] {
        let step = max(1, Int((Double(plot.labels.count) / max(2, Double(width / 90))).rounded(.up)))
        return stride(from: (plot.labels.count - 1) % step, to: plot.labels.count, by: step).map { plot.labels[$0] }
    }

    /// One bar's thickness: at most 28, with air between groups and 3 pt
    /// between neighbours.
    private var bar: CGFloat {
        let n = CGFloat(plot.series.count), band = max(1, (width - 44) / CGFloat(plot.labels.count))
        return max(1, min(28, (band * 0.66 - (n - 1) * 3) / n))
    }

    @ChartContentBuilder
    private func marks(_ s: Int, _ i: Int) -> some ChartContent {
        let line = plot.series[s], color = ModStyle.series(s, scheme)
        let x = PlottableValue.value("Label", plot.labels[i])
        let y = PlottableValue.value("Value", line.values[i])
        let series = PlottableValue.value("Series", line.name)
        let n = CGFloat(plot.series.count)
        let away = selected != nil && i != index
        switch plot.kind {
        case .sankey, .gantt, .bar, .table, .heatmap, .donut:
            let round = min(7, bar / 2), up = line.values[i] >= 0
            BarMark(x: x, y: y, width: .fixed(bar))
                .position(by: series, axis: .horizontal, span: .fixed(bar * n + 3 * (n - 1)))
                .foregroundStyle(LinearGradient(colors: [color, color.opacity(0.72)], startPoint: up ? .top : .bottom, endPoint: up ? .bottom : .top))
                .opacity(away ? 0.35 : 1)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: up ? round : 0, bottomLeadingRadius: up ? 0 : round,
                                                  bottomTrailingRadius: up ? 0 : round, topTrailingRadius: up ? round : 0))
        case .area, .line:
            // A trend fades down to its baseline; several would hide each other.
            if plot.kind == .area || n < 3 {
                AreaMark(x: x, y: y, series: series, stacking: .unstacked).interpolationMethod(.monotone)
                    .foregroundStyle(LinearGradient(colors: [color.opacity(plot.kind == .area ? (n == 1 ? 0.34 : 0.2) : 0.13), color.opacity(0)],
                                                    startPoint: .top, endPoint: .bottom))
            }
            LineMark(x: x, y: y, series: series).interpolationMethod(.monotone).foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            if i == index { dot(x, y, color) }
        case .point:
            dot(x, y, color.opacity(away ? 0.35 : 1))
        }
    }

    /// A marker with a ring of the card's colour, so it reads over a line.
    @ChartContentBuilder
    private func dot(_ x: PlottableValue<String>, _ y: PlottableValue<Double>, _ color: Color) -> some ChartContent {
        PointMark(x: x, y: y).foregroundStyle(Color.platformControlBackground).symbolSize(130)
        PointMark(x: x, y: y).foregroundStyle(color).symbolSize(58)
    }
}

// MARK: - Donut

/// Parts of a whole: a ring with the total inside, and beside it the list
/// that names each part. Point at either to read one.
struct ModDonut: View {
    let plot: AgentMod.Plot
    var size: CGFloat = 150
    @Environment(\.colorScheme) private var scheme
    @State private var over: Int?
    @State private var width: CGFloat = 480

    private var slices: [(name: String?, value: Double)] { plot.slices ?? [] }
    private var total: Double { slices.reduce(0) { $0 + $1.value } }
    private func share(_ i: Int) -> String {
        let part = slices[i].value / total
        return part.formatted(.percent.precision(.fractionLength(part > 0 && part < 0.1 ? 1 : 0)))
    }
    private func color(_ i: Int) -> Color { slices[i].name == nil ? ModStyle.neutral : ModStyle.series(i, scheme) }
    private func name(_ i: Int) -> Text { slices[i].name.map { Text(verbatim: $0) } ?? Text("Other") }

    var body: some View {
        // Beside the ring while there's room for a list, under it otherwise.
        let beside = width >= 400, ring = min(max(150, size), beside ? width * 0.44 : width, 280)
        let layout = beside ? AnyLayout(HStackLayout(spacing: 28)) : AnyLayout(VStackLayout(spacing: 16))
        layout {
            graph(ring).frame(width: ring, height: ring)
            list.frame(maxWidth: beside ? 420 : .infinity)
        }
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.15), value: over)
        .onChange(of: plot) { _, _ in over = nil }
        .background(GeometryReader { geo in
            Color.clear.onAppear { width = geo.size.width }.onChange(of: geo.size.width) { _, w in width = w }
        })
    }

    private func graph(_ ring: CGFloat) -> some View {
        Chart(slices.indices, id: \.self) { i in
            SectorMark(angle: .value("Value", slices[i].value), innerRadius: .ratio(0.74),
                       outerRadius: .ratio(over == i ? 1 : 0.95), angularInset: slices.count > 1 ? 2 : 0)
                .cornerRadius(ring * 0.026)
                .foregroundStyle(color(i))
                .opacity(over == nil || over == i ? 1 : 0.3)
        }
        .chartLegend(.hidden)
        .overlay {
            VStack(spacing: 1) {
                Text(verbatim: (over.map { slices[$0].value } ?? total).formatted(.number.notation(total < 100_000 ? .automatic : .compactName)))
                    .font(.system(size: ring * 0.17, weight: .semibold)).tracking(-0.8).contentTransition(.numericText())
                Group {
                    if let over { name(over) } else if let unit = plot.unit { Text(verbatim: unit) } else { Text("Total") }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.5).frame(width: ring * 0.6)
        }
        #if os(macOS)
        .onContinuousHover { phase in
            guard case .active(let p) = phase else { over = nil; return }
            over = part(at: p, ring)
        }
        #else
        .onTapGesture { p in
            let hit = part(at: p, ring)
            over = hit == over ? nil : hit
        }
        #endif
        .accessibilityHidden(true)   // the list says it
    }

    private func part(at p: CGPoint, _ ring: CGFloat) -> Int? {
        let x = p.x - ring / 2, y = p.y - ring / 2, r = (x * x + y * y).squareRoot()
        guard r > ring * 0.32, r < ring * 0.52 else { return nil }
        var turn = atan2(x, -y) / (2 * .pi)
        if turn < 0 { turn += 1 }
        var left = turn * total
        for i in slices.indices {
            left -= slices[i].value
            if left < 0 { return i }
        }
        return nil
    }

    private var list: some View {
        VStack(spacing: 2) {
            ForEach(slices.indices, id: \.self) { i in
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2).fill(color(i)).frame(width: 4, height: 16)
                    name(i).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(verbatim: slices[i].value.formatted()).font(.system(size: 13)).foregroundStyle(.secondary)
                    Text(verbatim: share(i)).font(.system(size: 13, weight: .semibold)).frame(minWidth: 44, alignment: .trailing)
                }
                .monospacedDigit()
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Color.primary.opacity(over == i ? 0.055 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                #if os(macOS)
                .onHover { over = $0 ? i : (over == i ? nil : over) }
                #else
                .onTapGesture { over = over == i ? nil : i }
                #endif
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Figures

/// A Mod's rows: a few are tiles, more are one list.
struct ModRows: View {
    let rows: [AgentMod.Row]
    var width: CGFloat = 0
    @State private var query = ""

    private var shown: [AgentMod.Row] {
        query.isEmpty ? rows : rows.filter { ($0.label + " " + $0.value).localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        if rows.count > 4 {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("Filter metrics", text: $query).textFieldStyle(.plain).font(.system(size: 12))
                }
                .padding(.vertical, 10)
                ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                    Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1)
                    line(row).padding(.vertical, 9)
                }
            }
            .padding(.horizontal, 14).modCard(0)
        } else if !rows.isEmpty {
            // Four that don't fit in a line are two and two, never three and one.
            let fit = min(rows.count, max(1, Int(width / 190)))
            let columns = rows.count == 4 && fit == 3 ? 2 : fit
            Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                ForEach(Array(stride(from: 0, to: rows.count, by: columns)), id: \.self) { first in
                    GridRow {
                        ForEach(first..<min(first + columns, rows.count), id: \.self) { i in
                            tile(rows[i]).gridCellColumns(i == rows.count - 1 ? first + columns - i : 1)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tile(_ row: AgentMod.Row) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: row.label).font(.system(size: 12)).foregroundStyle(.secondary)
                Text(verbatim: row.value).textSelection(.enabled)
                    .font(.system(size: row.value.count > 36 ? 14 : 24, weight: .semibold)).tracking(-0.4)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 0)
            if let p = row.percent {
                dial(p, row)
            } else if let color = ModStyle.tone(row.tone) {
                mark(row, 14).frame(width: 32, height: 32).background(color.opacity(0.13), in: Circle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).modCard(16)
    }

    private func dial(_ percent: Int, _ row: AgentMod.Row) -> some View {
        let color = ModStyle.tone(row.tone) ?? Color.accentColor
        return ZStack {
            Circle().stroke(color.opacity(0.16), lineWidth: 5)
            Circle().trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
            Text(verbatim: "\(percent)").font(.system(size: 12, weight: .semibold)).monospacedDigit()
        }
        .frame(width: 42, height: 42)
        .animation(.easeOut(duration: 0.3), value: percent)
        .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(percent)%")
    }

    private func line(_ row: AgentMod.Row) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: row.label).foregroundStyle(.secondary)
                Spacer(minLength: 12)
                mark(row, 11)
                Text(verbatim: row.value).fontWeight(.medium).monospacedDigit().textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
            .font(.system(size: 13))
            if let p = row.percent { meter(p, row) }
        }
    }

    @ViewBuilder private func mark(_ row: AgentMod.Row, _ size: CGFloat) -> some View {
        if let color = ModStyle.tone(row.tone) {
            Image(systemName: ModStyle.toneIcon(row.tone)).font(.system(size: size)).foregroundStyle(color)
        }
    }

    private func meter(_ percent: Int, _ row: AgentMod.Row) -> some View {
        let color = ModStyle.tone(row.tone) ?? Color.accentColor
        return GeometryReader { geo in
            Capsule().fill(color.opacity(0.16)).overlay(alignment: .leading) {
                Capsule().fill(color).frame(width: geo.size.width * CGFloat(percent) / 100)
            }
        }
        .frame(height: 5)
        .animation(.easeOut(duration: 0.3), value: percent)
        .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(percent)%")
    }
}

// MARK: - Flows and timelines

// Native geometry is shared by the transcript, pinned shelf, and dashboard.
struct ModDiagram: View {
    let plot: AgentMod.Plot
    let preferredHeight: CGFloat
    @Environment(\.modDensity) private var density
    @Environment(\.colorScheme) private var scheme
    @State private var selected: Int?

    private static let nodeWidth: CGFloat = 8, labelWidth: CGFloat = 118
    private var sankey: Bool { plot.kind == .sankey }
    private var levels: [String:Int] { plot.flowLevels ?? [:] }
    private var columns: Int { (levels.values.max() ?? 0) + 1 }
    private var rows: Int { Dictionary(grouping: levels.values, by: { $0 }).values.map(\.count).max() ?? 1 }
    private var taskSpacing: CGFloat {
        let count = CGFloat(max(1, plot.tasks.count))
        return min(56, max(38, (preferredHeight - 38) / count))
    }
    private var height: CGFloat {
        sankey ? max(CGFloat(rows) * 68, min(preferredHeight, 520), 190)
               : CGFloat(plot.tasks.count) * taskSpacing + 34
    }

    private func description(_ i: Int) -> String {
        if sankey, plot.links.indices.contains(i) {
            let link = plot.links[i]
            return "\(link.source) → \(link.target)   \(link.value.formatted()) \(plot.unit ?? "")"
        }
        if !sankey, plot.tasks.indices.contains(i) {
            let task = plot.tasks[i]
            let deps = task.dependsOn ?? []
            return "\(task.name)   \(task.start) – \(task.end)" + (task.progress.map { "   \($0)%" } ?? "")
                + (deps.isEmpty ? "" : "   ·   After " + deps.joined(separator: ", "))
        }
        return ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: plot.title).font(.system(size: density == .window ? 15 : 13, weight: .semibold))
                Spacer()
                Menu {
                    Button("Show all") { selected = nil }
                    ForEach(0..<(sankey ? plot.links.count : plot.tasks.count), id: \.self) { i in
                        Button(description(i)) { selected = i }
                    }
                } label: {
                    Text(sankey ? "\(plot.links.count) flows" : "\(plot.tasks.count) tasks").font(.system(size: 12))
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .foregroundStyle(.secondary).fixedSize()
            }
            if let selected {
                Text(verbatim: description(selected)).font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ScrollView(.horizontal, showsIndicators: true) {
                    let width = max(geo.size.width, sankey ? CGFloat(columns) * 146 : 520)
                    if sankey {
                        flows(width: width).frame(width: width, height: height)
                    } else {
                        timeline(width: width).frame(width: width, height: height)
                    }
                }
            }.frame(height: height + 6)
        }
        .modCard(density == .window ? 22 : 16)
        .onChange(of: plot) { _, _ in selected = nil }
    }

    // MARK: Flows

    private struct Node {
        let name: String
        let rect: CGRect
        let total: Double
        let color: Color
    }
    private struct Ribbon {
        let index: Int
        let path: Path
        let start, end: Color
    }

    private func geometry(width: CGFloat) -> ([Node],[Ribbon]) {
        let depth = levels
        var names = [String](), incoming = [String:Double](), outgoing = [String:Double]()
        for link in plot.links {
            for name in [link.source,link.target] where !names.contains(name) { names.append(name) }
            incoming[link.target,default:0] += link.value
            outgoing[link.source,default:0] += link.value
        }
        let groups = Dictionary(grouping: names) { depth[$0] ?? 0 }
        func total(_ name: String) -> Double { max(incoming[name] ?? 0, outgoing[name] ?? 0) }
        // Same pixels per unit across every column, including uneven splits.
        let scale: CGFloat = groups.values.map { group -> CGFloat in
            let units = CGFloat(group.map(total).reduce(0.0, +))
            return (height - CGFloat(group.count)*30) / units
        }.min() ?? 0
        var nodes = [Node](), positions = [String:Node]()
        // The last column's names are to its right too.
        let stride = (width - Self.nodeWidth - Self.labelWidth) / CGFloat(max(1,columns-1))
        for column in 0..<columns {
            let group = groups[column] ?? []
            let units = CGFloat(group.map(total).reduce(0.0, +))
            let gap = (height - units * scale) / CGFloat(max(1,group.count))
            var y = gap/2
            for name in group {
                let h = CGFloat(total(name))*scale
                let rect = CGRect(x: CGFloat(column)*stride, y: y, width: Self.nodeWidth, height: h)
                let node = Node(name: name, rect: rect, total: total(name), color: ModStyle.series(nodes.count, scheme))
                nodes.append(node)
                positions[name] = node
                y += h+gap
            }
        }
        var ribbons = [Ribbon](), left = [String:CGFloat](), right = [String:CGFloat]()
        for (i,link) in plot.links.enumerated() {
            guard let a = positions[link.source], let b = positions[link.target] else { continue }
            let x = a.rect.maxX + 2, x2 = b.rect.minX - 2, middle = (x+x2)/2
            let y = a.rect.minY + right[a.name,default:0], y2 = b.rect.minY + left[b.name,default:0]
            let delta = CGFloat(link.value)*scale
            right[a.name,default:0] += delta
            left[b.name,default:0] += delta
            let thickness = max(1,delta)
            var path = Path()
            path.move(to: CGPoint(x:x,y:y))
            path.addCurve(to: CGPoint(x:x2,y:y2), control1: CGPoint(x:middle,y:y), control2: CGPoint(x:middle,y:y2))
            path.addLine(to: CGPoint(x:x2,y:y2+thickness))
            path.addCurve(to: CGPoint(x:x,y:y+thickness), control1: CGPoint(x:middle,y:y2+thickness), control2: CGPoint(x:middle,y:y+thickness))
            path.closeSubpath()
            ribbons.append(Ribbon(index: i, path: path, start: a.color, end: b.color))
        }
        return (nodes,ribbons)
    }

    private func flows(width: CGFloat) -> some View {
        let (nodes, ribbons) = geometry(width: width)
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(ribbons, id: \.index) { ribbon in
                ribbon.path.fill(LinearGradient(colors:[ribbon.start,ribbon.end], startPoint:.leading, endPoint:.trailing))
                    .opacity(selected == nil ? 0.24 : (selected == ribbon.index ? 0.6 : 0.08))
                    .contentShape(ribbon.path)
                    .onTapGesture { selected = selected == ribbon.index ? nil : ribbon.index }
                    .help(description(ribbon.index))
                    .accessibilityLabel(description(ribbon.index))
            }
            ForEach(nodes, id: \.name) { node in
                RoundedRectangle(cornerRadius: 3).fill(node.color)
                    .frame(width: node.rect.width, height: max(2, node.rect.height))
                    .position(x: node.rect.midX, y: node.rect.midY)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: node.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(verbatim: ModStyle.value(node.total, unit: plot.unit))
                        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(width: Self.labelWidth - 8, alignment: .leading)
                .position(x: node.rect.maxX + 8 + (Self.labelWidth - 8) / 2, y: node.rect.midY)
                .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.15), value: selected)
    }

    // MARK: Timeline

    private static let dayStyle: Date.FormatStyle = {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        style.timeZone = TimeZone(secondsFromGMT: 0)!
        return style
    }()

    private func timeline(width: CGFloat) -> some View {
        let tasks = plot.tasks, top: CGFloat = 28, name: CGFloat = 132, tail: CGFloat = 46
        let starts = tasks.map { AgentMod.Plot.day($0.start) ?? 0 }
        let ends = tasks.map { (AgentMod.Plot.day($0.end) ?? 0) + 1 }
        let first = starts.min() ?? 0, last = ends.max() ?? 1
        let step = (width - name - tail - 14) / CGFloat(max(1,last-first))
        func x(_ day: Int) -> CGFloat { name + 14 + CGFloat(day-first)*step }
        func y(_ row: Int) -> CGFloat { top + (CGFloat(row) + 0.5) * taskSpacing }
        let divisions = max(1,min(last-first,Int((width-name-tail)/96)))
        let color = ModStyle.series(0, scheme), bar: CGFloat = 16
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(0...divisions, id: \.self) { i in
                let day = first + i * (last-first) / divisions
                Text(Date(timeIntervalSince1970: Double(day)*86400), format: Self.dayStyle)
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    .position(x:x(day), y:8)
                Rectangle().fill(Color.primary.opacity(0.06)).frame(width:1,height:height-top+4)
                    .position(x:x(day), y:top-4+(height-top+4)/2)
            }
            ForEach(tasks.indices, id: \.self) { i in
                let task = tasks[i]
                let start = x(starts[i]), length = max(4, x(ends[i])-start-2)
                let dim = selected != nil && selected != i
                Group {
                    links(to: i, start: start, x: x, y: y, ends: ends)
                        .stroke(Color.primary.opacity(0.28), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                    Text(verbatim: task.name).font(.system(size:12,weight:.medium)).lineLimit(1)
                        .frame(width:name,alignment:.leading).position(x:name/2,y:y(i))
                    RoundedRectangle(cornerRadius:5, style: .continuous).fill(color.opacity(0.2))
                        .overlay(alignment:.leading) {
                            Rectangle().fill(color).frame(width:length*CGFloat(task.progress ?? 100)/100)
                        }
                        .clipShape(RoundedRectangle(cornerRadius:5, style: .continuous))
                        .frame(width:length,height:bar)
                        .position(x:start+length/2,y:y(i))
                    if let percent = task.progress {
                        Text(verbatim: "\(percent)%").font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: tail, alignment: .trailing).position(x:width-tail/2,y:y(i))
                    }
                }
                .opacity(dim ? 0.35 : 1)
                Color.clear.frame(width:width,height:taskSpacing).contentShape(Rectangle())
                    .onTapGesture { selected = selected == i ? nil : i }
                    .help(description(i))
                    .accessibilityLabel(description(i)).position(x:width/2,y:y(i))
            }
        }
        .animation(.easeOut(duration: 0.15), value: selected)
    }

    /// From the end of each task `i` waits for to its own start, with
    /// rounded turns, through the space between two rows.
    private func links(to i: Int, start: CGFloat, x: (Int) -> CGFloat, y: (Int) -> CGFloat, ends: [Int]) -> Path {
        Path { path in
            for name in plot.tasks[i].dependsOn ?? [] {
                guard let previous = plot.tasks.firstIndex(where: { $0.name == name }) else { continue }
                let from = x(ends[previous]) - 2, mid = y(i) + (previous < i ? -taskSpacing / 2 : taskSpacing / 2)
                let out = from + 7, into = start - 9
                path.move(to: CGPoint(x:from,y:y(previous)))
                path.addArc(tangent1End: CGPoint(x:out,y:y(previous)), tangent2End: CGPoint(x:out,y:mid), radius: 4)
                path.addArc(tangent1End: CGPoint(x:out,y:mid), tangent2End: CGPoint(x:into,y:mid), radius: 4)
                path.addArc(tangent1End: CGPoint(x:into,y:mid), tangent2End: CGPoint(x:into,y:y(i)), radius: 4)
                path.addArc(tangent1End: CGPoint(x:into,y:y(i)), tangent2End: CGPoint(x:start,y:y(i)), radius: 4)
                path.addLine(to: CGPoint(x:start-2,y:y(i)))
                path.addLines([CGPoint(x:start-5,y:y(i)-3), CGPoint(x:start-2,y:y(i)), CGPoint(x:start-5,y:y(i)+3)])
            }
        }
    }
}
