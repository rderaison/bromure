import SwiftUI

// Teleport's window (Teleport.swift): where the session goes, what it needs
// there, what the fresh agent is told; then the copy as it goes. The same on
// the Mac that holds the workspaces, on a remote Mac, an iPhone and an iPad.
// A Mac also offers the workspaces of the other servers it's connected to.

/// What to open in a destination's settings.
enum TeleportFix { case models, credentials }

/// A workspace, on the session's own server (nil) or another.
struct TeleportPlace: Hashable {
    var server: UUID?
    var id: UUID
}

@MainActor
final class TeleportModel: ObservableObject {
    private let session: UUID?
    let title: String
    let agent: String
    /// The other servers connected to now.
    private let others: () -> [TeleportServer]
    /// One call to the host (POST …/teleport); nil: no answer.
    private let request: ([String: Any]) async -> [String: Any]?
    /// Show the session it started.
    let open: (UUID) -> Void
    /// Open a destination's settings.
    var settings: (UUID, TeleportFix) -> Void

    @Published private(set) var plan: TeleportPlan?
    @Published private(set) var required: Set<String> = []
    /// The other servers' workspaces, as last heard.
    @Published private(set) var away: [(server: TeleportServer, destinations: [TeleportPlan.Destination])] = []
    @Published var picked: TeleportPlace?
    @Published var handoff = ""
    @Published private(set) var note: String?
    @Published private(set) var status: TeleportStatus?
    @Published private(set) var reading = false
    private var checked = false

    init(session: UUID? = nil, title: String, agent: String, others: @escaping () -> [TeleportServer] = { [] },
         request: @escaping ([String: Any]) async -> [String: Any]?,
         open: @escaping (UUID) -> Void, settings: @escaping (UUID, TeleportFix) -> Void) {
        self.session = session; self.title = title; self.agent = agent; self.others = others
        self.request = request; self.open = open; self.settings = settings
    }

    var running: Bool { status?.over == false }
    /// To another server: carried by this client.
    private var crossing: TeleportCrossing? { session.flatMap { TeleportCrossing.going[$0] } }
    var crosses: Bool { crossing != nil }

    private func at(_ p: TeleportPlace?) -> TeleportPlan.Destination? {
        guard let p else { return nil }
        let list = p.server == nil ? plan?.destinations : away.first { $0.server.id == p.server }?.destinations
        return list?.first { $0.id == p.id }
    }
    var destination: TeleportPlan.Destination? { at(picked).flatMap { $0.ready ? $0 : nil } }
    /// The other server picked.
    var server: TeleportServer? { away.first { $0.server.id == picked?.server }?.server }
    /// Where the one under way goes.
    var goingTo: String {
        if let c = crossing { return c.destination }
        return plan?.destinations.first { $0.id == status?.to }?.name ?? ""
    }
    var best: UUID? {
        let ranked = TeleportPlan.ranked(plan?.destinations ?? [])
        return ranked.count > 1 ? ranked.first?.id : nil
    }

    /// While the window is open: the plan (settings change meanwhile, a
    /// workspace wakes), or the transfer.
    func follow() async {
        while !Task.isCancelled {
            if running { await followRun() } else { await load() }
            try? await Task.sleep(nanoseconds: running ? 700_000_000 : plan == nil ? 2_000_000_000 : 5_000_000_000)
        }
    }

    func load() async {
        if status == nil, let c = crossing, !c.status.over { status = c.status }
        let asked = required, first = plan == nil
        guard let r = await request(first ? ["op": "plan"] : ["op": "plan", "required": asked.sorted()]) else {
            if first { note = NSLocalizedString("The host didn’t answer. Trying again…", comment: "teleport") }
            return
        }
        guard let p = TeleportWire.read(TeleportPlan.self, r) else {
            if first { note = r["error"] as? String }
            return
        }
        // Something was ticked while it was on its way: the next one says.
        guard first ? plan == nil : required == asked else { return }
        if first {
            required = Set(p.required)
            checked = p.checked
            note = nil
            // One place to go: nothing to choose.
            let ready = p.destinations.filter(\.ready)
            if p.destinations.count == 1, let only = ready.first, p.tool == nil || others().isEmpty {
                picked = TeleportPlace(id: only.id)
            }
        }
        if p != plan { plan = p }
        // Closed while it copied, or begun on another device: show it.
        if status == nil, let going = p.going { status = going }
        await loadAway(p)
        if picked != nil, destination == nil { picked = nil }
    }

