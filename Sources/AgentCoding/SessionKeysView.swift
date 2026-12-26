import SwiftUI
import UniformTypeIdentifiers

/// A size on the Mac; a touch screen's is larger.
private func pt(_ n: CGFloat) -> CGFloat {
    #if os(iOS)
    n + 3
    #else
    n
    #endif
}

/// The credentials of a session's workspace, in its toolbar: how many and of
/// what, at a glance; a click (⌃⌘K) lists them, ready for one to be pasted.
/// Nothing while they aren't known: an older host, an attached machine.
struct SessionKeysPill: View {
    let model: SessionKeysModel
    let id: UUID
    var onSettings: (UUID) -> Void
    var onRestart: (UUID) -> Void
    @State private var hovering = false

    var body: some View {
        // The task needs a view to hang on while there's no pill.
        ZStack {
            Color.clear.frame(width: 0, height: 0)
            if let s = model.states[id] { pill(s) }
        }
        .task(id: id) { await model.load(id) }
        .onChange(of: id) { old, _ in if model.shown == old { model.shown = nil } }
    }

    private var open: Binding<Bool> {
        Binding(get: { model.shown == id }, set: { model.shown = $0 ? id : (model.shown == id ? nil : model.shown) })
    }

    private func pill(_ s: SessionKeysModel.State) -> some View {
        Button { open.wrappedValue.toggle() } label: {
            HStack(spacing: 6) {
                if s.keys.isEmpty {
                    Image(systemName: "key.horizontal").font(.system(size: pt(11), weight: .medium)).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: -5) {
                        ForEach(Array(Self.icons(s.keys).enumerated()), id: \.offset) { i, kind in
                            KeyTile(kind: kind, size: 17)
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.background, lineWidth: 1))
                                .zIndex(Double(-i))
                        }
                    }
                }
                Text(verbatim: "\(s.keys.count)").font(.system(size: pt(12), weight: .medium)).monospacedDigit()
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(open.wrappedValue ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovering ? 0.11 : 0.06)))
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            .overlay(alignment: .topTrailing) {
                if s.restart { Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 1, y: -1) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(NSLocalizedString("Keys of this workspace: see them, or paste one (⌃⌘K)", comment: "toolbar"))
        .accessibilityLabel(String(format: NSLocalizedString("Keys: %d", comment: "toolbar: how many credentials a workspace has"), s.keys.count))
        .accessibilityHint(s.restart ? NSLocalizedString("Restart the workspace to use the new key", comment: "keys panel") : "")
        .popover(isPresented: open, arrowEdge: .bottom) {
            SessionKeysPanel(model: model, id: id, onSettings: onSettings, onRestart: onRestart)
                #if os(macOS)
                .frame(width: 370)
                #else
                .frame(minWidth: 340, maxWidth: 480, maxHeight: .infinity, alignment: .top)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #endif
        }
    }

    /// Up to three, each kind once.
    static func icons(_ keys: [SessionKeysModel.Key]) -> [String] {
        var out: [String] = []
        for k in keys where !out.contains(k.kind) { out.append(k.kind) }
        return Array(out.prefix(3))
    }
}

struct KeyTile: View {
    let kind: String
    var size: CGFloat = 26
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: CredentialEditorType(rawValue: kind)?.symbol ?? "key.horizontal.fill")
                    .font(.system(size: size * 0.48, weight: .semibold)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }

    private var color: Color {
        switch kind {
        case "git": return scheme == .dark ? Color(hex: "#59616B") : Color(hex: "#24292F")
        case "aws": return Color(hex: "#B8530C")
        case "database": return Color(hex: "#0E6E83")
        case "linear": return Color(hex: "#5B50C8")
        case "digitalOcean", "docker", "kubernetes": return Color(hex: "#1261C9")
        case "twilio": return Color(hex: "#C22B3B")
        case "agents": return Color(hex: "#8A4FBF")
        default: return Color(hex: "#5C5C66")
        }
    }
}

struct SessionKeysPanel: View {
    let model: SessionKeysModel
    let id: UUID
    var onSettings: (UUID) -> Void
    var onRestart: (UUID) -> Void

    @State private var website = ""
    @State private var variable = ""
    @FocusState private var asksWebsite: Bool
    #if os(macOS)
    @State private var asksThisMac = SessionKeysMac.unanswered
    #endif

