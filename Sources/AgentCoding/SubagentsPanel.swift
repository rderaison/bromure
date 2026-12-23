import SwiftUI

// Above the composer: the agents this one started, as a tree. Each says what
// it's doing now; once done, only its answer stays. Folds to its header.

struct SubagentsPanel: View {
    @ObservedObject var model: SubagentsModel
    /// When the user last spoke: what finished before is no longer news.
    var since: Date?
    @AppStorage("sessions.subagentsExpanded") private var expanded = true
    @State private var opened: Set<String> = []
    @State private var contentHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var still

    #if os(iOS)
    private let maxHeight: CGFloat = 260
    #else
    private let maxHeight: CGFloat = 320
    #endif

    var body: some View {
        let shown = Subagent.current(model.agents, since: since)
        Group {
            if !shown.isEmpty { card(shown) }
        }
        .animation(still ? nil : .snappy(duration: 0.28), value: shown.map { [$0.id, $0.state.rawValue, "\($0.calls)"] })
        .animation(still ? nil : .snappy(duration: 0.28), value: expanded)
        .animation(still ? nil : .snappy(duration: 0.28), value: opened)
    }

    private func card(_ shown: [Subagent]) -> some View {
        VStack(spacing: 8) {
            header(shown)
            if expanded {
                tree(shown).transition(.opacity)
                totals(shown).transition(.opacity)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.045)))
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(NSLocalizedString("Subagents", comment: "subagents panel")))
    }

    // MARK: Header

    private func header(_ shown: [Subagent]) -> some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.platformWindowBackground)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.88)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(NSLocalizedString("Subagents", comment: "subagents panel"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(subtitle(shown))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                pill(shown)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
                    .frame(width: 14)
            }
            .padding(.trailing, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(expanded ? NSLocalizedString("Expanded", comment: "accessibility")
                                          : NSLocalizedString("Collapsed", comment: "accessibility")))
    }

    /// Folded, the header says what's going on.
    private func subtitle(_ shown: [Subagent]) -> String {
        if !expanded, let busy = shown.last(where: { $0.state == .running }) {
            return busy.title + " · " + SubagentWords.now(busy)
        }
        if shown.count == 1 { return shown[0].title }
        return String(format: NSLocalizedString("%1$d of %2$d done", comment: "subagents panel"),
                      shown.filter { $0.state != .running }.count, shown.count)
    }

    private func pill(_ shown: [Subagent]) -> some View {
        let busy = shown.filter { $0.state == .running }.count
        let failed = shown.contains { $0.state == .failed }
        return HStack(spacing: 5) {
            if busy > 0 {
                Circle().fill(SubagentWords.tint(.running)).frame(width: 6, height: 6)
                Text(String(format: NSLocalizedString("%d working", comment: "subagents panel"), busy))
                    .contentTransition(.numericText())
            } else {
                Image(systemName: failed ? "exclamationmark" : "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(SubagentWords.tint(failed ? .failed : .done))
                Text(failed ? NSLocalizedString("Finished with errors", comment: "subagents panel")
                            : NSLocalizedString("Done", comment: ""))
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .monospacedDigit()
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Capsule().fill(Color.platformControlBackground))
        .overlay(Capsule().strokeBorder(Color.acHairline, lineWidth: 0.5))
        .fixedSize()
    }

    // MARK: Tree

    private func tree(_ shown: [Subagent]) -> some View {
        let rows = Subagent.tree(shown)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if rows.count > 1 {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text(String(format: NSLocalizedString("Split into %d tasks", comment: "subagents panel"), rows.count))
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .frame(height: 24)
                }
                ForEach(rows, id: \.agent.id) { row in
                    let below = rows.drop { $0.agent.id != row.agent.id }.dropFirst()
                    // Per level, what its trunk goes on to past this row.
                    let trunks = (0...row.depth).map { d in
                        below.first { $0.depth <= d }.flatMap { $0.depth == d ? $0.agent.state : nil }
                    }
                    SubagentRow(agent: row.agent, single: rows.count == 1, next: trunks[row.depth],
                                offset: model.clockOffset,
                                open: opened.contains(row.agent.id)) {
                        if opened.remove(row.agent.id) == nil { opened.insert(row.agent.id) }
                    }
                    .padding(.leading, CGFloat(row.depth) * SubagentRow.indent)
                    .background(alignment: .topLeading) {
                        ForEach(0..<row.depth, id: \.self) { d in
                            if let state = trunks[d] {
                                SubagentRow.trunk(state).padding(.leading, CGFloat(d) * SubagentRow.indent + 6)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(GeometryReader { g in
                Color.clear.preference(key: SubagentsHeight.self, value: g.size.height)
            })
        }
        .onPreferenceChange(SubagentsHeight.self) { h in
            Task { @MainActor in contentHeight = h }
        }
        .frame(height: min(maxHeight, max(contentHeight, 40)))
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.platformControlBackground))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.acHairline, lineWidth: 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    // MARK: Totals

    private func totals(_ shown: [Subagent]) -> some View {
        TimelineView(.periodic(from: .now, by: shown.contains { $0.state == .running } ? 1 : 3600)) { context in
            let now = context.date.addingTimeInterval(model.clockOffset)
            let first = shown.compactMap(\.start).min()
            let last = shown.contains { $0.state == .running } ? now : shown.compactMap(\.end).max() ?? now
            HStack(spacing: 14) {
                figure(NSLocalizedString("Elapsed", comment: "subagents panel: time taken"),
                       SubagentWords.time(first.map { last.timeIntervalSince($0) } ?? 0))
                figure(NSLocalizedString("Steps", comment: "subagents panel"),
                       shown.reduce(0) { $0 + $1.calls }.formatted())
                let tokens = shown.reduce(0) { $0 + $1.tokens }
                if tokens > 0 {
                    figure(NSLocalizedString("Tokens", comment: "subagents panel"),
                           tokens.formatted(.number.notation(.compactName)))
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 1)
    }

    private func figure(_ name: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(name).foregroundStyle(.tertiary)
            Text(value).foregroundStyle(.secondary).fontWeight(.medium).monospacedDigit()
        }
        .font(.system(size: 11))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

private struct SubagentsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - One agent

private struct SubagentRow: View {
    let agent: Subagent
    /// The only one: no tree to hang it on.
    let single: Bool
    /// The state of the one after it on the same trunk, if any.
    let next: Subagent.State?
    let offset: TimeInterval
    let open: Bool
    let toggle: () -> Void

    static let indent: CGFloat = 22
    static func trunk(_ s: Subagent.State) -> some View {
        Rectangle().fill(SubagentWords.tint(s).opacity(0.45)).frame(width: 1.5).frame(maxHeight: .infinity)
    }

    private static let line: CGFloat = 28
    private static let stepLine: CGFloat = 21
    private var tint: Color { SubagentWords.tint(agent.state) }
    private var busy: Bool { agent.state == .running }
    private var steps: ArraySlice<Subagent.Step> { open ? agent.steps[...] : busy ? agent.steps.suffix(3) : [] }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if !single { branch }
            VStack(alignment: .leading, spacing: 0) {
                Button(action: toggle) { title }.buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { n, step in
                        SubagentStepRow(step: step, live: busy && n == steps.count - 1, tint: tint,
                                        last: n == steps.count - 1 && !(busy && agent.steps.isEmpty), height: Self.stepLine)
                    }
                    if busy, agent.steps.isEmpty {
                        SubagentStepRow(step: nil, live: true, tint: tint, last: true, height: Self.stepLine)
                    }
                    if !busy { outcome.padding(.leading, 15) }
                }
                .padding(.leading, 6)
                .padding(.bottom, 4)
            }
        }
    }

    /// The trunk past this row wears the colour of what it leads to.
    private var branch: some View {
        ZStack(alignment: .topLeading) {
            if let next {
                // Above the bend, the row's own line is the trunk.
                Self.trunk(next).padding(.top, Self.line / 2 - 7)
            }
            BranchLine(last: true, bend: Self.line / 2, radius: 7)
                .stroke(tint.opacity(busy ? 0.75 : 0.6), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: 14, height: Self.line)
                .offset(x: 0.75)
        }
        .frame(width: 20, alignment: .leading)
        .padding(.leading, 6)
        .accessibilityHidden(true)
    }

    private var title: some View {
        HStack(spacing: 7) {
            SubagentMark(state: agent.state)
            Text(agent.title.isEmpty ? NSLocalizedString("Subagent", comment: "subagents panel") : agent.title)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
            if !agent.kind.isEmpty, agent.kind != agent.title {
                Text(agent.kind)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(height: 16)
                    .background(Capsule().fill(Color.primary.opacity(0.055)))
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: busy ? 1 : 3600)) { context in
                Text(SubagentWords.time(agent.elapsed(at: context.date.addingTimeInterval(offset))))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 10)
        }
        .frame(height: Self.line)
        .contentShape(Rectangle())
        .help(agent.model)
    }

    /// What it came back with: one line, or all of it.
    @ViewBuilder private var outcome: some View {
        let words = SubagentWords.outcome(agent)
        if open, agent.state == .done, !agent.text.isEmpty {
            TranscriptProse(text: agent.text, bodySize: 12.5, serif: false)
                .padding(.top, 5)
                .padding(.bottom, 4)
        } else {
            Text(words)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(open ? 6 : 1)
                .textSelection(.enabled)
                .frame(minHeight: 18)
                .transition(.opacity)
        }
    }
}

/// A ring that turns while it works; a mark once it's over.
private struct SubagentMark: View {
    let state: Subagent.State
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Group {
            if state == .running {
                ZStack {
                    Circle().stroke(SubagentWords.tint(.running).opacity(0.2), lineWidth: 1.75)
                    if still {
                        Circle().trim(from: 0, to: 0.3)
                            .stroke(SubagentWords.tint(.running), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    } else {
                        LayerSpinner(color: SubagentWords.tint(.running), lineWidth: 1.75, period: 0.9)
                    }
                }
                .padding(1.5)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: 7.5, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 14, height: 14)
                    .background(Circle().fill(SubagentWords.tint(state)))
            }
        }
        .frame(width: 14, height: 14)
        .accessibilityLabel(Text(SubagentWords.name(state)))
    }

    private var symbol: String {
        switch state {
        case .done, .running: return "checkmark"
        case .failed: return "exclamationmark"
        case .cancelled, .stopped: return "minus"
        }
    }
}

private struct SubagentStepRow: View {
    /// nil: it hasn't taken one yet.
    let step: Subagent.Step?
    let live: Bool
    let tint: Color
    let last: Bool
    let height: CGFloat

    var body: some View {
        HStack(spacing: 7) {
            BranchLine(last: last, bend: height / 2, radius: 5)
                .stroke(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                .frame(width: 11, height: height)
                .accessibilityHidden(true)
            if let step {
                Image(systemName: step.failed ? "exclamationmark.triangle" : SubagentWords.category(step.tool).symbol)
                    .font(.system(size: 10))
                    .foregroundStyle(step.failed ? SubagentWords.tint(.failed) : live ? tint : Color.secondary.opacity(0.7))
                    .frame(width: 14)
                if live {
                    Glimmer { words(SubagentWords.doing(step)) }
                } else {
                    words(SubagentWords.did(step))
                        .foregroundStyle(step.failed ? SubagentWords.tint(.failed) : .secondary)
                }
            } else {
                Glimmer {
                    Capsule().fill(Color.primary.opacity(0.3)).frame(width: 120, height: 6)
                }
                .accessibilityLabel(Text(NSLocalizedString("Starting…", comment: "subagents panel")))
            }
            Spacer(minLength: 0)
        }
        .frame(height: height)
    }

    private func words(_ s: String) -> some View {
        Text(s).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
    }
}

/// Light passing over what's under way.
private struct Glimmer<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        content()
            .opacity(0.45)
            .overlay {
                if !still {
                    #if os(macOS)
                    LayerSweep(content: content()).accessibilityHidden(true)
                    #else
                    TimelineView(.animation(minimumInterval: 1 / 24)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                        let at = t * 1.6 - 0.3
                        content().mask(LinearGradient(
                            stops: [.init(color: .clear, location: max(0, min(1, at - 0.25))),
                                    .init(color: .black, location: max(0, min(1, at))),
                                    .init(color: .clear, location: max(0, min(1, at + 0.25)))],
                            startPoint: .leading, endPoint: .trailing))
                    }
                    .accessibilityHidden(true)
                    #endif
                }
            }
    }
}

