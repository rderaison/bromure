import Foundation
import SwiftUI

// MARK: - The connect window's cloud servers

/// Bromure Cloud, and the servers added by address. What is shown is what
/// was last known: asking a server who is signed in also makes it ready its
/// machines, so that waits for the user.
@MainActor
@Observable
final class CloudServers {
    static let shared = CloudServers(file: RemoteTransport.dir.appendingPathComponent("clouds.json"))

    enum Status: Equatable {
        case signedOut(error: String?)
        /// Signed out, and why, where nothing went wrong: it isn't open to
        /// this account, or its page was closed.
        case refused(String)
        case signingIn
        case checking
        case signedIn
    }
    struct Server: Identifiable, Equatable {
        var base: String
        var status: Status
        var who = ""
        var envs: [String] = []
        var quota: CloudQuota?
        var id: String { base }
        var label: String { CloudEnvironment.serverLabel(base) }
        var isBuiltIn: Bool { base == CloudEnvironment.bromure }
    }

    private(set) var servers: [Server] = []
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var signIns: [String: CloudSignIn] = [:]

    init(file: URL) {
        self.file = file
        reload()
    }

    /// The servers, with what the keychain holds of each now.
    func reload() {
        let added = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
        var seen = Set<String>()
        servers = ([CloudEnvironment.bromure] + added)
            .filter { (try? BromureCloud.origin($0)) == $0 && seen.insert($0).inserted }
            .map { base in
                let old = servers.first { $0.base == base }
                if let old, old.status == .signingIn || old.status == .checking { return old }
                guard let kept = CloudTokenStore.load(base), !kept.isOver() else {
                    return Server(base: base, status: .signedOut(error: nil))
                }
                rename(base, kept.envs)
                return Server(base: base, status: .signedIn, who: kept.who, envs: kept.envs, quota: old?.quota)
            }
    }

    /// The saved hosts called as the environments now are.
    private func rename(_ base: String, _ envs: [String]) {
        for h in RemoteHostStore.shared.hosts {
            guard let c = h.cloud, c.base == base, envs.contains(c.env), h.name != c.displayName(among: envs) else { continue }
            var h = h
            h.name = c.displayName(among: envs)
            RemoteHostStore.shared.upsert(h)
        }
    }

    private func persist() {
        RemoteTransport.ensureDirs()
        try? JSONEncoder().encode(servers.map(\.base).filter { $0 != CloudEnvironment.bromure }).write(to: file, options: .atomic)
    }

    private func change(_ base: String, _ f: (inout Server) -> Void) {
        if let i = servers.firstIndex(where: { $0.base == base }) { f(&servers[i]) }
    }

    /// Adds a server by its address, or finds it: its origin.
    func add(_ typed: String) throws -> String {
        let base = try BromureCloud.origin(typed)
        if !servers.contains(where: { $0.base == base }) {
            servers.append(Server(base: base, status: .signedOut(error: nil)))
            persist()
        }
        return base
    }

    func remove(_ base: String) async {
        guard base != CloudEnvironment.bromure else { return }
        await signOut(base)
        servers.removeAll { $0.base == base }
        persist()
    }

    func signIn(_ base: String) async {
        let s = CloudSignIn()
        signIns[base]?.cancel()
        signIns[base] = s
        change(base) { $0.status = .signingIn }
        do {
            let me = try await s.run(base)
            guard signIns[base] === s else { return }
            took(base, me)
        } catch {
            guard signIns[base] === s else { return }
            let status: Status
            if error is CancellationError {
                // Closed there, not cancelled here: maybe on a page that said
                // the account isn't let in, which bromure.io may keep to itself.
                status = base == CloudEnvironment.bromure && !s.cancelledHere
                    ? .refused(String(format: NSLocalizedString("Not signed in to %@. It may not be open to your account yet.", comment: "cloud: server"),
                                      CloudEnvironment.serverLabel(base)))
                    : .signedOut(error: nil)
            } else if (error as? CloudError)?.code == "refused" {
                status = .refused(error.localizedDescription)
            } else {
                status = .signedOut(error: error.localizedDescription)
            }
            change(base) { $0 = Server(base: base, status: status) }
        }
        signIns[base] = nil
    }

    func cancelSignIn(_ base: String) { signIns[base]?.cancel() }

    /// Asks the server for the environments again.
    func check(_ base: String) async {
        change(base) { $0.status = .checking }
        do { took(base, try await BromureCloud.me(base)) } catch {
            let out = (error as? CloudError)?.code == "signed_out"
            change(base) {
                if out { $0 = Server(base: base, status: .signedOut(error: nil)) } else { $0.status = .signedIn }
            }
        }
    }

    private func took(_ base: String, _ me: BromureCloud.Me) {
        CloudTokenStore.note(me, for: base)
        change(base) { $0 = Server(base: base, status: .signedIn, who: me.who, envs: me.envs, quota: me.quota) }
        // Hosts of environments that are gone, or another person's.
        for h in RemoteHostStore.shared.hosts where h.cloud?.base == base && !me.envs.contains(h.cloud!.env) {
            RemoteHostStore.shared.remove(h.id)
        }
        rename(base, me.envs)
    }

