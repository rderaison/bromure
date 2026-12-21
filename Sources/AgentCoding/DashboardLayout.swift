import Charts
import SwiftUI

/// A dashboard adapts to the published content. Only mixed panels need a rail.
struct DashboardLayout: View {
    let mod: AgentMod
    let compact: Bool
    @Environment(\.colorScheme) private var scheme

    private var hasRail: Bool { !mod.rows.isEmpty || !mod.media.isEmpty || !mod.files.isEmpty }

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = compact ? 16 : (proxy.size.width > 1350 ? 44 : 24)
            let width = proxy.size.width - inset * 2
            let split = width >= 900 && hasRail && !mod.charts.isEmpty
            ScrollView {
                DashboardContent(mod: mod, compact: compact,
                                 height: split ? max(240, proxy.size.height - (compact ? 142 : 330))
                                    : max(230, compact && !hasRail ? proxy.size.height - 142 : proxy.size.height * (hasRail ? 0.39 : 0.60)),
                                 width: max(1, width))
                .frame(width: width, alignment: .leading)
                .padding(.vertical, compact ? 10 : 24)
                .frame(maxWidth: .infinity)
            }
        }
        .background(scheme == .dark ? Color(red: 0.07, green: 0.08, blue: 0.10)
                                    : Color(red: 0.952, green: 0.96, blue: 0.973))
    }

}

struct DashboardContent: View {
    let mod: AgentMod
    let compact: Bool
    let height: CGFloat
    let width: CGFloat
    var embedded = false
    @State private var query = ""
    private var hasRail: Bool { !mod.rows.isEmpty || !mod.media.isEmpty || !mod.files.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: embedded ? 12 : 20) {
            if !compact { heading }
            if !mod.widgets.isEmpty { ModWidgets(widgets: mod.widgets) }
            if width >= 900 && hasRail && !mod.charts.isEmpty {
                HStack(alignment: .top, spacing: 20) {
                    plots(height: height)
                    details(columns: 1).frame(width: min(520, width * 0.34))
                }
            } else {
                plots(height: height)
                details(columns: min(mod.rows.count, max(1, Int(width / 300))))
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 18) {
                Text(verbatim: mod.title)
                    .font(.system(size: embedded ? 19 : 32, weight: .semibold)).tracking(-0.8)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if mod.actions?.isEmpty == false && (!embedded || width > 600) {
                    ModActions(mod: mod, dashboard: true).frame(maxWidth: 320)
                }
            }
            if embedded && width <= 600 && mod.actions?.isEmpty == false { ModActions(mod: mod) }
            if let note = mod.note {
                Text(verbatim: note).font(.system(size: 14)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func plotHeight(_ height: CGFloat) -> CGFloat {
        let count = CGFloat(mod.charts.count)
        guard count > 1 else { return height }
        guard compact else { return min(height, 290) }
        // The parent already reserved space for one header. Allow each
        // additional chart its title, card padding and the gap between cards.
        return max(290, (height - (count - 1) * 96) / count)
    }

    @ViewBuilder private func plots(height: CGFloat) -> some View {
        if !mod.charts.isEmpty {
            VStack(spacing: 18) {
                ForEach(mod.charts.indices, id: \.self) { i in
                    ModPlot(dashboard: true, plot: mod.charts[i], preferHeatmap: mod.preferHeatmap,
                            plotHeight: plotHeight(height))
                        .environment(\.compactDashboard, compact || embedded)
                }
            }
        }
    }

    @ViewBuilder private func details(columns: Int) -> some View {
        if hasRail {
            VStack(alignment: .leading, spacing: 14) {
                if mod.rows.count > 4 {
                    TextField("Filter metrics", text: $query).textFieldStyle(.roundedBorder)
                }
                if !mod.rows.isEmpty {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
                        ForEach(mod.rows.indices, id: \.self) { index in
                            let row = mod.rows[index]
                            if query.isEmpty || (row.label + " " + row.value).localizedCaseInsensitiveContains(query) {
                                DashboardMetric(row: row, compact: mod.rows.count > 4)
                            }
                        }
                    }
                }
                ForEach(mod.media.indices, id: \.self) { i in
                    let item = mod.media[i]
                    ModMediaCard(item: item, preferHeatmap: mod.preferHeatmap)
                        .id(item.path)
                }
                ForEach(mod.files.indices, id: \.self) { i in
                    let item = mod.files[i]
                    DisplayCard(request: .file(path: item.path, note: item.note), sendID: mod.id)
                        .id(item.path)
                }
            }
        }
    }
}

private struct DashboardMetric: View {
    let row: AgentMod.Row
    let compact: Bool
    private var accent: Color {
        switch row.tone {
        case "good": return .mint
        case "bad": return .red
        case "warning": return .orange
        default: return .indigo
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 10) {
            HStack {
                Text(verbatim: row.label).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                Spacer()
                if row.tone != nil && row.tone != "normal" {
                    Image(systemName: row.tone == "good" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(accent)
                }
            }
            Text(verbatim: row.value).textSelection(.enabled)
                .font(.system(size: compact || row.value.count > 36 ? 15 : 21, weight: .semibold))
                .monospacedDigit().contentTransition(.numericText())
            if let percent = row.percent {
                GeometryReader { geo in
                    Capsule().fill(Color.secondary.opacity(0.16))
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent.gradient).frame(width: geo.size.width * CGFloat(percent) / 100)
                        }
                }
                .frame(height: 6)
                .animation(.easeOut(duration: 0.3), value: percent)
                .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(percent)%")
            }
        }
        .padding(compact ? 12 : 18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.primary.opacity(0.06)))
    }
}