    private var state: SessionKeysModel.State { model.states[id] ?? .init() }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            KeyPasteField(busy: model.busy) { text in Task { await model.paste(text, into: id) } }
            notice
            if let u = model.unknown.first { unknown(u) }
            if state.restart, !model.later.contains(id) { restart }
            if state.keys.isEmpty {
                Text(NSLocalizedString("No keys yet. Paste one: the agent can use it, and never sees it.", comment: "keys panel"))
                    .font(.system(size: pt(12))).foregroundStyle(.secondary).padding(.vertical, 4)
            } else { rows }
            offers
            Divider()
            footer
        }
        .padding(14)
        .task { await model.load(id) }
        .onDrop(of: [.fileURL], isTargeted: nil, perform: drop)
        .onChange(of: model.unknown.first?.id, initial: true) { _, _ in
            website = ""
            variable = model.unknown.first?.variable ?? ""
            if model.unknown.first != nil { DispatchQueue.main.async { asksWebsite = true } }
        }
    }

    // MARK: What it has

    @ViewBuilder private var rows: some View {
        let list = VStack(alignment: .leading, spacing: 0) {
            ForEach(state.keys) { k in
                KeyRow(key: k, onRemove: { Task { await model.remove(k, from: id) } }, onSettings: settings)
            }
        }
        if state.keys.count > 7 { ScrollView { list }.frame(height: 300) } else { list }
    }

    private func settings() {
        model.shown = nil
        onSettings(id)
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(String(format: NSLocalizedString("Every session in %@ uses these. The VM only gets stand-ins.", comment: "keys panel: a workspace's name"), state.name))
                .font(.system(size: pt(11))).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(NSLocalizedString("All Settings…", comment: "keys panel"), action: settings)
                .buttonStyle(.plain).font(.system(size: pt(12), weight: .medium)).foregroundStyle(Color.accentColor)
                .fixedSize()
        }
    }

    // MARK: One click

    @ViewBuilder private var offers: some View {
        let list = model.offers(id)
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(NSLocalizedString("Add in one click", comment: "keys panel")).font(.system(size: pt(11), weight: .semibold)).foregroundStyle(.secondary)
                ForEach(list) { o in
                    Button { Task { await model.take(o, for: id) } } label: {
                        HStack(spacing: 6) {
                            KeyTile(kind: o.kind, size: 18)
                            Text(o.title).font(.system(size: pt(12), weight: .medium)).lineLimit(1)
                            Text(o.workspace.map { String(format: NSLocalizedString("from %@", comment: "keys panel: a workspace's name"), $0) }
                                 ?? NSLocalizedString("from this Mac", comment: "keys panel"))
                                .font(.system(size: pt(11))).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.leading, 6).padding(.trailing, 11).padding(.vertical, 5)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                }
            }
        }
        #if os(macOS)
        if asksThisMac {
            HStack(spacing: 8) {
                Text(NSLocalizedString("Look for keys on this Mac too?", comment: "keys panel")).font(.system(size: pt(12)))
                    .help(NSLocalizedString("Reads your command-line tools’ settings: git, GitHub, Docker, AWS, npm and others. Nothing is added until you click it.", comment: "keys panel"))
                Spacer(minLength: 0)
                Button(NSLocalizedString("No", comment: "keys panel")) { SessionKeysMac.answer(false); asksThisMac = false }
                Button(NSLocalizedString("Look", comment: "keys panel: look for keys on this Mac")) {
                    SessionKeysMac.answer(true)
                    asksThisMac = false
                    Task { await SessionKeysMac.look(model) }
                }
            }
            .controlSize(.small)
        }
        Color.clear.frame(height: 0).task { await SessionKeysMac.look(model) }
        #endif
    }

    // MARK: What just happened

    @ViewBuilder private var notice: some View {
        switch model.notice {
        case nil: EmptyView()
        case .added(let names, let refs):
            line("checkmark.circle.fill", .green, names.isEmpty
                 ? NSLocalizedString("It’s here already.", comment: "keys panel: the pasted key")
                 : String(format: NSLocalizedString("Added %@", comment: "keys panel: names of keys"), names.formatted(.list(type: .and, width: .narrow)))) {
                if !refs.isEmpty {
                    Button(NSLocalizedString("Undo", comment: "keys panel")) { Task { await model.undo(in: id) } }
                }
            }
        case .removed(let name):
            line("checkmark.circle.fill", .green, String(format: NSLocalizedString("Removed %@", comment: "keys panel: a key's name"), name)) {}
        case .exists(let names):
            line("arrow.triangle.2.circlepath", .orange, String(format: NSLocalizedString("Replace %@? This workspace has another one.", comment: "keys panel: names of keys"),
                                                                names.formatted(.list(type: .and, width: .narrow)))) {
                Button(NSLocalizedString("Cancel", comment: "")) { model.dismissNotice() }
                Button(NSLocalizedString("Replace", comment: "keys panel")) { Task { await model.replace(in: id) } }
            }
        case .note(let n): line("info.circle.fill", .secondary, Self.text(n)) {}
        case .failed(let why): line("exclamationmark.triangle.fill", .orange, why) {}
        }
    }

    static func text(_ n: PastedKeys.Note) -> String {
        switch n {
        case .standIn: return NSLocalizedString("That’s one of Bromure’s stand-ins, not the real key.", comment: "keys panel")
        case .agentKey: return NSLocalizedString("An agent’s own key goes in Preferences, under Models.", comment: "keys panel")
        case .privateKey: return NSLocalizedString("Import SSH keys in All Settings.", comment: "keys panel")
        case .awsSecretMissing: return NSLocalizedString("AWS needs both: paste the access key and its secret together.", comment: "keys panel")
        case .twilioHalf: return NSLocalizedString("Twilio needs both: paste the SID and its secret together.", comment: "keys panel")
        case .nothing: return NSLocalizedString("No key found in that.", comment: "keys panel")
        }
    }

    private func line<V: View>(_ symbol: String, _ tint: Color, _ text: String, @ViewBuilder actions: () -> V) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol).font(.system(size: pt(12))).foregroundStyle(tint)
            Text(text).font(.system(size: pt(12))).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            actions().controlSize(.small).disabled(model.busy)
        }
    }

    private var restart: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(NSLocalizedString("Restart the workspace to use the new key", comment: "keys panel"), systemImage: "arrow.clockwise.circle.fill")
                .font(.system(size: pt(12), weight: .medium))
            HStack {
                Spacer()
                Button(NSLocalizedString("Later", comment: "keys panel")) { model.putOff(id) }
                Button(NSLocalizedString("Restart Now", comment: "keys panel")) { model.shown = nil; onRestart(id) }.buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.orange.opacity(0.13)))
    }

    // MARK: One it doesn't know

    private func unknown(_ u: PastedKeys.Unknown) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(u.variable.isEmpty ? NSLocalizedString("Which website is this key for?", comment: "keys panel")
                 : String(format: NSLocalizedString("Which website is %@ for?", comment: "keys panel: a variable's name"), u.variable))
                .font(.system(size: pt(12), weight: .semibold))
            TextField(NSLocalizedString("api.example.com", comment: "keys panel: a website"), text: $website).focused($asksWebsite).onSubmit(save)
            TextField(NSLocalizedString("Variable, like EXAMPLE_API_KEY", comment: "keys panel"), text: $variable).onSubmit(save)
            HStack {
                Text(NSLocalizedString("It’s only ever sent there.", comment: "keys panel: the website named above")).font(.system(size: pt(11))).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if model.unknown.count > 1 { Text(String(format: NSLocalizedString("%d more", comment: "keys panel: keys still to ask about"), model.unknown.count - 1)).font(.system(size: pt(11))).foregroundStyle(.secondary) }
                Button(NSLocalizedString("Skip", comment: "keys panel")) { model.skipUnknown() }
                Button(NSLocalizedString("Add Key", comment: "keys panel"), action: save).buttonStyle(.borderedProminent)
                    .disabled(website.isEmpty || variable.isEmpty || model.busy)
            }
            .controlSize(.small)
        }
        .textFieldStyle(.roundedBorder).font(.system(size: pt(12)))
        .autocorrectionDisabled()
        #if os(iOS)
        .textInputAutocapitalization(.never)
        #endif
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    private func save() {
        guard !website.isEmpty, !variable.isEmpty else { return }
        Task { await model.addUnknown(website: website, variable: variable, to: id) }
    }

    /// A .env or a kubeconfig dropped on the panel.
    private func drop(_ items: [NSItemProvider]) -> Bool {
        guard let item = items.first(where: { $0.canLoadObject(ofClass: URL.self) }) else { return false }
        _ = item.loadObject(ofClass: URL.self) { url, _ in
            guard let url, url.isFileURL,
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= PastedKeys.longest,
                  let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            Task { @MainActor in await model.paste(text, into: id) }
        }
        return true
    }
}

