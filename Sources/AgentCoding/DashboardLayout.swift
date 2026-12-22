import SwiftUI

/// A dashboard adapts to the published content. Only mixed panels need a rail.
struct DashboardLayout: View {
    let mod: AgentMod
    let compact: Bool

    private var hasRail: Bool { mod.rows.count > 4 || !mod.media.isEmpty || !mod.files.isEmpty }
    private var figures: CGFloat { mod.rows.isEmpty || mod.rows.count > 4 ? 0 : 96 }

    var body: some View {
        if let source = mod.localHTML {
            ImportedHTMLView(source: source).id(mod.id)
        } else {
            standard
        }
    }

    private var standard: some View {
        GeometryReader { proxy in
            let inset: CGFloat = compact ? 16 : (proxy.size.width > 1350 ? 44 : 24)
            let width = proxy.size.width - inset * 2
            let split = width >= 900 && hasRail && !mod.charts.isEmpty
            ScrollView {
                DashboardContent(mod: mod, compact: compact,
                                 height: split ? max(240, proxy.size.height - figures - (compact ? 142 : 290))
                                    : max(230, compact && !hasRail ? proxy.size.height - figures - 142 : proxy.size.height * (hasRail ? 0.39 : 0.60) - figures),
                                 width: max(1, width))
                .frame(width: width, alignment: .leading)
                .padding(.vertical, compact ? 10 : 24)
                .frame(maxWidth: .infinity)
            }
        }
        .background(ModBackdrop())
    }

}

struct DashboardContent: View {
    let mod: AgentMod
    let compact: Bool
    let height: CGFloat
    let width: CGFloat
    var embedded = false
    /// A few figures lead, in a line; a long list, pictures and files go beside.
    private var leads: Bool { !mod.rows.isEmpty && mod.rows.count <= 4 }
    private var hasRail: Bool { mod.rows.count > 4 || !mod.media.isEmpty || !mod.files.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: embedded ? 12 : 18) {
            if !compact { heading }
            if let source = mod.localHTML { ImportedHTMLView(source: source).id(mod.id).frame(height: max(360, height)) }
            if leads { ModRows(rows: mod.rows, width: width).id(mod.id) }
            if !mod.widgets.isEmpty { ModWidgets(widgets: mod.widgets).modCard() }
            if width >= 900 && hasRail && !mod.charts.isEmpty {
                HStack(alignment: .top, spacing: 16) {
                    plots(height: height, width: width - 16 - min(400, width * 0.32))
                    details(width: 0).frame(width: min(400, width * 0.32))
                }
            } else {
                plots(height: height, width: width)
                details(width: width)
            }
        }
        .environment(\.insideMod, true)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 18) {
                Text(verbatim: mod.title)
                    .font(.system(size: embedded ? 16 : 30, weight: embedded ? .semibold : .bold)).tracking(embedded ? -0.2 : -0.8)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if mod.actions?.isEmpty == false && (!embedded || width > 600) {
                    ModActions(mod: mod).frame(maxWidth: width * 0.55, alignment: .trailing)
                }
            }
            if embedded && width <= 600 && mod.actions?.isEmpty == false { ModActions(mod: mod) }
            if let note = mod.note {
                Text(verbatim: note).font(.system(size: 13)).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func plotHeight(_ height: CGFloat, rows: Int) -> CGFloat {
        let count = CGFloat(rows)
        guard count > 1 else { return height }
        guard compact else { return min(height, 290) }
        // The parent already reserved space for one header. Allow each
        // additional chart its title, card padding and the gap between cards.
        return max(290, (height - (count - 1) * 96) / count)
    }

    /// Two charts side by side where both can be read. A flow or a timeline
    /// needs the whole width.
    static func lines(_ charts: [AgentMod.Plot], width: CGFloat) -> [[Int]] {
        func wide(_ i: Int) -> Bool { charts[i].kind == .sankey || charts[i].kind == .gantt }
        return charts.indices.reduce(into: []) { lines, i in
            if width >= 760, !wide(i), let last = lines.last, last.count == 1, !wide(last[0]) {
                lines[lines.count - 1].append(i)
            } else {
                lines.append([i])
            }
        }
    }

    @ViewBuilder private func plots(height: CGFloat, width: CGFloat) -> some View {
        if !mod.charts.isEmpty {
            let lines = Self.lines(mod.charts, width: width), gap: CGFloat = embedded ? 12 : 16
            VStack(spacing: gap) {
                ForEach(lines, id: \.first) { line in
                    HStack(alignment: .top, spacing: gap) {
                        ForEach(line, id: \.self) { i in
                            ModPlot(plot: mod.charts[i], preferHeatmap: mod.preferHeatmap,
                                    plotHeight: plotHeight(height, rows: lines.count), fills: line.count > 1)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .environment(\.modDensity, embedded ? .inline : compact ? .fullScreen : .window)
        }
    }

    @ViewBuilder private func details(width: CGFloat) -> some View {
        if hasRail {
            VStack(alignment: .leading, spacing: 12) {
                if !leads { ModRows(rows: mod.rows, width: width).id(mod.id) }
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
