import SwiftUI

// The inbox's list where messages share an answer: the group's row, its
// messages under it on a branch line, the bar that answers them all, and the
// note that says so with its Undo.

/// A folded group: whose messages, what they share, how many.
struct DecisionGroupRow: View {
    let group: DecisionGroup
    let open: Bool
    let focused: Bool
    let toggle: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(group.unread ? Color.accentColor : Color.clear)
                .frame(width: 7, height: 7)
            marks
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(group.kind.title)
                        .font(InboxStyle.subject)
                        .lineLimit(1)
                    Text("\(group.members.count)")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .frame(height: 17)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                    Spacer(minLength: 8)
                    InboxPriorityBars(priority: group.priority)
                    Text(InboxStyle.relative(group.at))
                        .font(InboxStyle.meta)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .frame(minWidth: 44, alignment: .trailing)
                }
                Text(shared)
                    .font(InboxStyle.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 12)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: InboxStyle.rowRadius, style: .continuous)
                .fill(focused ? Color.acSelection : (hover ? Color.primary.opacity(0.035) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: InboxStyle.rowRadius, style: .continuous)
                .strokeBorder(focused ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: toggle)
        .animation(.easeOut(duration: 0.12), value: hover)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, toggle)
    }

    /// The question they all ask, else whose they are.
    private var shared: String {
        if group.kind == .question, let q = group.members.first?.preview, !q.isEmpty { return q }
        return group.members.map(\.subject).joined(separator: " · ")
    }

    /// Up to three of its agents, one behind the other.
    private var marks: some View {
        var seen: Set<String> = []
        let tools = group.members.compactMap(\.tool).filter { seen.insert($0.rawValue).inserted }.prefix(3)
        let size: CGFloat = tools.count == 1 ? 30 : 22
        let step: CGFloat = tools.count == 2 ? 8 : 4
        return ZStack {
            ForEach(Array(tools.enumerated().reversed()), id: \.element) { i, tool in
                AgentAvatar(tool: tool, size: size)
                    .background(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                        .fill(Color.platformWindowBackground).padding(-1.5)
                        .opacity(tools.count == 1 ? 0 : 1))
                    .offset(x: tools.count == 1 ? 0 : CGFloat(i) * step - step * CGFloat(tools.count - 1) / 2,
                            y: tools.count == 1 ? 0 : CGFloat(i) * step - step * CGFloat(tools.count - 1) / 2)
            }
        }
        .frame(width: 30, height: 30)
    }
}

/// One message inside its open group.
struct DecisionMemberRow: View {
    let decision: Decision
    let kind: DecisionGroup.Kind
    /// What it says, as far as it's read.
    let detail: DecisionDetail?
    let error: String?
    let last: Bool
    let focused: Bool
    let chosen: Bool
    let choose: () -> Void
    let open: () -> Void
    @State private var hover = false
    @Environment(\.inboxChrome) private var chrome

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let tool = decision.tool { AgentAvatar(tool: tool, size: 20) }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(decision.subject)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(place)
                        .font(InboxStyle.meta)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(InboxStyle.relative(decision.at))
                        .font(InboxStyle.meta)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                what
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(InboxStyle.meta)
                        .foregroundStyle(Color(hex: "#E5484D"))
                }
            }
            .opacity(chosen ? 1 : 0.45)
            Button(action: choose) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                    .frame(width: 22, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Everything is in until something is left out: the marks show
            // once they mean something.
            .opacity(hover || focused || !chosen || !chrome.keyHints ? 1 : 0)
            .accessibilityLabel(chosen ? NSLocalizedString("Leave this one out", comment: "inbox group: accessibility")
                                       : NSLocalizedString("Include this one", comment: "inbox group: accessibility"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(focused ? Color.acSelection : (hover ? Color.primary.opacity(0.035) : Color.clear)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: open)
        .padding(.leading, 26)
        .background(alignment: .topLeading) {
            BranchLine(last: last, bend: 18)
                .stroke(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                .frame(width: 14)
                .padding(.leading, 14)
        }
        .padding(.leading, 22)
        .accessibilityAddTraits(.isButton)
    }

    private var place: String {
        ([decision.sender] + (decision.workspace.isEmpty ? [] : [decision.workspace])).joined(separator: " · ")
    }

    /// An approval shows all it would do; a turn, the question it ended on.
    @ViewBuilder private var what: some View {
        if kind == .approval, let p = detail?.prompt {
            Text(p.detail)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.045)))
        } else {
            Text(kind == .goAhead ? detail?.message.flatMap(DecisionGroup.closingQuestion) ?? decision.preview : decision.preview)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineLimit(kind == .goAhead ? 3 : 1)
        }
    }
}

/// A trunk down the left with a rounded turn into the row.
struct BranchLine: Shape {
    var last: Bool
    /// How far down the row the branch leaves.
    var bend: CGFloat
    var radius: CGFloat = 6

    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: bend - radius))
        p.addQuadCurve(to: CGPoint(x: r.minX + radius, y: bend), control: CGPoint(x: r.minX, y: bend))
        p.addLine(to: CGPoint(x: r.maxX, y: bend))
        if !last {
            p.move(to: CGPoint(x: r.minX, y: bend - radius))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        }
        return p
    }
}

