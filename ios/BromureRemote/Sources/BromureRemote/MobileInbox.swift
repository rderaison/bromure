import SwiftUI

// The decisions inbox on iPhone and iPad: the Mac's own (DecisionInboxModel
// and DecisionInboxView, fed by RemoteInboxHost as the Mac's mirror window
// is), under the navigation bar instead of its own title.

/// One server's inbox, kept for as long as its mirror is: the sidebar row
/// and the home card count from it whichever screen is up, and the phone and
/// iPad layouts (an iPhone Duo folding swaps them) share what was read.
@MainActor
final class MobileInbox {
    let model: DecisionInboxModel
    private let source: RemoteInboxHost
    private weak var controller: RemoteHostController?
    /// Where "Open session" and a task's message go: the layout on screen
    /// says (the phone pushes, the iPad selects).
    var openSession: (UUID) -> Void = { _ in }
    var openTasks: () -> Void = {}

    private init(_ c: RemoteHostController) {
        controller = c
        model = DecisionInboxModel(host: nil)
        weak var route: MobileInbox?
        source = RemoteInboxHost(controller: c,
                                 openChat: { id in route?.openSession(id) },
                                 openTask: { _ in route?.openTasks() })
        route = self
        model.host = source
        model.start()
    }

    private static var all: [ObjectIdentifier: MobileInbox] = [:]

    /// The server's inbox (made the first time it's asked for).
    static func of(_ c: RemoteHostController) -> MobileInbox {
        // A mirror gone since: its inbox (and its timer) with it.
        for (k, v) in all where v.controller == nil {
            v.model.stop()
            all[k] = nil
        }
        let key = ObjectIdentifier(c)
        if let i = all[key], i.controller === c { return i }
        let i = MobileInbox(c)
        all[key] = i
        return i
    }

    /// The host left (`HostControllerStore` stopped its controller): its
    /// inbox goes now -- timer, routes and what it read -- not when the
    /// controller is finally freed, which the screens' routes put off
    /// (Finding CWE-401, "Mobile inbox navigation callbacks retain
    /// departed hosts and keep fetching transcripts").
    static func retire(_ c: RemoteHostController) {
        guard let i = all.removeValue(forKey: ObjectIdentifier(c)) else { return }
        i.model.stop()
        i.model.host = nil
        i.openSession = { _ in }
        i.openTasks = {}
    }
}

/// The inbox as a pushed screen (iPhone) or the detail column (iPad).
struct MobileInboxScreen: View {
    let model: DecisionInboxModel
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(controller: RemoteHostController) { model = MobileInbox.of(controller).model }
    init(model: DecisionInboxModel) { self.model = model }

    var body: some View {
        let reading = model.openID != nil
        DecisionInboxView(model: model)
            .environment(\.inboxChrome, .touch(compact: sizeClass == .compact))
            .navigationTitle(reading ? "" : String(localized: "Inbox"))
            .navigationBarTitleDisplayMode(.inline)
            // A message open: back goes to the list first, as the Mac's
            // breadcrumb does.
            .navigationBarBackButtonHidden(reading)
            .toolbar {
                if reading {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            model.close()
                        } label: {
                            Label("Inbox", systemImage: "chevron.backward")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                }
            }
            .onAppear { model.refresh() }
    }
}

/// The inbox's line on the iPhone home: what waits on the user, else what
/// just finished, else that nothing does — as the Mac sidebar's badge
/// counts.
struct MobileInboxCard: View {
    let controller: RemoteHostController

    var body: some View {
        let model = MobileInbox.of(controller).model
        let asks = model.askCount, fresh = model.freshCount
        HStack(spacing: 12) {
            Image(systemName: "tray.full")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(asks > 0 ? Color.accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("Inbox").font(.body.weight(.semibold))
                Text(Self.summary(asks: asks, fresh: fresh, working: model.inProgress.count))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if asks > 0 || fresh > 0 {
                Text("\(asks > 0 ? asks : fresh)")
                    .font(.footnote.weight(.bold)).monospacedDigit()
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(asks > 0 ? Color.accentColor : Color.secondary.opacity(0.15)))
                    .foregroundStyle(asks > 0 ? Color.white : Color.secondary)
                    .contentTransition(.numericText())
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .contentShape(Rectangle())
        .animation(.snappy, value: asks + fresh)
    }

    static func summary(asks: Int, fresh: Int, working: Int) -> String {
        var parts: [String] = []
        if asks > 0 { parts.append(String(localized: "\(asks) waiting on you")) }
        if fresh > 0 { parts.append(String(localized: "\(fresh) just finished")) }
        if parts.isEmpty {
            return working > 0 ? String(localized: "Nothing needs you · \(working) at work")
                               : String(localized: "Nothing needs you")
        }
        return parts.joined(separator: " · ")
    }
}