    private func loadAway(_ p: TeleportPlan) async {
        guard let tool = p.tool else { return }
        let servers = others()
        away.removeAll { a in !servers.contains { $0.id == a.server.id } }
        let needs = p.options.filter { required.contains($0.id) }.map(TeleportWire.json)
        // Each when it answers; one that doesn't holds none of the others up.
        await withTaskGroup(of: Void.self) { group in
            for s in servers {
                group.addTask { @MainActor in
                    guard let r = await s.request(UUID(), ["op": "destinations", "tool": tool, "needs": needs]),
                          let list = TeleportWire.read([TeleportPlan.Destination].self, r["destinations"]) else { return }
                    if let i = self.away.firstIndex(where: { $0.server.id == s.id }) {
                        if self.away[i].destinations != list { self.away[i].destinations = list }
                    } else if !list.isEmpty {
                        self.away.append((s, list))
                        self.away.sort { $0.server.name.localizedStandardCompare($1.server.name) == .orderedAscending }
                    }
                }
            }
        }
    }

    func need(_ id: String, _ on: Bool) {
        if on { required.insert(id) } else { required.remove(id) }
        Task { await load() }
    }

    func copy(_ c: TeleportPlan.Missing, to d: TeleportPlan.Destination) {
        guard let from = plan?.from else { return }
        Task {
            let r = await request(["op": "copy", "to": d.id.uuidString, "item": c.id,
                                   "from": from, "name": d.name, "title": c.title])
            note = r == nil ? NSLocalizedString("The host didn’t answer.", comment: "teleport") : r?["error"] as? String
            await load()
            if note == nil, plan?.destinations.first(where: { $0.id == d.id })?.ready == true { picked = TeleportPlace(id: d.id) }
        }
    }

    func addContext() {
        reading = true
        Task {
            defer { reading = false }
            let r = await request(["op": "context"])
            guard let text = r?["context"] as? String else {
                note = r?["error"] as? String ?? NSLocalizedString("The host didn’t answer.", comment: "teleport")
                return
            }
            note = nil
            handoff += (handoff.isEmpty ? "" : "\n\n") + "Prior conversation for context:\n" + text
        }
    }

