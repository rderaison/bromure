import SwiftUI

// MARK: - Decisions inbox: the views
//
// One calm column of mail. The list ranks what needs the user; a message
// opens as a letter (who asks, what they said, what they need) with its
// answer one key away. The chat it came from never shows unless asked for.

struct DecisionInboxView: View {
    @Bindable var model: DecisionInboxModel

    var body: some View {
        ZStack {
            Color.platformWindowBackground.ignoresSafeArea()
            if let id = model.openID, let d = model.decision(id) {
                DecisionReader(model: model, decision: d)
                    .id(id)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                            removal: .opacity))
            } else {
                DecisionList(model: model)
                    .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.9), value: model.openID)
    }
}

/// How the inbox sits in its window. The Mac's stage draws its own title
/// and breadcrumb, and hints at the keys; the iPhone and iPad app's
/// navigation bar holds the title and the way back, there's no keyboard to
/// hint at, and a phone's margins are narrower.
struct InboxChrome: Equatable {
    /// The "Inbox" title and the reader's "‹ Inbox / subject" breadcrumb.
    var ownTitle = true
    /// The keyboard's marks: the keycaps on the buttons ("↵", "E", "1–3")
    /// and the list's cursor row.
    var keyHints = true
    /// The page's side margin (the list's; the reader's is 4 more).
    var margin: CGFloat = 32

    static let desktop = InboxChrome()
    /// In a navigation stack on a touch screen; `compact`: a phone's width.
    static func touch(compact: Bool) -> InboxChrome {
        InboxChrome(ownTitle: false, keyHints: false, margin: compact ? 16 : 28)
    }
}

private struct InboxChromeKey: EnvironmentKey {
    static let defaultValue = InboxChrome.desktop
}

extension EnvironmentValues {
    var inboxChrome: InboxChrome {
        get { self[InboxChromeKey.self] }
        set { self[InboxChromeKey.self] = newValue }
    }
}

// MARK: - Shared bits

enum InboxStyle {
    static let column: CGFloat = 760
    static let rowRadius: CGFloat = 12
    static let cardRadius: CGFloat = 18
    static let title = Font.system(size: 26, weight: .semibold)
    static let subject = Font.system(size: 13.5, weight: .semibold)
    static let body = Font.system(size: 13)
    static let meta = Font.system(size: 11.5)

    static func tint(_ p: Decision.Priority) -> Color {
        switch p {
        case .urgent: return Color(hex: "#E5484D")
        case .high:   return Color(hex: "#F76B15")
        case .normal: return .secondary
        case .low:    return Color.secondary.opacity(0.6)
        }
    }

    static func kindTint(_ k: Decision.Kind) -> Color {
        switch k {
        case .question, .taskAsk: return .accentColor
        case .approval:           return Color(hex: "#F76B15")
        case .signIn:             return Color(hex: "#8E4EC6")
        case .failure:            return Color(hex: "#E5484D")
        case .turnDone:           return Color(hex: "#30A46C")
        case .consent:            return Color(hex: "#E5484D")
        }
    }

    static func relative(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return NSLocalizedString("now", comment: "inbox time") }
        if s < 3600 { return String(format: NSLocalizedString("%d min", comment: "inbox time: minutes ago"), Int(s / 60)) }
        if Calendar.current.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if s < 6 * 86400 { return d.formatted(.dateTime.weekday(.abbreviated)) }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// Signal-strength bars: how pressing it is, at a glance.
struct InboxPriorityBars: View {
    let priority: Decision.Priority
    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(1...3, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i <= lit ? InboxStyle.tint(priority) : Color.primary.opacity(0.12))
                    .frame(width: 3, height: CGFloat(3 + i * 3))
            }
        }
        .frame(height: 12, alignment: .bottom)
        .accessibilityLabel(priority.label)
    }
    private var lit: Int {
        switch priority { case .urgent, .high: return 3; case .normal: return 2; case .low: return 1 }
    }
}

/// Who's asking: the agent's mark, or Bromure's shield.
private struct SenderMark: View {
    let tool: Profile.Tool?
    var kind: Decision.Kind? = nil
    var size: CGFloat = 26
    var body: some View {
        if let tool {
            AgentAvatar(tool: tool, size: size)
        } else if kind == .taskAsk {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: "#3E63DD"), Color(hex: "#6E56CF")],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size, height: size)
                .overlay(Image(systemName: "checklist")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white))
        } else {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: "#E5484D"), Color(hex: "#C2298A")],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: size, height: size)
                .overlay(Image(systemName: "lock.shield.fill")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white))
        }
    }
}

private struct Chip: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .secondary
    var leading: AnyView? = nil
    var body: some View {
        HStack(spacing: 5) {
            if let leading { leading }
            if let symbol {
                Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(tint)
            }
            Text(text).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(Capsule().fill(Color.primary.opacity(0.035)))
        .overlay(Capsule().strokeBorder(Color.acHairline, lineWidth: 1))
    }
}

/// A key's label, drawn like the key.
struct InboxKeycap: View {
    let key: String
    var inverted = false
    var body: some View {
        Text(key)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(inverted ? Color.white.opacity(0.22) : Color.primary.opacity(0.07)))
            .foregroundStyle(inverted ? Color.white.opacity(0.9) : Color.secondary)
    }
}

/// The big rounded button of the action bar.
struct InboxPillButton: View {
    let title: String
    var key: String? = nil
    var primary = true
    var tint: Color = .accentColor
    var busy = false
    var disabled = false
    let action: () -> Void
    @State private var hover = false
    @Environment(\.inboxChrome) private var chrome
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small).tint(primary ? .white : .secondary) }
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let key, chrome.keyHints { InboxKeycap(key: key, inverted: primary) }
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
            .foregroundStyle(primary ? Color.white.opacity(disabled ? 0.75 : 1) : Color.primary.opacity(disabled ? 0.4 : 1))
            .background(Capsule().fill(primary ? tint.opacity(disabled ? 0.38 : (hover ? 0.9 : 1))
                                               : Color.primary.opacity(hover && !disabled ? 0.09 : 0.05)))
            .overlay(Capsule().strokeBorder(primary ? Color.clear : Color.acHairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled || busy)
        .onHover { hover = $0 }
    }
}