    func signOut(_ base: String) async {
        signIns[base]?.cancel()
        for h in RemoteHostStore.shared.hosts where h.cloud?.base == base {
            CloudDialer.shared.closeHost(h.id)
            CloudLink.shared(for: h.id).set { $0.trouble = .signedOut }
            RemoteHostStore.shared.remove(h.id)
        }
        change(base) { $0 = Server(base: base, status: .signedOut(error: nil)) }
        await BromureCloud.signOut(base)
    }

    /// An environment as a host, kept with the others: a terminal's process
    /// finds it there by its id.
    static func open(_ e: CloudEnvironment) -> RemoteHost {
        var h = RemoteHost.cloudHost(e, among: CloudTokenStore.load(e.base)?.envs ?? [])
        h.lastConnected = Date()
        return RemoteHostStore.shared.upsert(h)
    }

    #if DEBUG
    func show(_ s: [Server]) { servers = s }
    #endif
}

/// A server's section in the list.
struct CloudServerSection: View {
    let server: CloudServers.Server
    var servers = CloudServers.shared
    @Binding var selection: String?
    var open: (CloudEnvironment) -> Void

    var body: some View {
        Section {
            switch server.status {
            case .signedOut(let error):
                row(error == nil ? "icloud" : "exclamationmark.icloud",
                    NSLocalizedString("Sign in to see your environments", comment: "cloud"), error, isError: true) {
                    Button("Sign In…") { Task { await servers.signIn(server.base) } }
                }
            case .refused(let why):
                row("icloud.slash", why, nil) {
                    Button("Sign In…") { Task { await servers.signIn(server.base) } }
                }
            case .signingIn:
                busy(NSLocalizedString("Finish signing in in your browser…", comment: "cloud")) {
                    Button("Cancel") { servers.cancelSignIn(server.base) }
                }
            case .checking:
                busy(NSLocalizedString("Checking…", comment: "cloud")) { EmptyView() }
            case .signedIn where server.envs.isEmpty:
                let t = none
                row("icloud", t.title, t.detail) {
                    if let u = server.quota?.manageURL, server.quota?.stage != "blocked" {
                        Button("Manage Plan…") { NSWorkspace.shared.open(u) }
                    }
                    Button("Check Again") { Task { await servers.check(server.base) } }
                }
            case .signedIn:
                ForEach(server.envs, id: \.self) { env in
                    let e = CloudEnvironment(base: server.base, env: env)
                    row("icloud", e.displayName(among: server.envs), server.who.isEmpty ? server.label : server.who) { EmptyView() }
                        .contentShape(Rectangle())
                        .simultaneousGesture(TapGesture(count: 2).onEnded { open(e) })
                        .simultaneousGesture(TapGesture().onEnded { selection = Self.tag(e) })
                        .contextMenu {
                            Button("Connect") { open(e) }
                            Button("Check Again") { Task { await servers.check(server.base) } }
                        }
                        .tag(Self.tag(e))
                }
            }
        } header: {
            HStack {
                Text(server.who.isEmpty || !server.envs.isEmpty ? server.label : "\(server.label) · \(server.who)")
                Spacer()
                if server.status == .signedIn {
                    Button("Sign Out") { Task { await servers.signOut(server.base) } }.buttonStyle(.link)
                }
            }
            .contextMenu {
                if !server.isBuiltIn {
                    Button("Remove", role: .destructive) { Task { await servers.remove(server.base) } }
                }
            }
        }
    }

    static func tag(_ e: CloudEnvironment) -> String { "cloud:" + RemoteHost.cloudHost(e).id.uuidString }

    /// Why someone signed in has no environment. Payment only where there is
    /// some.
    private var none: (title: String, detail: String) {
        let q = server.quota
        if q?.stage == "blocked" { return CloudAnswer.refused(code: "blocked", message: "", quota: q).text }
        if q?.billing == true, let s = q?.stage, s != "active", s != "grace" {
            return CloudAnswer.refused(code: "unpaid", message: "", quota: q).text
        }
        return (NSLocalizedString("No environment yet", comment: "cloud"),
                NSLocalizedString("It may take a moment to be created.", comment: "cloud"))
    }

    private func row(_ symbol: String, _ title: String, _ detail: String?, isError: Bool = false,
                     @ViewBuilder buttons: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout)
                if let detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            buttons().controlSize(.small)
        }
        .padding(.vertical, 3)
    }

    private func busy(_ text: String, @ViewBuilder buttons: () -> some View) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).frame(width: 20)
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer()
            buttons().controlSize(.small)
        }
        .padding(.vertical, 3)
    }
}

/// "Other Server…": one's own, by its address.
struct CloudServerForm: View {
    var onBack: () -> Void
    var onAdded: (String) -> Void
    @State private var address = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("A server that hosts Bromure environments for you, like your company's. Its address starts with https://.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Address").font(.caption).foregroundStyle(.secondary)
            TextField("https://bromure.example.com", text: $address).textFieldStyle(.roundedBorder).onSubmit(add)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Button("Back", action: onBack).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Add and Sign In…", action: add).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func add() {
        do { onAdded(try CloudServers.shared.add(address)) } catch { self.error = error.localizedDescription }
    }
}