    func start() {
        guard let d = destination, !running else { return }
        if let server, let session, let plan, let tool = plan.tool {
            note = nil
            status = TeleportCrossing.start(session, from: request, to: server, d, tool: tool,
                                            needs: plan.options.filter { required.contains($0.id) },
                                            required: required.sorted(), checked: checked, title: title, message: handoff).status
            return
        }
        let run = UUID()
        note = nil
        status = TeleportStatus(run: run, to: d.id, phase: .waking)
        let body: [String: Any] = ["op": "start", "run": run.uuidString, "to": d.id.uuidString,
                                   "required": required.sorted(), "checked": checked, "message": handoff]
        Task {
            // The same run each time: a lost answer doesn't start it twice.
            for _ in 0..<3 {
                if let r = await request(body) { take(r); return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            failed(NSLocalizedString("The host didn’t answer.", comment: "teleport"))
        }
    }

    private func followRun() async {
        if let c = crossing, let session {
            status = c.status
            guard c.status.over else { return }
            TeleportCrossing.forget(session)
            if let more = c.status.required { required.formUnion(more); checked = true }
            if c.status.phase == .failed { failed(c.status.why ?? "") }
            if let new = c.status.session { c.server.open(new) }
            return
        }
        guard let run = status?.run, let r = await request(["op": "status", "run": run.uuidString]) else { return }
        // Not begun yet: `start` is still on its way.
        if r["error"] as? String == "unknown run", status?.phase == .waking { return }
        take(r)
    }

    private func take(_ r: [String: Any]) {
        guard running else { return }
        guard let s = TeleportWire.read(TeleportStatus.self, r) else {
            failed(r["error"] as? String ?? NSLocalizedString("The host didn’t answer.", comment: "teleport"))
            return
        }
        status = s
        if let more = s.required { required.formUnion(more); checked = true }
        if s.phase == .failed { failed(s.why ?? "") }
        if s.phase == .done, let id = s.session { open(id) }
    }

    private func failed(_ why: String) {
        status = nil
        note = why
        Task { await load() }
    }

    #if os(macOS)
    /// For the pictures (`__shot-ui teleport…`).
    func show(plan: TeleportPlan, picked: UUID?, handoff: String, status: TeleportStatus?,
              away: [(server: TeleportServer, destinations: [TeleportPlan.Destination])] = []) {
        self.away = away
        self.plan = plan; required = Set(plan.required); self.picked = picked.map { TeleportPlace(id: $0) }
        self.handoff = handoff; self.status = status
    }
    #endif
}

struct TeleportView: View {
    @ObservedObject var model: TeleportModel
    var close: () -> Void
    @State private var copying: (what: TeleportPlan.Missing, to: TeleportPlan.Destination)?
    @State private var asking = false
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 16)
            if let s = model.status {
                TeleportProgress(status: s, from: model.plan?.from ?? "",
                                 to: model.goingTo)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        destinations
                        needs
                        handoff
                    }
                    .padding(.horizontal, 22).padding(.bottom, 18)
                }
            }
            footer
        }
        .animation(still ? nil : .snappy(duration: 0.25), value: model.status?.phase)
        .animation(still ? nil : .snappy(duration: 0.2), value: model.picked)
        .task { await model.follow() }
        .alert(String(format: NSLocalizedString("Copy the %@ credentials to “%@”?", comment: "teleport: service, workspace"),
                      copying?.what.title ?? "", copying?.to.name ?? ""),
               isPresented: Binding(get: { copying != nil }, set: { if !$0 { copying = nil } })) {
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("Copy", comment: "")) {
                if let c = copying { model.copy(c.what, to: c.to) }
            }
        } message: {
            Text(NSLocalizedString("Agents there will be able to use them. The copy keeps its approval settings, and stays even if you don’t teleport.", comment: "teleport: copy credentials"))
        }
        .alert(question,
               isPresented: $asking) {
            Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("Teleport", comment: "teleport")) { model.start() }
        } message: {
            Text(NSLocalizedString("The branch, its whole history and every file Git doesn’t ignore are copied there, any secrets in them included.", comment: "teleport: confirm"))
        }
    }

    private var question: String {
        let name = model.destination?.name ?? ""
        guard let server = model.server else {
            return String(format: NSLocalizedString("Teleport to “%@”?", comment: "teleport: workspace"), name)
        }
        return String(format: NSLocalizedString("Teleport to “%@” on “%@”?", comment: "teleport: workspace, server"), name, server.name)
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.accentColor.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text(String(format: NSLocalizedString("A fresh %@ goes on in another workspace. This one stays as it is.", comment: "teleport: agent"), model.agent))
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
    }

    // MARK: Where

    @ViewBuilder private var destinations: some View {
        VStack(alignment: .leading, spacing: 8) {
            label(NSLocalizedString("Where to", comment: "teleport"))
            if let plan = model.plan {
                if plan.destinations.isEmpty, model.away.isEmpty {
                    Text(NSLocalizedString("There’s no other workspace yet. Create one first.", comment: "teleport"))
                        .font(.system(size: 13)).foregroundStyle(.secondary).padding(.vertical, 8)
                }
                ForEach(plan.destinations) { row($0) }
                ForEach(model.away.filter { !$0.destinations.isEmpty }, id: \.server.id) { a in
                    Label(a.server.name, systemImage: "server.rack")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 8)
                    ForEach(a.destinations) { row($0, on: a.server) }
                }
            } else {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text(NSLocalizedString("Checking the workspaces…", comment: "teleport"))
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }.padding(.vertical, 12)
            }
        }
    }

    private func row(_ d: TeleportPlan.Destination, on server: TeleportServer? = nil) -> some View {
        let place = TeleportPlace(server: server?.id, id: d.id)
        let on = model.picked == place && d.ready
        let settings = server?.settings ?? model.settings
        return VStack(alignment: .leading, spacing: 9) {
            Button { model.picked = place } label: {
                HStack(spacing: 11) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Text(d.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                            if server == nil, d.id == model.best {
                                Text(NSLocalizedString("Best fit", comment: "teleport: suggested workspace"))
                                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.13)))
                            }
                        }
                        Text(facts(d)).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Circle().fill(d.running ? Color.green : Color.secondary.opacity(0.35)).frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!d.ready)
            .accessibilityAddTraits(on ? .isSelected : [])
            if let issue = d.issue {
                fix(issue, icon: "cpu") {
                    Button(NSLocalizedString("Models…", comment: "teleport: open the workspace's models")) { settings(d.id, .models) }
                }
            }
            ForEach(d.missing) { c in
                fix(String(format: c.copies || c.none == true ? NSLocalizedString("No %@ credentials", comment: "teleport: service")
                                            : NSLocalizedString("Different %@ credentials", comment: "teleport: service"), c.title),
                    icon: "key") {
                    if c.copies {
                        Button(NSLocalizedString("Copy…", comment: "teleport: copy credentials")) { copying = (c, d) }
                    }
                    Button(NSLocalizedString("Settings…", comment: "teleport: open the workspace's credentials")) { settings(d.id, .credentials) }
                }
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(on ? Color.accentColor.opacity(0.09) : Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(on ? Color.accentColor.opacity(0.7) : .clear, lineWidth: 1.5))
    }

    private func fix<B: View>(_ text: String, icon: String, @ViewBuilder _ buttons: () -> B) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(.orange).frame(width: 17)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 4)
            buttons().buttonStyle(.bordered).controlSize(.small)
        }
    }

    private func facts(_ d: TeleportPlan.Destination) -> String {
        var out = ["\(d.memoryGB) GB"]
        out.append(d.running ? NSLocalizedString("Awake", comment: "teleport: workspace state")
                             : NSLocalizedString("Will wake up", comment: "teleport: workspace state"))
        if d.busy > 0 {
            out.append(String(format: NSLocalizedString("%d working", comment: "teleport: agents at work"), d.busy))
        } else if d.open > 0 {
            out.append(String(format: NSLocalizedString("%d open", comment: "teleport: open sessions"), d.open))
        }
        return out.joined(separator: " · ")
    }

    // MARK: What it needs

    @ViewBuilder private var needs: some View {
        if let options = model.plan?.options, !options.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                label(NSLocalizedString("Credentials it needs", comment: "teleport"))
                VStack(spacing: 0) {
                    ForEach(options) { o in
                        Toggle(isOn: Binding(get: { model.required.contains(o.id) }, set: { model.need(o.id, $0) })) {
                            Text(o.title).font(.system(size: 13)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch).controlSize(.mini)
                        .padding(.horizontal, 13).padding(.vertical, 8)
                        if o.id != options.last?.id { Divider().padding(.leading, 13) }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
            }
        }
    }

    // MARK: What it's told

    private var handoff: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                label(NSLocalizedString("First message", comment: "teleport"))
                Spacer()
                Button { model.addContext() } label: {
                    Label(NSLocalizedString("Add Recent Conversation", comment: "teleport"), systemImage: "text.append")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless).disabled(model.reading)
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: $model.handoff)
                    .font(.system(size: 13)).scrollContentBackground(.hidden)
                    .padding(.horizontal, 8).padding(.vertical, 9)
                if model.handoff.isEmpty {
                    Text(NSLocalizedString("What should it do next?", comment: "teleport: placeholder"))
                        .font(.system(size: 13)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 13).padding(.vertical, 9).allowsHitTesting(false)
                }
            }
            .frame(height: 104)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let note = model.note, !note.isEmpty {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if model.running {
                    Text(model.crosses ? NSLocalizedString("You can close this, but keep Bromure open.", comment: "teleport: under way, carried by this app")
                                       : NSLocalizedString("It goes on if you close this.", comment: "teleport: under way"))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(model.running ? NSLocalizedString("Close", comment: "") : NSLocalizedString("Cancel", comment: ""), action: close)
                    .keyboardShortcut(.cancelAction).buttonStyle(.bordered)
                if model.status == nil {
                    Button(NSLocalizedString("Teleport…", comment: "teleport: asks first")) { asking = true }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(model.destination == nil)
                }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 22).padding(.vertical, 15)
        .background(alignment: .top) { Divider() }
    }
}