private struct KeyRow: View {
    let key: SessionKeysModel.Key
    let onRemove: () -> Void
    let onSettings: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            KeyTile(kind: key.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(key.title).font(.system(size: pt(13), weight: .medium)).lineLimit(1)
                if !key.hosts.isEmpty, key.hosts != [key.title] {
                    Text(key.hosts.joined(separator: ", ")).font(.system(size: pt(11))).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if key.asks {
                Label(NSLocalizedString("Asks first", comment: "keys panel: you're asked each time the key is used"), systemImage: "shield")
                    .font(.system(size: pt(11))).foregroundStyle(.secondary).fixedSize()
            }
            Menu { actions } label: { Image(systemName: "ellipsis").font(.system(size: pt(12))).foregroundStyle(.secondary) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                #if os(macOS)
                .opacity(hovering ? 1 : 0)
                #endif
                .accessibilityLabel(key.title)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button(NSLocalizedString("Settings…", comment: "keys panel: a key's"), action: onSettings)
        if key.removable { Button(NSLocalizedString("Remove", comment: "keys panel"), role: .destructive, action: onRemove) }
    }
}

/// Takes a paste, and shows nothing of it.
struct KeyPasteField: View {
    let busy: Bool
    let onText: (String) -> Void
    #if os(iOS)
    @State private var typed = ""
    #else
    @State private var empty = true
    #endif

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "key.horizontal").font(.system(size: pt(12))).foregroundStyle(.secondary)
            #if os(macOS)
            ZStack(alignment: .leading) {
                if empty { prompt.allowsHitTesting(false).accessibilityHidden(true) }
                PasteCatcher(empty: $empty, onText: onText).frame(height: 18)
            }
            #else
            SecureField(NSLocalizedString("Paste a key, .env or kubeconfig", comment: "keys panel"), text: $typed)
                .onSubmit { let t = typed; typed = ""; onText(t) }
            #endif
            if busy { ProgressView().controlSize(.small) } else {
                #if os(macOS)
                Text(verbatim: "⌘V").font(.system(size: pt(11))).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                #else
                // The system's own: no "allow paste" question.
                PasteButton(payloadType: String.self) { list in
                    let t = list.joined(separator: "\n")
                    Task { @MainActor in onText(t) }
                }
                .labelStyle(.titleOnly).buttonBorderShape(.capsule)
                #endif
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5))
    }

    private var prompt: some View {
        Text(NSLocalizedString("Paste a key, .env or kubeconfig", comment: "keys panel")).font(.system(size: pt(13))).foregroundStyle(.secondary).lineLimit(1)
    }
}