/// What to do with all of an open group's messages.
struct DecisionGroupBar: View {
    @Bindable var model: DecisionInboxModel
    let group: DecisionGroup
    @FocusState private var writing: Bool

    private var count: Int { model.chosen(group).count }
    private var reply: String? { model.groupReply.flatMap { $0.id == group.id ? $0.text : nil } }

    var body: some View {
        Group {
            if let reply { composer(reply) } else { bar }
        }
        .padding(.leading, 48)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var bar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(group.actions.enumerated()), id: \.offset) { i, a in
                    button(title(a), primary: i == 0 && group.kind != .question) { model.answer(group: group, a) }
                }
                if group.kind == .signIn, let sid = group.members.first?.sessionID {
                    button(NSLocalizedString("Sign in", comment: "inbox"), primary: true) { model.host?.inboxOpenChat(sid) }
                }
                if group.takesReply {
                    button(NSLocalizedString("Reply", comment: "inbox"), symbol: "text.bubble") {
                        model.groupReply = (group.id, "")
                        writing = true
                    }
                }
                if group.kind != .finished {
                    button(NSLocalizedString("Done", comment: "inbox: put away"), symbol: "checkmark") {
                        model.answer(group: group, .done)
                    }
                }
            }
            .padding(4)
            .background(Capsule().fill(.regularMaterial).shadow(color: .black.opacity(0.10), radius: 12, y: 5))
            .overlay(Capsule().strokeBorder(Color.acHairline, lineWidth: 1))
            // Room for the shadow, which the scroll view would cut.
            .padding(20)
        }
        .padding(-20)
        .disabled(count == 0)
        .opacity(count == 0 ? 0.5 : 1)
    }

    private func title(_ a: DecisionGroup.Action) -> String {
        switch a {
        case .done: return String(format: NSLocalizedString("Mark %d as done", comment: "inbox group button"), count)
        case .pick(let label): return String(format: NSLocalizedString("%1$@ · all %2$d", comment: "inbox group button: the option, then how many get it"), label, count)
        case .answer(_, let label): return label
        case .reply:
            return String(format: group.kind == .goAhead
                          ? NSLocalizedString("Go ahead · all %d", comment: "inbox group button")
                          : NSLocalizedString("Try again · all %d", comment: "inbox group button"), count)
        }
    }

    private func button(_ title: String, symbol: String? = nil, primary: Bool = false,
                        _ action: @escaping () -> Void) -> some View {
        Button { withAnimation(.spring(response: 0.35, dampingFraction: 0.88), action) } label: {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)) }
                Text(title).font(.system(size: 12.5, weight: primary ? .semibold : .medium)).lineLimit(1)
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 13)
            .frame(height: 30)
            .foregroundStyle(primary ? Color.white : Color.primary)
            .background(Capsule().fill(primary ? Color.accentColor : Color.primary.opacity(0.001)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func composer(_ text: String) -> some View {
        VStack(spacing: 0) {
            TextField(String(format: NSLocalizedString("Tell these %d agents what to do…", comment: "inbox group composer"), count),
                      text: Binding(get: { text }, set: { model.groupReply = (group.id, $0) }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...6)
                .focused($writing)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    send(text); return .handled
                }
                .onKeyPress(.escape) { model.groupReply = nil; return .handled }
            HStack {
                Button(NSLocalizedString("Cancel", comment: "")) { withAnimation(.snappy) { model.groupReply = nil } }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                InboxPillButton(title: String(format: NSLocalizedString("Reply to all %d", comment: "inbox group composer"), count),
                           key: "⌘↵", disabled: count == 0 || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { send(text) }
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.bottom, 8)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
            .shadow(color: .black.opacity(0.10), radius: 14, y: 6))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(writing ? Color.accentColor.opacity(0.45) : Color.acHairline, lineWidth: 1))
        .frame(maxWidth: 520)
        .onAppear { writing = true }
    }

    private func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) { model.answer(group: group, .reply(t)) }
    }
}

/// "“Yes” to 4 agents   Undo" — while it can be taken back, then while it
/// goes out.
struct InboxBatchNote: View {
    @Bindable var model: DecisionInboxModel
    @Environment(\.inboxChrome) private var chrome

    var body: some View {
        ZStack {
            if let b = model.batch {
                HStack(spacing: 10) {
                    if b.sending, b.left > 0 {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: b.failed > 0 ? "exclamationmark.triangle.fill" : "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(b.failed > 0 ? Color(hex: "#F76B15") : Color.accentColor)
                    }
                    Text(b.said).font(.system(size: 12.5, weight: .medium)).lineLimit(2)
                    if !b.sending {
                        Button { withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) { model.undoBatch() } } label: {
                            HStack(spacing: 6) {
                                Text(NSLocalizedString("Undo", comment: "inbox: take an answer back")).font(.system(size: 12.5, weight: .semibold))
                                if chrome.keyHints { InboxKeycap(key: "Z") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .background(Capsule().fill(.regularMaterial).shadow(color: .black.opacity(0.14), radius: 18, y: 8))
                .overlay(Capsule().strokeBorder(Color.acHairline, lineWidth: 1))
                .padding(18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: model.batch)
    }
}
