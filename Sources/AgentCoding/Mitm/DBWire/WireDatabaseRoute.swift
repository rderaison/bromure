import Foundation

/// A Postgres or MySQL server the workspace holds a credential for, as the
/// wire proxy needs it. Carries the *fake* password only: the real one is
/// looked up in the token swapper at connect time, so a 1Password reference
/// resolves (and refreshes) exactly as it does for HTTP credentials.
public struct WireDatabaseRoute: Sendable, Equatable {
    public enum Engine: String, Sendable { case postgres, mysql }

    public var endpointID: UUID
    public var engine: Engine
    public var displayName: String
    /// Lowercased host the server lives on; the proxy dials this name, never
    /// the address the guest connected to.
    public var host: String
    public var port: Int
    public var username: String
    /// Default database, for the connection URL handed to the guest.
    public var database: String
    /// The fake password the guest holds.
    public var fake: String
    public var tls: HTTPDatabaseEndpoint.WireTLS
    public var mode: GuardrailsPolicy.Mode
    public var requireApproval: Bool

    public init(endpointID: UUID, engine: Engine, displayName: String, host: String, port: Int,
                username: String, database: String = "", fake: String,
                tls: HTTPDatabaseEndpoint.WireTLS = .required,
                mode: GuardrailsPolicy.Mode = .off, requireApproval: Bool = false) {
        self.endpointID = endpointID; self.engine = engine; self.displayName = displayName
        self.host = host.lowercased(); self.port = port; self.username = username
        self.database = database; self.fake = fake; self.tls = tls; self.mode = mode
        self.requireApproval = requireApproval
    }

    var label: String { engine == .postgres ? "Postgres" : "MySQL" }

    /// Whether a session signed in under `self` is still signed in under
    /// `other`: the same credential, server, user, password, TLS and
    /// Guardrails. The display name (and the URL's default database) are
    /// labels — renaming a credential doesn't make its open sessions stale.
    func sameSession(as other: WireDatabaseRoute) -> Bool {
        endpointID == other.endpointID && engine == other.engine && host == other.host
            && port == other.port && username == other.username && fake == other.fake
            && tls == other.tls && mode == other.mode && requireApproval == other.requireApproval
    }

    /// The token-map scope of this server's fake: `host:port`
    /// (`[v6]:port` for an IPv6 literal).
    public var scope: String { Self.scope(host: host, port: port) }
    static func scope(host: String, port: Int) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// `postgres://user:<fake>@host:port/db` (or `mysql://…`): what the guest
    /// gets in the credential's URL variable.
    public var connectionURL: String {
        var userInfo = CharacterSet.urlUserAllowed
        userInfo.remove(charactersIn: ":@/?#[]")
        let u = username.addingPercentEncoding(withAllowedCharacters: userInfo) ?? username
        let p = fake.addingPercentEncoding(withAllowedCharacters: userInfo) ?? fake
        let h = host.contains(":") ? "[\(host)]" : host
        let db = database.isEmpty ? "" : "/" + (database.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? database)
        return "\(engine == .postgres ? "postgres" : "mysql")://\(u):\(p)@\(h):\(port)\(db)"
    }

    /// Whether a guest connection to `destIP` is meant for this server: the
    /// configured host is that address, or a name the guest's DNS lookups
    /// (snooped at the switch) or the host's own resolver map to it.
    static func matching(_ routes: [WireDatabaseRoute], destIP: String, destPort: Int,
                         snoopedNames: [String],
                         resolve: (String, Int) -> [String]) -> [WireDatabaseRoute] {
        let names = Set(snoopedNames.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
        let onPort = routes.filter { $0.port == destPort }
        let direct = onPort.filter { r in
            let h = r.host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
            return h == destIP || names.contains(h)
        }
        if !direct.isEmpty { return direct }
        return onPort.filter { resolve($0.host, $0.port).contains(destIP) }
    }
}