/// The two workspaces, and the repository on its way between them.
private struct TeleportProgress: View {
    let status: TeleportStatus
    let from: String
    let to: String
    @Environment(\.accessibilityReduceMotion) private var still

    private var part: CGFloat { status.phase == .waking ? 0 : CGFloat(status.percent) / 100 }

    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 0) {
                node(from, lit: true)
                track.padding(.horizontal, 6).padding(.bottom, 22)
                node(to, lit: status.phase == .done)
            }
            .frame(maxWidth: 400)
            Text(words).font(.system(size: 13, weight: .medium)).monospacedDigit()
                .foregroundStyle(.secondary).contentTransition(.numericText())
        }
        .padding(24)
        .animation(still ? nil : .smooth(duration: 0.4), value: status)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(words))
    }

    private var words: String {
        switch status.phase {
        case .waking: return NSLocalizedString("Getting both workspaces ready…", comment: "teleport")
        case .copying: return String(format: NSLocalizedString("Copying the repository · %d%%", comment: "teleport: percent"), status.percent)
        case .done: return NSLocalizedString("Done", comment: "teleport")
        case .failed: return ""
        }
    }

    private func node(_ name: String, lit: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "shippingbox")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(lit ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(width: 54, height: 54)
                .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(lit ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.primary.opacity(0.07))))
            Text(name).font(.system(size: 12)).lineLimit(1).frame(width: 104, height: 14)
        }
    }

    private var track: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule().fill(Color.accentColor).frame(width: g.size.width * part)
                if status.phase == .waking, !still {
                    LayerPulse(color: .accentColor, diameter: 5, opacity: 0.6...1,
                               travel: max(0, g.size.width - 5), duration: 1)
                        .frame(width: 5, height: 5)
                }
            }
        }
        .frame(height: 5)
    }
}