#if os(macOS)
import AppKit

private struct PasteCatcher: NSViewRepresentable {
    @Binding var empty: Bool
    let onText: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let v = Field()
        v.delegate = context.coordinator
        v.font = .systemFont(ofSize: 13)
        v.drawsBackground = false
        v.isRichText = false
        v.allowsUndo = false
        v.isContinuousSpellCheckingEnabled = false
        v.isAutomaticSpellingCorrectionEnabled = false
        v.isAutomaticTextReplacementEnabled = false
        v.isAutomaticQuoteSubstitutionEnabled = false
        v.isAutomaticDashSubstitutionEnabled = false
        v.isAutomaticDataDetectionEnabled = false
        v.isAutomaticTextCompletionEnabled = false
        v.textContainerInset = .init(width: 0, height: 1)
        v.textContainer?.lineFragmentPadding = 0
        v.textContainer?.widthTracksTextView = false
        v.textContainer?.size = .init(width: 1e6, height: 1e6)
        v.setAccessibilityLabel(NSLocalizedString("Paste a key, .env or kubeconfig", comment: "keys panel"))
        v.unregisterDraggedTypes()   // the panel takes files
        v.onText = onText
        return v
    }
    func updateNSView(_ v: Field, context: Context) { v.onText = onText; context.coordinator.view = self }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var view: PasteCatcher
        init(_ v: PasteCatcher) { view = v }
        func textDidChange(_ n: Notification) { view.empty = (n.object as? NSTextView)?.string.isEmpty ?? true }
        func textView(_ v: NSTextView, doCommandBy s: Selector) -> Bool {
            guard s == #selector(NSResponder.insertNewline(_:)) else {
                // Tab leaves it.
                if s == #selector(NSResponder.insertTab(_:)) { v.window?.selectNextKeyView(nil); return true }
                return false
            }
            let t = v.string
            v.string = ""
            view.empty = true
            if !t.isEmpty { view.onText(t) }
            return true
        }
    }

    final class Field: NSTextView {
        var onText: ((String) -> Void)?
        convenience init() { self.init(frame: .zero) }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self.map { _ = $0.window?.makeFirstResponder($0) } }
        }
        override func paste(_ sender: Any?) {
            let b = NSPasteboard.general
            // A copied .env or kubeconfig file, or its text.
            if let u = (b.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first,
               let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= PastedKeys.longest,
               let t = try? String(contentsOf: u, encoding: .utf8) { onText?(t); return }
            if let t = b.string(forType: .string) { onText?(t) }
        }
        override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
        override func validateUserInterfaceItem(_ i: NSValidatedUserInterfaceItem) -> Bool {
            i.action == #selector(paste(_:)) || super.validateUserInterfaceItem(i)
        }
    }
}
#endif
