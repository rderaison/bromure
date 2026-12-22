import SwiftUI

/// Where a remote editor finds its server's folders.
struct HostFolderSource: Sendable {
    var hostName: String
    var list: @Sendable (String?) async throws -> HostFolderListing

    static func remote(_ host: RemoteHost) -> HostFolderSource {
        HostFolderSource(hostName: host.name) { folder in
            try await Task.detached(priority: .userInitiated) {
                let r: ControlClient.Response
                do { r = try RemoteTransport.client(for: host).request("GET", HostFolders.requestPath(folder)) }
                catch { throw HostFolderError.noAnswer }
                guard r.status == 200, let listing = HostFolderListing(r.json) else {
                    throw HostFolderError(status: r.status, body: r.json)
                }
                return listing
            }.value
        }
    }
}

/// "Add folder…" in a remote editor: the server's folders, one level at a
/// time, or a path typed in the field.
struct HostFolderPicker: View {
    let source: HostFolderSource
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var listing: HostFolderListing?
    @State private var error: HostFolderError?
    @State private var typed = ""
    @State private var selection: String?
    @State private var showHidden = false
    @State private var loading = false
    /// Counts the folders asked for: a slow answer never replaces a newer one.
    @State private var turn = 0

    init(source: HostFolderSource, listing: HostFolderListing? = nil, onPick: @escaping (String) -> Void) {
        self.source = source
        self.onPick = onPick
        _listing = State(initialValue: listing)
        _typed = State(initialValue: listing?.path ?? "")
    }

    private var rows: [HostFolderListing.Folder] {
        (listing?.folders ?? []).filter { showHidden || !$0.isHidden }
    }

    /// What Add adds: the folder selected, else the open one. A server too
    /// old to list its folders takes the path as typed.
    private var chosen: String? {
        if error == .unsupported {
            let path = typed.trimmingCharacters(in: .whitespaces)
            return path.hasPrefix("/") ? path : nil
        }
        guard !loading, error == nil, let listing else { return nil }
        return selection ?? listing.path
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(format: NSLocalizedString("Choose a folder on %@", comment: "server folder picker: title"), source.hostName))
                .font(.headline)
            HStack(spacing: 6) {
                Button { if let p = listing?.parent { open(p) } } label: { Image(systemName: "chevron.up") }
                    .disabled(listing?.parent == nil)
                    .help(NSLocalizedString("Enclosing folder", comment: "server folder picker"))
                    .accessibilityLabel(NSLocalizedString("Enclosing folder", comment: "server folder picker"))
                Button { open(nil) } label: { Image(systemName: "house") }
                    .help(NSLocalizedString("Home folder", comment: "server folder picker"))
                    .accessibilityLabel(NSLocalizedString("Home folder", comment: "server folder picker"))
                TextField(NSLocalizedString("Folder path", comment: "server folder picker"), text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if !os(macOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { open(typed.trimmingCharacters(in: .whitespaces)) }
            }
            list
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.platformTextBackground, in: RoundedRectangle(cornerRadius: 6))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            if listing?.truncated == true, error == nil {
                Text(String(format: NSLocalizedString("Only the first %d folders are shown. Type a path to open another.", comment: "server folder picker"),
                            listing?.folders.count ?? 0))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle(NSLocalizedString("Show hidden folders", comment: "server folder picker"), isOn: $showHidden)
                .font(.callout)
            HStack {
                if let chosen {
                    Text(chosen).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button(NSLocalizedString("Cancel", comment: ""), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(NSLocalizedString("Add", comment: "")) {
                    if let chosen { onPick(chosen); dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen == nil)
            }
        }
        .padding(16)
        #if os(macOS)
        .frame(width: 520, height: 460)
        #endif
        .task { if listing == nil { open(nil) } }
        .onChange(of: showHidden) { _ in
            if let s = selection, !rows.contains(where: { $0.path == s }) { selection = nil }
        }
    }

    @ViewBuilder
    private var list: some View {
        if let error {
            VStack(spacing: 10) {
                Text(message(error)).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if error != .unsupported {
                    Button(NSLocalizedString("Retry", comment: "")) { open(typed) }
                }
            }
            .padding()
        } else if loading || listing == nil {
            ProgressView().controlSize(.small)
        } else if rows.isEmpty {
            Text(NSLocalizedString("No folders here.", comment: "server folder picker")).foregroundStyle(.secondary)
        } else {
            List(rows, selection: $selection) { f in
                Label(f.name, systemImage: "folder").lineLimit(1).foregroundStyle(f.isHidden ? .secondary : .primary)
            }
            // A double-click opens on the Mac, a tap on iOS.
            .contextMenu(forSelectionType: String.self, menu: { _ in }, primaryAction: { ids in
                if let p = ids.first { open(p) }
            })
        }
    }

    private func open(_ folder: String?) {
        turn += 1
        let mine = turn
        loading = true
        error = nil
        selection = nil
        if let folder { typed = folder }
        Task { @MainActor in
            do {
                let l = try await source.list(folder?.isEmpty == true ? nil : folder)
                guard mine == turn else { return }
                listing = l
                typed = l.path
            } catch {
                guard mine == turn else { return }
                self.error = error as? HostFolderError ?? .other(error.localizedDescription)
            }
            loading = false
        }
    }

    private func message(_ e: HostFolderError) -> String {
        func with(_ key: String) -> String { String(format: key, source.hostName) }
        switch e {
        case .unsupported:
            return with(NSLocalizedString("The Bromure on %@ can’t list its folders yet. Update it, or type the folder’s full path above.", comment: "server folder picker"))
        case .outside:
            return with(NSLocalizedString("%@ only shows folders inside its home folder.", comment: "server folder picker"))
        case .missing:
            return with(NSLocalizedString("There’s no such folder on %@.", comment: "server folder picker"))
        case .unreadable:
            return with(NSLocalizedString("Bromure isn’t allowed to read this folder on %@.", comment: "server folder picker"))
        case .noAnswer:
            return with(NSLocalizedString("%@ didn’t answer. If it’s a Mac, it may be asking on its screen to allow access to this folder.", comment: "server folder picker"))
        case .other(let text):
            return text
        }
    }
}