private struct CompactDashboardKey: EnvironmentKey {
    static let defaultValue = false
}
private extension EnvironmentValues {
    var compactDashboard: Bool {
        get { self[CompactDashboardKey.self] }
        set { self[CompactDashboardKey.self] = newValue }
    }
}

enum DashboardPalette {
    static let colors: [Color] = [Color(red: 0.39, green: 0.93, blue: 0.80),
                                 Color(red: 0.66, green: 0.64, blue: 1), .orange, .cyan, .pink, .yellow]
}

struct DashboardGraphStyle<Graph: View>: View {
    let plot: AgentMod.Plot
    let index: Int
    @Binding var selection: String?
    let graph: Graph
    @Environment(\.compactDashboard) private var compact

    private var ticks: [String] {
        let step = max(1, Int(ceil(Double(plot.labels.count) / 6)))
        return stride(from: step / 2, to: plot.labels.count, by: step).map { plot.labels[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 12 : 20) {
            if compact {
                HStack(spacing: 18) {
                    Text(verbatim: plot.title).font(.headline).lineLimit(1)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            ForEach(plot.series.indices, id: \.self) { i in
                                let line = plot.series[i]
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(verbatim: line.name).font(.callout).foregroundStyle(.secondary)
                                    Text(verbatim: line.values[index].formatted() + (plot.unit.map { " " + $0 } ?? ""))
                                        .font(.system(size: 23, weight: .semibold)).monospacedDigit()
                                        .foregroundStyle(DashboardPalette.colors[i])
                                }
                            }
                        }
                    }
                    Text(verbatim: plot.labels[index]).font(.body.monospacedDigit())
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            } else {
                HStack {
                    Text(verbatim: plot.title).font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Text(verbatim: plot.labels[index]).font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 26) {
                        ForEach(plot.series.indices, id: \.self) { i in
                            let line = plot.series[i]
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 7) {
                                    Circle().fill(DashboardPalette.colors[i]).frame(width: 8, height: 8)
                                    Text(verbatim: line.name).font(.system(size: 13)).foregroundStyle(.secondary)
                                }
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(verbatim: line.values[index].formatted())
                                        .font(.system(size: plot.series.count > 2 ? 28 : 44, weight: .medium))
                                        .monospacedDigit().contentTransition(.numericText())
                                    if let unit = plot.unit {
                                        Text(verbatim: unit).font(.title2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            graph
                .chartXAxis { AxisMarks(values: ticks) { _ in AxisValueLabel() } }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { _ in
                        AxisGridLine(stroke: StrokeStyle(dash: [3, 5])).foregroundStyle(.white.opacity(0.16))
                        AxisValueLabel()
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Color.clear.onContinuousHover { phase in
                            guard case .active(let point) = phase, let frame = proxy.plotFrame,
                                  geo[frame].contains(point) else { selection = nil; return }
                            selection = proxy.value(atX: point.x - geo[frame].minX, as: String.self)
                        }
                    }
                }
        }
        .padding(compact ? 18 : 26)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background(LinearGradient(colors: [Color(red: 0.105, green: 0.14, blue: 0.20),
                                              Color(red: 0.055, green: 0.075, blue: 0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22))
        .onChange(of: plot.labels) { _, labels in
            if let selection, !labels.contains(selection) { self.selection = nil }
        }
    }
}