#if os(macOS)
import AppKit

/// One window per session teleported.
@MainActor
final class TeleportWindow: NSObject, NSWindowDelegate {
    private static var shown: [UUID: TeleportWindow] = [:]
    private let window: NSWindow
    private let id: UUID

    static func show(_ s: AgentSession, others: @escaping () -> [TeleportServer], request: @escaping ([String: Any]) async -> [String: Any]?,
                     open: @escaping (UUID) -> Void, settings: @escaping (UUID, TeleportFix) -> Void) {
        if let w = shown[s.id] { w.window.makeKeyAndOrderFront(nil); return }
        let id = s.id
        // Another server's `open` too is this window's end.
        func closing(_ s: TeleportServer) -> TeleportServer {
            TeleportServer(id: s.id, name: s.name, request: s.request,
                           open: { new in shown[id]?.window.close(); s.open(new) }, settings: s.settings)
        }
        let model = TeleportModel(session: id, title: s.title, agent: s.tool.displayName, others: { others().map(closing) },
                                  request: request, open: { new in shown[id]?.window.close(); open(new) }, settings: settings)
        let w = TeleportWindow(id: id, model: model, title: s.title)
        shown[id] = w
        w.window.makeKeyAndOrderFront(nil)
    }

    private init(id: UUID, model: TeleportModel, title: String) {
        self.id = id
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = NSLocalizedString("Teleport", comment: "teleport") + " · " + title
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 460, height: 460)
        window.delegate = self
        window.contentView = NSHostingView(rootView: TeleportView(model: model, close: { [weak window] in window?.performClose(nil) }))
        window.center()
    }

    func windowWillClose(_ notification: Notification) {
        window.contentView = nil
        Self.shown[id] = nil
    }
}

enum TeleportPreview {
    /// `__shot-ui teleport`, `teleport-servers`, `teleport-going`.
    @MainActor static func view(_ which: String) -> (AnyView, NSSize) {
        func d(_ name: String, _ gb: Int, up: Bool, busy: Int = 0, open: Int = 0, issue: String? = nil,
               missing: [TeleportPlan.Missing] = []) -> TeleportPlan.Destination {
            .init(id: UUID(), name: name, memoryGB: gb, running: up, busy: busy, open: open, issue: issue, missing: missing)
        }
        let list = [d("Staging", 16, up: true, open: 2), d("GPU box", 32, up: false),
                    d("Client work", 8, up: true, busy: 1,
                      missing: [.init(id: "git:x", title: "GitHub · octocat", copies: true)]),
                    d("Playground", 8, up: false, issue: TeleportReadiness.chooseModel("Claude Code"))]
        let model = TeleportModel(title: "Payment webhook retries", agent: "Claude Code", request: { _ in
            try? await Task.sleep(nanoseconds: 1 << 40); return nil }, open: { _ in }, settings: { _, _ in })
        model.show(plan: TeleportPlan(from: "API", options: [.init(id: "git:x", title: "GitHub · octocat"), .init(id: "linear", title: "Linear")],
                                      required: ["git:x"], checked: true, destinations: list),
                   picked: list[0].id, handoff: which == "teleport" ? "Finish the retry tests, then open a pull request." : "",
                   status: which != "teleport-going" ? nil : TeleportStatus(run: UUID(), to: list[0].id, phase: .copying, percent: 62),
                   away: which != "teleport-servers" ? [] : [
                       (TeleportServer(id: UUID(), name: "Build server", request: { _, _ in nil }, open: { _ in }, settings: { _, _ in }),
                        [d("Nightly", 64, up: true), d("Release", 16, up: false,
                                                      missing: [.init(id: "git:x", title: "GitHub · octocat", copies: false, none: true)])])])
        return (AnyView(ZStack { Color(nsColor: .windowBackgroundColor); TeleportView(model: model, close: {}) }),
                NSSize(width: 540, height: which == "teleport-going" ? 460 : which == "teleport" ? 760 : 960))
    }
}
#endif