// MARK: - Words

enum SubagentWords {
    static func tint(_ s: Subagent.State) -> Color {
        switch s {
        case .running: return Color(hex: "#3B82F6")
        case .done: return Color(hex: "#30A46C")
        case .failed: return Color(hex: "#E5484D")
        case .cancelled, .stopped: return Color(hex: "#8B8D98")
        }
    }

    static func name(_ s: Subagent.State) -> String {
        switch s {
        case .running: return NSLocalizedString("Working", comment: "subagents panel")
        case .done: return NSLocalizedString("Done", comment: "")
        case .failed: return NSLocalizedString("Failed", comment: "subagents panel")
        case .cancelled, .stopped: return NSLocalizedString("Stopped", comment: "subagents panel")
        }
    }

    /// Every agent's names for the same few tools.
    static func category(_ tool: String) -> ActivitySummary.Category {
        ActivitySummary.category(GrokTranscriptParser.displayName(tool))
    }

    private static func subject(_ s: Subagent.Step) -> String {
        guard !s.detail.isEmpty else { return ActivitySummary.humanTool(s.tool) }
        switch category(s.tool) {
        case .read, .edit:
            return s.detail.contains(" ") ? s.detail : (s.detail as NSString).lastPathComponent
        case .other, .delegation:
            return ActivitySummary.humanTool(s.tool) + " · " + s.detail
        default:
            return s.detail
        }
    }

