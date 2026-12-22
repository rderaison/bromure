import SwiftUI

/// A dashboard adapts to the published content. Only mixed panels need a rail.
struct DashboardLayout: View {
    let mod: AgentMod
    let compact: Bool

    private var hasRail: Bool { !mod.rows.isEmpty || !mod.media.isEmpty || !mod.files.isEmpty }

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
                                 height: split ? max(240, proxy.size.height - (compact ? 142 : 330))
                                    : max(230, compact && !hasRail ? proxy.size.height - 142 : proxy.size.height * (hasRail ? 0.39 : 0.60)),
                                 width: max(1, width))
                .frame(width: width, alignment: .leading)
                .padding(.vertical, compact ? 10 : 24)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Color.platformWindowBackground)
    }

}

struct DashboardContent: View {
    let mod: AgentMod
    let compact: Bool
    let height: CGFloat
    let width: CGFloat
    var embedded = false
    private var hasRail: Bool { !mod.rows.isEmpty || !mod.media.isEmpty || !mod.files.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: embedded ? 12 : 18) {
            if !compact { heading }
            if let source = mod.localHTML { ImportedHTMLView(source: source).id(mod.id).frame(height: max(360, height)) }
            if !mod.widgets.isEmpty { ModWidgets(widgets: mod.widgets).modCard() }
            if width >= 900 && hasRail && !mod.charts.isEmpty {
                HStack(alignment: .top, spacing: 16) {
                    plots(height: height)
                    details(width: 0).frame(width: min(400, width * 0.32))
                }
            } else {
                plots(height: height)
                details(width: width)
            }
        }
        .environment(\.insideMod, true)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 18) {
                Text(verbatim: mod.title)
                    .font(.system(size: embedded ? 15 : 26, weight: .semibold)).tracking(embedded ? -0.1 : -0.5)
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
            VStack(spacing: embedded ? 12 : 16) {
                ForEach(mod.charts.indices, id: \.self) { i in
                    ModPlot(plot: mod.charts[i], preferHeatmap: mod.preferHeatmap, plotHeight: plotHeight(height))
                        .environment(\.modDensity, embedded ? .inline : compact ? .fullScreen : .window)
                }
            }
        }
    }

    @ViewBuilder private func details(width: CGFloat) -> some View {
        if hasRail {
            VStack(alignment: .leading, spacing: 12) {
                ModRows(rows: mod.rows, width: width).id(mod.id)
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