// MARK: - The list

private struct DecisionList: View {
    @Bindable var model: DecisionInboxModel
    @FocusState private var focused: Bool
    @Namespace private var tabs
    @Environment(\.inboxChrome) private var chrome

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            Rectangle().fill(Color.acHairline).frame(height: 1).padding(.horizontal, chrome.margin - 4)
            let rows = model.rows
            if rows.isEmpty {
                InboxEmpty(model: model)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            let firstFresh = model.tab == .needsYou ? rows.first { !$0.isAsk }?.id : nil
                            ForEach(rows) { row in
                                if row.id == firstFresh {
                                    JustFinishedHeader(afterAsks: rows.first?.isAsk == true)
                                }
                                Group {
                                    switch row {
                                    case .one(let d): messageRow(d)
                                    case .group(let g): groupRows(g)
                                    }
                                }
                                .transition(.asymmetric(insertion: .opacity.combined(with: .move(edge: .top)),
                                                        removal: .opacity.combined(with: .scale(scale: 0.98))))
                            }
                        }
                        .padding(.horizontal, chrome.margin - 14)
                        .padding(.vertical, 10)
                        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: rows.map(\.id))
                    }
                    .onChange(of: model.focusID) { _, id in
                        if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) { InboxBatchNote(model: model) }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(keys: [.upArrow, "k"]) { _ in
            guard model.groupReply == nil else { return .ignored }
            model.step(-1); return .handled
        }
        .onKeyPress(keys: [.downArrow, "j"]) { _ in
            guard model.groupReply == nil else { return .ignored }
            model.step(1); return .handled
        }
        // Writing a reply to a group: every key is text there.
        .onKeyPress(keys: [.return, .rightArrow]) { press in
            guard model.groupReply == nil else { return .ignored }
            if let f = model.focusID {
                if model.group(f) == nil { model.open(f) }
                else if press.key == .return || !model.expanded.contains(f) { withAnimation(Self.fold) { model.toggle(group: f) } }
            }
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard model.groupReply == nil, let f = model.focusID else { return .ignored }
            guard let g = model.rows.first(where: { row in
                guard case .group(let g) = row, model.expanded.contains(g.id) else { return false }
                return g.id == f || g.members.contains { $0.id == f }
            }) else { return .ignored }
            withAnimation(Self.fold) { model.toggle(group: g.id) }
            return .handled
        }
        .onKeyPress("z") {
            guard model.groupReply == nil, model.batch?.sending == false else { return .ignored }
            withAnimation(Self.fold) { model.undoBatch() }
            return .handled
        }
        .onKeyPress("x") {
            guard model.groupReply == nil, let f = model.focusID, model.decision(f) != nil else { return .ignored }
            skip(f)
            return .handled
        }
        .onKeyPress("e") {
            guard model.groupReply == nil else { return .ignored }
            if model.tab == .needsYou, let f = model.focusID {
                withAnimation(Self.fold) {
                    if let g = model.group(f) { model.answer(group: g, .done) } else { model.dismiss(f) }
                }
            }
            return .handled
        }
        .onKeyPress(.tab) {
            guard model.groupReply == nil else { return .ignored }
            let all = DecisionInboxModel.Tab.allCases
            model.tab = all[((all.firstIndex(of: model.tab) ?? 0) + 1) % all.count]
            return .handled
        }
    }

    private static let fold = Animation.spring(response: 0.34, dampingFraction: 0.88)

    private func messageRow(_ d: Decision) -> some View {
        DecisionRow(decision: d, focused: chrome.keyHints && model.focusID == d.id,
                    sending: model.sending.contains(d.id), error: model.errors[d.id])
            .id(d.id)
            .onTapGesture { model.open(d.id) }
            .contextMenu { rowMenu(d) }
    }

    @ViewBuilder
    private func groupRows(_ g: DecisionGroup) -> some View {
        let open = model.expanded.contains(g.id)
        VStack(spacing: 0) {
            DecisionGroupRow(group: g, open: open, focused: chrome.keyHints && model.focusID == g.id) {
                withAnimation(Self.fold) { model.toggle(group: g.id) }
            }
            .id(g.id)
            if open {
                ForEach(g.members) { d in
                    DecisionMemberRow(decision: d, kind: g.kind, detail: model.details[d.id], error: model.errors[d.id],
                                      last: d.id == g.members.last?.id,
                                      focused: chrome.keyHints && model.focusID == d.id,
                                      chosen: !model.skipped.contains(d.id),
                                      choose: { skip(d.id) }, open: { model.open(d.id) })
                        .id(d.id)
                        .contextMenu { rowMenu(d) }
                }
                DecisionGroupBar(model: model, group: g)
            }
        }
        .clipped()
    }

    private func skip(_ id: String) {
        withAnimation(.easeOut(duration: 0.15)) {
            if model.skipped.remove(id) == nil { model.skipped.insert(id) }
        }
    }

    @ViewBuilder
    private func rowMenu(_ d: Decision) -> some View {
        Button(NSLocalizedString("Open", comment: "inbox")) { model.open(d.id) }
        if let sid = d.sessionID {
            Button(NSLocalizedString("Open Session", comment: "inbox")) { model.host?.inboxOpenChat(sid) }
        }
        if model.tab == .needsYou, d.kind != .consent {
            Divider()
            Button(NSLocalizedString("Mark as Done", comment: "inbox")) { withAnimation { model.dismiss(d.id) } }
        }
    }

    @ViewBuilder private var header: some View {
        let counts = model.toolCounts
        if chrome.ownTitle {
            HStack(alignment: .firstTextBaseline) {
                Text(NSLocalizedString("Inbox", comment: "inbox title"))
                    .font(InboxStyle.title)
                    .tracking(-0.3)
                Spacer()
                if counts.count > 1 { filterChips(counts) }
                if model.tab == .needsYou { groupingButton }
            }
            .padding(.horizontal, chrome.margin)
            .padding(.top, 26)
            .padding(.bottom, 14)
        } else if counts.count > 1 {
            // Under the navigation bar's title: the chips alone, scrolling
            // sideways when the agents don't fit.
            ScrollView(.horizontal, showsIndicators: false) {
                filterChips(counts).padding(.horizontal, chrome.margin)
            }
            .padding(.top, 10)
            .padding(.bottom, 12)
        } else {
            Color.clear.frame(height: 10)
        }
    }

    private var groupingButton: some View {
        Button { withAnimation(Self.fold) { model.grouping.toggle() } } label: {
            Image(systemName: "rectangle.stack")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(model.grouping ? Color.primary : Color.secondary)
                .frame(width: 32, height: 26)
                .background(Capsule().fill(model.grouping ? Color.primary.opacity(0.09) : Color.clear))
                .overlay(Capsule().strokeBorder(model.grouping ? Color.clear : Color.acHairline, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(NSLocalizedString("Group messages one answer settles", comment: "inbox"))
        .accessibilityLabel(NSLocalizedString("Group messages one answer settles", comment: "inbox"))
        .accessibilityAddTraits(model.grouping ? .isSelected : [])
    }

    private func filterChips(_ counts: [(tool: Profile.Tool, count: Int)]) -> some View {
        HStack(spacing: 6) {
            filterChip(nil, NSLocalizedString("All", comment: "inbox filter"), count: nil)
            ForEach(counts, id: \.tool) { c in
                filterChip(c.tool, nil, count: c.count)
            }
        }
    }

    private func filterChip(_ tool: Profile.Tool?, _ title: String?, count: Int?) -> some View {
        let on = model.toolFilter == tool
        return Button {
            withAnimation(.snappy) { model.toolFilter = tool }
        } label: {
            HStack(spacing: 5) {
                if let tool { AgentAvatar(tool: tool, size: 15) }
                if let title { Text(title).font(.system(size: 11.5, weight: .semibold)) }
                if let count { Text("\(count)").font(.system(size: 11.5, weight: .semibold)).monospacedDigit() }
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(Capsule().fill(on ? Color.primary.opacity(0.09) : Color.clear))
            .overlay(Capsule().strokeBorder(on ? Color.clear : Color.acHairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(tool?.displayName ?? NSLocalizedString("Every agent", comment: "inbox filter"))
    }

    private var tabBar: some View {
        HStack(spacing: 24) {
            ForEach(DecisionInboxModel.Tab.allCases) { t in
                let on = model.tab == t
                Button {
                    withAnimation(.snappy(duration: 0.25)) { model.tab = t; model.toolFilter = nil }
                } label: {
                    VStack(spacing: 9) {
                        HStack(spacing: 6) {
                            Text(t.title).font(.system(size: 13, weight: on ? .semibold : .medium))
                            let n = count(t)
                            if n > 0, t != .done {
                                Text("\(n)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                    .foregroundStyle(on && t == .needsYou ? Color.white : Color.secondary)
                                    .padding(.horizontal, 6)
                                    .frame(height: 17)
                                    .background(Capsule().fill(on && t == .needsYou ? Color.accentColor : Color.primary.opacity(0.07)))
                            }
                        }
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        ZStack {
                            if on {
                                Capsule().fill(Color.primary).frame(height: 2)
                                    .matchedGeometryEffect(id: "tab", in: tabs)
                            } else {
                                Color.clear.frame(height: 2)
                            }
                        }
                    }
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, chrome.margin)
    }

    private func count(_ t: DecisionInboxModel.Tab) -> Int {
        switch t {
        // As the sidebar: what waits on the user; else what just finished.
        case .needsYou: return model.askCount > 0 ? model.askCount : model.freshCount
        case .inProgress: return model.inProgress.count
        case .done: return model.done.count
        }
    }
}

private struct DecisionRow: View {
    let decision: Decision
    let focused: Bool
    let sending: Bool
    var error: String? = nil
    @State private var hover = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Circle()
                .fill(decision.unread ? Color.accentColor : Color.clear)
                .frame(width: 7, height: 7)
            SenderMark(tool: decision.tool, kind: decision.kind, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(decision.subject)
                        .font(InboxStyle.subject)
                        .foregroundStyle(decision.unread ? Color.primary : Color.primary.opacity(0.82))
                        .lineLimit(1)
                    kindTag
                    Spacer(minLength: 8)
                    if sending { ProgressView().controlSize(.mini) }
                    if let dl = decision.deadline {
                        Countdown(deadline: dl).font(InboxStyle.meta.weight(.semibold))
                    }
                    InboxPriorityBars(priority: decision.priority)
                    Text(InboxStyle.relative(decision.at))
                        .font(InboxStyle.meta)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .frame(minWidth: 44, alignment: .trailing)
                }
                HStack(spacing: 0) {
                    Text(senderLine)
                        .foregroundStyle(.secondary)
                    Text("  ")
                    if let error {
                        Text(error).foregroundStyle(Color(hex: "#E5484D"))
                    } else {
                        Text(decision.preview).foregroundStyle(.tertiary)
                    }
                }
                .font(InboxStyle.body)
                .lineLimit(1)
                .truncationMode(.tail)
            }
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
        .animation(.easeOut(duration: 0.12), value: hover)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var senderLine: String {
        // "@nick · Grok · workspace": the agent too when the session goes by a nickname.
        var parts = [decision.sender]
        if decision.nickname?.isEmpty == false, let tool = decision.tool { parts.append(tool.displayName) }
        if !decision.workspace.isEmpty { parts.append(decision.workspace) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var kindTag: some View {
        if decision.kind != .turnDone {
            HStack(spacing: 3) {
                Image(systemName: decision.kind.symbol).font(.system(size: 9.5, weight: .bold))
                Text(decision.kind.label).font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(InboxStyle.kindTint(decision.kind))
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(Capsule().fill(InboxStyle.kindTint(decision.kind).opacity(0.1)))
        }
    }
}

/// Seconds left on a question Bromure asks with a deadline.
private struct Countdown: View {
    let deadline: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, Int(deadline.timeIntervalSince(ctx.date)))
            Label(left >= 60 ? "\(left / 60):\(String(format: "%02d", left % 60))" : "\(left)s", systemImage: "timer")
                .monospacedDigit()
                .foregroundStyle(left < 15 ? Color(hex: "#E5484D") : .secondary)
        }
    }
}

private struct InboxEmpty: View {
    @Bindable var model: DecisionInboxModel
    @State private var appear = false
    @Environment(\.inboxChrome) private var chrome

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color.accentColor.opacity(0.22), Color.accentColor.opacity(0)],
                                         center: .center, startRadius: 4, endRadius: 90))
                    .frame(width: 180, height: 180)
                    .scaleEffect(appear ? 1 : 0.8)
                Image(systemName: symbol)
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(LinearGradient(colors: [Color.accentColor, Color.accentColor.opacity(0.6)],
                                                    startPoint: .top, endPoint: .bottom))
                    .symbolRenderingMode(.hierarchical)
            }
            Text(title)
                .font(.system(size: 30, weight: .semibold))
                .tracking(-0.4)
            Text(subtitle)
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if model.tab == .needsYou, !model.inProgress.isEmpty {
                Button {
                    withAnimation(.snappy) { model.tab = .inProgress }
                } label: {
                    HStack(spacing: 6) {
                        Text(String(format: NSLocalizedString("%d agents at work", comment: "inbox zero"), model.inProgress.count))
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .semibold))
                    }
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Capsule().fill(Color.primary.opacity(0.05)))
                    .overlay(Capsule().strokeBorder(Color.acHairline))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .opacity(appear ? 1 : 0)
        .onAppear { withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) { appear = true } }
    }

    private var symbol: String {
        switch model.tab {
        case .needsYou: return "checkmark.circle"
        case .inProgress: return "moon.zzz"
        case .done: return "tray"
        }
    }
    private var title: String {
        switch model.tab {
        case .needsYou: return NSLocalizedString("Inbox zero", comment: "inbox empty")
        case .inProgress: return NSLocalizedString("All quiet", comment: "inbox empty")
        case .done: return NSLocalizedString("Nothing yet", comment: "inbox empty")
        }
    }
    private var subtitle: String {
        switch model.tab {
        case .needsYou: return NSLocalizedString("Nothing needs you right now. Questions, approvals and finished work will land here.", comment: "inbox empty")
        case .inProgress:
            return chrome.keyHints
                ? NSLocalizedString("No agent is working. Start one with ⌘N.", comment: "inbox empty")
                : NSLocalizedString("No agent is working.", comment: "inbox empty, no keyboard")
        case .done: return NSLocalizedString("What you answer or put away shows up here.", comment: "inbox empty")
        }
    }
}

// MARK: - The reader

private struct DecisionReader: View {
    @Bindable var model: DecisionInboxModel
    let decision: Decision
    @State private var showEarlier = false
    @State private var picks: [[Int]] = []
    /// The round `picks` and `texts` were made on: another round (even as
    /// many questions) starts over, and the answer names it.
    @State private var pickedRound: [TranscriptQuestion] = []
    /// Questions answered in words instead, by question.
    @State private var texts: [Int: String] = [:]
    private var draft: String { model.drafts[decision.id] ?? "" }
    @FocusState private var composerFocused: Bool
    /// The question whose answer-in-words field has the keyboard.
    @FocusState private var wordsFocused: Int?
    @FocusState private var readerFocused: Bool
    @Environment(\.inboxChrome) private var chrome

    private var detail: DecisionDetail? { model.details[decision.id] }
    private var busy: Bool { model.sending.contains(decision.id) }

    var body: some View {
        VStack(spacing: 0) {
            if chrome.ownTitle {
                topBar
                Rectangle().fill(Color.acHairline).frame(height: 1)
            }
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        titleBlock
                        if let e = detail?.earlier, !e.isEmpty { earlier(e) }
                        letter
                        if let err = model.errors[decision.id] {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color(hex: "#E5484D"))
                                .transition(.opacity)
                        }
                        Color.clear.frame(height: needsComposer ? 190 : 90)
                    }
                    .frame(maxWidth: InboxStyle.column, alignment: .leading)
                    .padding(.horizontal, chrome.margin + 4)
                    .padding(.top, 28)
                    .frame(maxWidth: .infinity)
                }
                actionArea
                    .padding(.bottom, 22)
                    .padding(.horizontal, chrome.margin + 4)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($readerFocused)
        .onAppear {
            readerFocused = !needsComposer
            if needsComposer { composerFocused = true }
        }
        .onKeyPress(.escape) {
            if composerFocused, !draft.isEmpty { return .ignored }
            if wordsFocused != nil { wordsFocused = nil; readerFocused = true; return .handled }
            model.close(); return .handled
        }
        .onKeyPress(keys: [.upArrow, "k"]) { _ in
            guard !typing else { return .ignored }
            model.step(-1); return .handled
        }
        .onKeyPress(keys: [.downArrow, "j"]) { _ in
            guard !typing else { return .ignored }
            model.step(1); return .handled
        }
        .onKeyPress("e") {
            guard !typing, decision.kind != .consent else { return .ignored }
            withAnimation { model.dismiss(decision.id) }
            return .handled
        }
        .onKeyPress("o") {
            guard !typing, let sid = decision.sessionID else { return .ignored }
            model.host?.inboxOpenChat(sid); return .handled
        }
        .onKeyPress("r") {
            guard !typing, needsComposer else { return .ignored }
            composerFocused = true; return .handled
        }
        .onKeyPress(.return) {
            guard !typing else { return .ignored }
            primary?(); return .handled
        }
        .onKeyPress(characters: .decimalDigits) { press in
            guard !typing, let n = Int(press.characters), n >= 1 else { return .ignored }
            pickNumber(n); return .handled
        }
        .onChange(of: detail?.questions) { _, qs in
            if let qs, !DecisionInboxModel.sameRound(qs, pickedRound) { startOver(qs) }
        }
        #if os(iOS)
        // No top bar of its own under a navigation bar: its buttons go up
        // into the bar, as the system draws them.
        .toolbar {
            if !chrome.ownTitle {
                ToolbarItemGroup(placement: .topBarTrailing) { barButtons }
            }
        }
        #endif
        .onAppear {
            if let qs = detail?.questions { startOver(qs) }
        }
    }

    private func startOver(_ qs: [TranscriptQuestion]) {
        picks = Array(repeating: [], count: qs.count)
        texts = [:]
        pickedRound = qs
    }

    /// The keyboard is in a field: the reader's keys are text there.
    private var typing: Bool { composerFocused || wordsFocused != nil }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            if chrome.ownTitle { breadcrumb }
            Spacer()
            iconButtons
        }
        .padding(.horizontal, chrome.ownTitle ? 22 : chrome.margin - 4)
        .frame(height: chrome.ownTitle ? 50 : 44)
    }

    /// "‹ Inbox / subject" — where the navigation bar isn't the way back.
    @ViewBuilder private var breadcrumb: some View {
            Button { model.close() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                    Text(NSLocalizedString("Inbox", comment: "inbox breadcrumb")).font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(NSLocalizedString("Back to the inbox (esc)", comment: "inbox"))
            Text("/").foregroundStyle(.quaternary)
            Text(decision.subject)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
    }

    #if os(iOS)
    /// The top bar's buttons as a navigation bar's: bare symbols.
    @ViewBuilder private var barButtons: some View {
        Button { model.step(-1) } label: { Image(systemName: "chevron.up") }
            .accessibilityLabel(NSLocalizedString("Previous", comment: "inbox"))
        Button { model.step(1) } label: { Image(systemName: "chevron.down") }
            .accessibilityLabel(NSLocalizedString("Next", comment: "inbox"))
        if let sid = decision.sessionID {
            Button { model.host?.inboxOpenChat(sid) } label: { Image(systemName: "bubble.left.and.text.bubble.right") }
                .accessibilityLabel(NSLocalizedString("Open session", comment: "inbox"))
        }
        if decision.kind != .consent, model.tab == .needsYou {
            Button { withAnimation { model.dismiss(decision.id) } } label: { Image(systemName: "checkmark") }
                .accessibilityLabel(NSLocalizedString("Mark as Done", comment: "inbox"))
        }
    }
    #endif

    /// Previous, next, open the session, done.
    @ViewBuilder private var iconButtons: some View {
            iconButton("chevron.up", help: NSLocalizedString("Previous (k)", comment: "inbox")) { model.step(-1) }
            iconButton("chevron.down", help: NSLocalizedString("Next (j)", comment: "inbox")) { model.step(1) }
            if let sid = decision.sessionID {
                iconButton("bubble.left.and.text.bubble.right", help: NSLocalizedString("Open the session (o)", comment: "inbox")) {
                    model.host?.inboxOpenChat(sid)
                }
            }
            if decision.kind != .consent, model.tab == .needsYou {
                iconButton("checkmark", help: NSLocalizedString("Mark as done (e)", comment: "inbox")) {
                    withAnimation { model.dismiss(decision.id) }
                }
            }
    }

    private func iconButton(_ symbol: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.primary.opacity(0.05)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }

    // MARK: Title

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(decision.subject)
                .font(InboxStyle.title)
                .tracking(-0.3)
                .lineLimit(3)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Chip(text: decision.kind.label, symbol: decision.kind.symbol, tint: InboxStyle.kindTint(decision.kind))
                Chip(text: decision.priority.label, leading: AnyView(InboxPriorityBars(priority: decision.priority)))
                if !decision.workspace.isEmpty {
                    Chip(text: decision.workspace, symbol: "shippingbox")
                }
                if let dl = decision.deadline {
                    Chip(text: "", leading: AnyView(Countdown(deadline: dl).font(.system(size: 11.5, weight: .medium))))
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Earlier messages

    private func earlier(_ items: [TranscriptItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.snappy) { showEarlier.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(showEarlier ? 90 : 0))
                    Text(String(format: NSLocalizedString("%d earlier messages", comment: "inbox"), items.count))
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showEarlier {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { i, it in
                        earlierRow(it)
                        if i < items.count - 1 {
                            Rectangle().fill(Color.acHairline).frame(height: 1).padding(.leading, 34)
                        }
                    }
                }
                .padding(.vertical, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    @ViewBuilder
    private func earlierRow(_ it: TranscriptItem) -> some View {
        let mine: Bool = { if case .userText = it.kind { return true }; return false }()
        let text: String = {
            switch it.kind {
            case .userText(let t), .assistantText(let t): return t
            default: return ""
            }
        }()
        HStack(alignment: .top, spacing: 10) {
            if mine {
                Circle().fill(Color.primary.opacity(0.08)).frame(width: 22, height: 22)
                    .overlay(Image(systemName: "person.fill").font(.system(size: 10)).foregroundStyle(.secondary))
            } else {
                SenderMark(tool: decision.tool, kind: decision.kind, size: 22)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(mine ? NSLocalizedString("You", comment: "inbox") : decision.sender)
                    .font(.system(size: 12, weight: .semibold))
                Text(DecisionInboxModel.oneLine(text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
    }

    // MARK: The letter

    private var letter: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                SenderMark(tool: decision.tool, kind: decision.kind, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(decision.sender).font(.system(size: 13, weight: .semibold))
                    Text((detail?.messageAt ?? decision.at).formatted(date: .abbreviated, time: .shortened))
                        .font(InboxStyle.meta)
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if model.loading.contains(decision.id) { ProgressView().controlSize(.small) }
            }
            content
        }
        .padding(22)
        .background(
            RoundedRectangle(cornerRadius: InboxStyle.cardRadius, style: .continuous)
                .fill(Color.platformControlBackground.opacity(0.65))
                .shadow(color: .black.opacity(0.04), radius: 14, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: InboxStyle.cardRadius, style: .continuous)
                .strokeBorder(Color.acHairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var content: some View {
        switch decision.kind {
        case .consent:
            Text(consentMessage)
                .font(.system(size: 13.5))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            // What it asks about (a prompt injection's flagged text), as
            // plain text, before any choice is offered.
            if let detail = consent?.detail {
                ScrollView {
                    Text(verbatim: detail)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 280)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.acHairline, lineWidth: 1))
            }
        case .taskAsk:
            prose(model.host?.inboxTasks.first { $0.id == decision.taskID }?.pendingQuestion ?? decision.preview)
        default:
            if let m = detail?.message, !m.isEmpty {
                prose(m)
            } else if detail == nil {
                Text(decision.preview).font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
            ForEach(Array((detail?.charts ?? []).enumerated()), id: \.offset) { DisplayCard(request: $1) }
            if let qs = detail?.questions, !qs.isEmpty {
                questionsView(qs)
            } else if let p = detail?.prompt {
                promptView(p)
            } else if decision.kind == .failure || decision.kind == .signIn {
                failureView
            }
        }
    }

    /// The agent's words as the chat shows them: tables, code and diagrams too.
    private func prose(_ text: String) -> some View {
        #if os(iOS) || os(visionOS)
        TranscriptProse(text: text, bodySize: 16, serif: false)
        #else
        TranscriptProse(text: text, bodySize: 13.5)
        #endif
    }

    private var consent: DecisionConsent? {
        model.host?.inboxConsents.first { "c:" + $0.id.uuidString == decision.id }
    }

    private var consentMessage: String { consent?.message ?? decision.preview }

    // Questions: each with its options, numbered like the keys that pick them.
    private func questionsView(_ qs: [TranscriptQuestion]) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(qs.enumerated()), id: \.offset) { qi, q in
                VStack(alignment: .leading, spacing: 10) {
                    if !q.header.isEmpty {
                        Text(q.header.uppercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(.tertiary)
                    }
                    Text(TranscriptTable.inline(q.question))
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if q.multiSelect {
                        Text(NSLocalizedString("Pick any that apply", comment: "inbox"))
                            .font(InboxStyle.meta).foregroundStyle(.tertiary)
                    }
                    VStack(spacing: 6) {
                        ForEach(Array(q.options.enumerated()), id: \.offset) { oi, o in
                            let rec = Self.recommended(o.label)
                            OptionRow(number: qs.count == 1 ? oi + 1 : nil, label: rec.label, detail: o.description,
                                      selected: picked(qi, oi), multi: q.multiSelect, suggested: rec.is) {
                                toggle(qi, oi, multi: q.multiSelect)
                            }
                        }
                    }
                    if model.takesWords(decision.id) { wordsField(qi, multi: q.multiSelect) }
                }
            }
        }
        .padding(.top, 4)
    }

    /// The question answered in words: the agent's picker's own row for it
    /// ("Type something else"). Typing in it replaces a single-select's pick.
    private func wordsField(_ qi: Int, multi: Bool) -> some View {
        TextField(NSLocalizedString("Type something else…", comment: "inbox"),
                  text: Binding(get: { texts[qi] ?? "" }, set: { t in
                      texts[qi] = t
                      if !multi, !t.trimmingCharacters(in: .whitespaces).isEmpty, picks.indices.contains(qi) { picks[qi] = [] }
                  }))
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .focused($wordsFocused, equals: qi)
            .onSubmit { primary?() }
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.acHairline, lineWidth: 1))
            .disabled(busy)
    }

    /// Question q's answer in words, if typed.
    private func words(_ q: Int) -> String? {
        guard let t = texts[q]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// "24 hours (Recommended)": the agent's own pick, shown as a tag.
    static func recommended(_ label: String) -> (label: String, is: Bool) {
        for mark in [" (Recommended)", " (recommended)"] where label.hasSuffix(mark) {
            return (String(label.dropLast(mark.count)), true)
        }
        return (label, false)
    }

    private func promptView(_ p: TerminalPrompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(p.headline)
                .font(.system(size: 15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if !p.detail.isEmpty {
                Text(p.detail)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            }
            switch p.kind {
            case .picker where !p.partial && !p.options.isEmpty:
                VStack(spacing: 6) {
                    ForEach(p.cardOptions) { o in
                        OptionRow(number: o.index, label: o.label, detail: o.detail ?? "",
                                  selected: false, multi: false,
                                  suggested: o.index == p.cardHighlight,
                                  caution: TerminalPrompt.isBlanketApproval(o.label)) {
                            Task { await model.pick(decision.id, option: o.index) }
                        }
                        .disabled(busy)
                    }
                }
            case .trust where p.canAnswerTrust:
                EmptyView()
            default:
                Text(NSLocalizedString("This one is answered in its session.", comment: "inbox"))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    private var failureView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let f = detail?.failure {
                Text(f.headline).font(.system(size: 15, weight: .semibold))
                if !f.detail.isEmpty {
                    Text(f.detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            } else {
                Text(decision.preview).font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    // MARK: Picking

    private func picked(_ q: Int, _ o: Int) -> Bool { picks.indices.contains(q) && picks[q].contains(o) }

    private func toggle(_ q: Int, _ o: Int, multi: Bool) {
        guard !busy else { return }
        if picks.count <= q { picks += Array(repeating: [], count: q + 1 - picks.count) }
        if multi {
            if let i = picks[q].firstIndex(of: o) { picks[q].remove(at: i) } else { picks[q].append(o) }
        } else {
            picks[q] = [o]
            texts[q] = nil     // an option instead of words
        }
    }

    private func pickNumber(_ n: Int) {
        if let qs = detail?.questions, qs.count == 1 {
            guard n <= qs[0].options.count else { return }
            toggle(0, n - 1, multi: qs[0].multiSelect)
        } else if let p = detail?.prompt, p.kind == .picker, !p.partial, p.options.contains(where: { $0.index == n }) {
            Task { await model.pick(decision.id, option: n) }
        } else if decision.kind == .consent, n <= decision.choices.count {
            _ = model.choose(decision.id, choice: n - 1)
        }
    }

    private var answerTexts: [String?] {
        (detail?.questions.indices).map { $0.map { words($0) } } ?? []
    }

    private var questionsAnswered: Bool {
        guard let qs = detail?.questions, !qs.isEmpty, picks.count == qs.count,
              DecisionInboxModel.sameRound(qs, pickedRound) else { return false }
        let worded = model.takesWords(decision.id)
        return zip(qs, picks).enumerated().allSatisfy { i, qp in
            qp.0.multiSelect || !qp.1.isEmpty || (worded && words(i) != nil)
        }
    }

    // MARK: Actions

    private var needsComposer: Bool {
        switch decision.kind {
        case .turnDone, .taskAsk, .failure: return true
        case .question: return detail != nil && detail?.questions.isEmpty == true && detail?.prompt == nil
        default: return false
        }
    }

    /// What ↵ does.
    private var primary: (() -> Void)? {
        if let qs = detail?.questions, !qs.isEmpty {
            return questionsAnswered ? { Task { await model.answer(decision.id, picks: picks, texts: answerTexts, round: pickedRound) } } : nil
        }
        if let p = detail?.prompt {
            if p.kind == .trust, p.canAnswerTrust { return { Task { await model.pick(decision.id, option: 0) } } }
            if p.kind == .picker, let h = p.cardHighlight { return { Task { await model.pick(decision.id, option: h) } } }
        }
        if decision.kind == .signIn, let sid = decision.sessionID { return { model.host?.inboxOpenChat(sid) } }
        if needsComposer { return { composerFocused = true } }
        return nil
    }

    @ViewBuilder
    private var actionArea: some View {
        if needsComposer {
            composer
        } else {
            HStack(spacing: 10) { actionButtons }
                .padding(6)
                .background(Capsule().fill(.regularMaterial).shadow(color: .black.opacity(0.12), radius: 18, y: 8))
                .overlay(Capsule().strokeBorder(Color.acHairline, lineWidth: 1))
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if let qs = detail?.questions, !qs.isEmpty {
            if questionsAnswered {
                InboxPillButton(title: NSLocalizedString("Send answer", comment: "inbox"), key: "↵", busy: busy) {
                    Task { await model.answer(decision.id, picks: picks, texts: answerTexts, round: pickedRound) }
                }
            } else {
                // Nothing to send yet: say how to pick, not a dead button.
                HStack(spacing: 8) {
                    Text(NSLocalizedString("Pick an answer", comment: "inbox"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    if qs.count == 1, chrome.keyHints { InboxKeycap(key: "1–\(qs[0].options.count)") }
                }
                .padding(.horizontal, 16)
                .frame(height: 36)
            }
            chatButton
        } else if let p = detail?.prompt {
            if p.kind == .trust, p.canAnswerTrust {
                InboxPillButton(title: NSLocalizedString("Trust this folder", comment: "inbox"), key: "↵", busy: busy) {
                    Task { await model.pick(decision.id, option: 0) }
                }
            } else if p.kind == .picker, let h = p.cardHighlight,
                      let o = p.options.first(where: { $0.index == h }) {
                InboxPillButton(title: o.label, key: "↵", busy: busy) {
                    Task { await model.pick(decision.id, option: h) }
                }
            }
            InboxPillButton(title: NSLocalizedString("Decline", comment: "inbox: press Esc on the agent's dialog"),
                       primary: false, busy: false, disabled: busy) {
                Task { await model.decline(decision.id) }
            }
            chatButton
        } else if decision.kind == .consent {
            ForEach(Array(decision.choices.enumerated()), id: \.offset) { i, c in
                InboxPillButton(title: c, key: "\(i + 1)", primary: i != decision.denyIndex,
                           tint: Color(hex: "#E5484D")) {
                    _ = model.choose(decision.id, choice: i)
                }
            }
        } else if decision.kind == .signIn {
            InboxPillButton(title: NSLocalizedString("Sign in", comment: "inbox"), key: "↵") {
                if let sid = decision.sessionID { model.host?.inboxOpenChat(sid) }
            }
        } else {
            if model.loading.contains(decision.id) {
                ProgressView().controlSize(.small).padding(.horizontal, 12)
            }
            chatButton
        }
    }

    @ViewBuilder
    private var chatButton: some View {
        if let sid = decision.sessionID {
            InboxPillButton(title: NSLocalizedString("Open session", comment: "inbox"), key: "O", primary: false) {
                model.host?.inboxOpenChat(sid)
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 0) {
            TextField(placeholder, text: Binding(get: { draft }, set: { model.drafts[decision.id] = $0.isEmpty ? nil : $0 }), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .lineLimit(1...8)
                // Locked while its reply waits to go in (up to the typing
                // wait, minutes behind a draft in the terminal): what was
                // typed meanwhile was never sent, and went with the reader
                // once the reply resolved it (Finding: "Delayed local inbox
                // delivery erases edits made while a reply is pending").
                .disabled(busy)
                .focused($composerFocused)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 10)
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    send(); return .handled
                }
                .onKeyPress(.escape) {
                    composerFocused = false
                    readerFocused = true
                    return .handled
                }
            HStack(spacing: 8) {
                if decision.kind == .failure {
                    quickReply(NSLocalizedString("Try again", comment: "inbox quick reply"),
                               NSLocalizedString("Please try again.", comment: "inbox quick reply sent to the agent"))
                }
                if decision.kind == .turnDone {
                    quickReply(NSLocalizedString("Continue", comment: "inbox quick reply"),
                               NSLocalizedString("Continue.", comment: "inbox quick reply sent to the agent"))
                }
                Spacer()
                if decision.kind != .consent, model.tab == .needsYou {
                    InboxPillButton(title: NSLocalizedString("Done", comment: "inbox: put away"), key: "E",
                               primary: false) {
                        withAnimation { model.dismiss(decision.id) }
                    }
                }
                InboxPillButton(title: decision.kind == .taskAsk ? NSLocalizedString("Answer", comment: "inbox")
                                                            : NSLocalizedString("Reply", comment: "inbox"),
                           key: "⌘↵", busy: busy,
                           disabled: draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { send() }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.12), radius: 20, y: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(composerFocused ? Color.accentColor.opacity(0.45) : Color.acHairline, lineWidth: 1)
        )
        .frame(maxWidth: InboxStyle.column)
        .animation(.easeOut(duration: 0.15), value: composerFocused)
    }

    private func quickReply(_ title: String, _ text: String) -> some View {
        Button {
            // What is being written stays: this wasn't it.
            Task { _ = await model.reply(decision.id, text) }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(Capsule().fill(Color.primary.opacity(0.05)))
                .overlay(Capsule().strokeBorder(Color.acHairline))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private var placeholder: String {
        String(format: NSLocalizedString("Reply to %@…", comment: "inbox composer"), decision.sender)
    }

    private func send() {
        guard !busy else { return }
        let text = draft, id = decision.id
        Task {
            if await model.reply(id, text) { model.drafts[id] = nil }
        }
    }
}

/// One answer to pick: its number (the key), its words, what it means.
private struct OptionRow: View {
    let number: Int?
    let label: String
    var detail: String = ""
    let selected: Bool
    let multi: Bool
    var suggested = false
    var caution = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    if multi {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.25), lineWidth: 1.5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Color.accentColor : .clear))
                            .frame(width: 18, height: 18)
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        }
                    } else if let number {
                        Text("\(number)")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(selected ? Color.accentColor : Color.primary.opacity(0.07)))
                            .foregroundStyle(selected ? Color.white : Color.secondary)
                    } else {
                        Circle()
                            .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.25), lineWidth: selected ? 6 : 1.5)
                            .frame(width: 18, height: 18)
                    }
                }
                .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(label).font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(caution ? Color(hex: "#F76B15") : .primary)
                        if suggested {
                            Text(NSLocalizedString("Suggested", comment: "inbox option"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6).frame(height: 16)
                                .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                        }
                    }
                    if !detail.isEmpty {
                        Text(TranscriptTable.inline(detail)).font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.09) : (hover ? Color.primary.opacity(0.04) : Color.primary.opacity(0.02)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.5) : Color.acHairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: selected)
    }
}

// MARK: - Sidebar

/// The sidebar's top: Inbox and In progress (the inbox's lists), and Chats —
/// the conversations, folded away unless asked for.
struct InboxNavSection: View {
    @Bindable var inbox: DecisionInboxModel
    @Bindable var list: SessionListModel
    let onShow: (DecisionInboxModel.Tab) -> Void

    var body: some View {
        VStack(spacing: 1) {
            row(symbol: "tray.full", title: NSLocalizedString("Inbox", comment: "sidebar"),
                count: inbox.askCount > 0 ? inbox.askCount : inbox.freshCount, highlight: inbox.askCount > 0,
                selected: list.inboxSelected) { onShow(.needsYou) }
        }
    }

    private func row(symbol: String, title: String, count: Int, highlight: Bool, selected: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(highlight ? Color.white : Color.secondary)
                        .padding(.horizontal, highlight ? 6 : 0)
                        .frame(minWidth: 18, minHeight: 17)
                        .background(Capsule().fill(highlight ? Color.accentColor : Color.clear))
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.acSelection : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.snappy, value: count)
    }
}

/// Above the turns that finished lately, under what waits on the user.
private struct JustFinishedHeader: View {
    let afterAsks: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(NSLocalizedString("Just finished", comment: "inbox: the group of turns that finished in the last day"))
                .font(.system(size: 11, weight: .semibold))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Rectangle().fill(Color.acHairline).frame(height: 1)
        }
        .padding(.horizontal, 14)
        .padding(.top, afterAsks ? 16 : 4)
        .padding(.bottom, 4)
        .help(NSLocalizedString("Turns that ended in the last day, unread. They move to Done after a day.", comment: "inbox"))
    }
}