    static func did(_ s: Subagent.Step) -> String { s.worded ? s.detail : subject(s) }

    static func doing(_ s: Subagent.Step) -> String {
        if s.worded || !s.running { return did(s) }
        let c = category(s.tool)
        return c == .other || c == .delegation ? subject(s) : c.doing(subject(s))
    }

    static func now(_ a: Subagent) -> String {
        a.steps.last.map(doing) ?? NSLocalizedString("Starting…", comment: "subagents panel")
    }

    static func outcome(_ a: Subagent) -> String {
        let said = DecisionInboxModel.oneLine(a.state == .failed && !a.error.isEmpty ? a.error : a.text)
        switch a.state {
        case .failed where !said.isEmpty, .done where !said.isEmpty: return said
        default: return name(a.state)
        }
    }

    static func time(_ t: TimeInterval) -> String {
        let s = Int(max(0, min(t, 8_640_000)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
        return String(format: "%dh %02dm", s / 3600, s / 60 % 60)
    }
}

#if os(macOS)
/// `__shot-ui subagents`, `-done`, `-one`.
enum SubagentsPreview {
    @MainActor static func view(_ which: String) -> (AnyView, NSSize) {
        let now = Date()
        func agent(_ id: String, _ title: String, _ kind: String, _ state: Subagent.State, _ ago: TimeInterval,
                   took: TimeInterval = 0, tokens: Int, steps: [Subagent.Step], text: String = "", error: String = "",
                   parent: String = "") -> Subagent {
            var a = Subagent(id: id, title: title)
            a.kind = kind; a.state = state; a.start = now.addingTimeInterval(-ago); a.parent = parent
            if state != .running { a.end = a.start?.addingTimeInterval(took) }
            a.tokens = tokens; a.calls = steps.count * 3; a.steps = steps; a.text = text; a.error = error
            return a
        }
        func step(_ t: String, _ d: String, worded: Bool = false, running: Bool = false, failed: Bool = false) -> Subagent.Step {
            .init(tool: t, detail: d, worded: worded, running: running, failed: failed)
        }
        let done = which.hasSuffix("done")
        var list = [
            agent("a", "Map the checkout flow", "Explore", .done, 96, took: 41, tokens: 48_200,
                  steps: [step("Grep", "applyDiscount"), step("Read", "src/checkout/total.ts")],
                  text: "The discount is applied twice: once in `total.ts`, once in the API route."),
            agent("b", "Fix the double discount", "general-purpose", done ? .done : .running, 96, took: 88, tokens: 71_900,
                  steps: [step("Read", "src/checkout/total.ts"), step("Edit", "src/checkout/total.ts"),
                          step("Bash", "Run the checkout tests", worded: true, running: !done)],
                  text: "Fixed in `total.ts`; all **64 checkout tests** pass."),
            agent("c", "Check the order emails", "", done ? .done : .running, 52, took: 60, tokens: 22_400,
                  steps: [step("web_fetch", "docs.example.com/receipts", failed: true),
                          step("read_file", "emails/receipt.tsx", running: !done)],
                  text: "Receipts show the right total once the fix is in.", parent: "b"),
            agent("d", "Update the changelog", "worker", done ? .failed : .running, 4, took: 3, tokens: 900, steps: [],
                  error: "API error: overloaded, gave up after 10 tries"),
        ]
        if which.hasSuffix("-one") { list = [list[1]] }
        let m = SubagentsModel()
        m.show(list)
        let v = VStack(spacing: 0) {
            Spacer(minLength: 0)
            SubagentsPanel(model: m, since: now.addingTimeInterval(-200))
            RoundedRectangle(cornerRadius: 14).strokeBorder(Color.acHairline).frame(height: 60).padding(14)
        }
        .background(Color.platformTextBackground)
        return (AnyView(v), NSSize(width: 760, height: which.hasSuffix("-one") ? 280 : 420))
    }
}
#endif
