import Foundation

/// Only this presentation data travels back to the client. In particular a
/// status check never exports a saved credential, token endpoint or pin.
struct SysopsStatus {
    let endpoint: URL
    let pinned: Bool
    let remembered: Bool
    let groups: [String]
    let families: [String]

    @MainActor init(_ link: SysopsLink) {
        endpoint = link.endpoint
        pinned = link.certificate != nil
        remembered = link.saveRotation != nil
        groups = link.groups.map(\.name)
        families = link.dataFamilies
    }

    var wire: [String: Any] {
        ["endpoint": endpoint.absoluteString, "pinned": pinned, "remembered": remembered,
         "groups": groups, "families": families]
    }

    init?(wire: [String: Any]) {
        guard let raw = wire["endpoint"] as? String, let endpoint = URL(string: raw),
              let pinned = wire["pinned"] as? Bool, let remembered = wire["remembered"] as? Bool,
              let groups = wire["groups"] as? [String], let families = wire["families"] as? [String] else { return nil }
        self.endpoint = endpoint
        self.pinned = pinned
        self.remembered = remembered
        self.groups = groups
        self.families = families
    }
}

/// Owner control socket only. OAuth runs in the initiating GUI. The remote
/// host checks the grant against its own VM and opens its own MCP session.
@MainActor
enum SysopsWorkspace {
    static func eligible(_ profile: Profile) -> Bool {
        !profile.mcpServers.contains { $0.enabled && $0.name == "infrastructure" }
    }

    private static var installing = Set<UUID>()

    static func handle(_ body: [String: Any], profile: (UUID) -> Profile?,
                       bind: (UUID) -> Void, logins store: SysopsLogins? = nil,
                       session: SysopsSession? = nil) async -> (Int, [String: Any]) {
        let logins = store ?? .shared
        guard let key = body["workspace"] as? String, let id = UUID(uuidString: key),
              let action = body["action"] as? String, let target = profile(id) else {
            return (404, ["workspace": "missing", "error": "This workspace is no longer available on the server."])
        }
        guard !installing.contains(id) else { return (409, ["error": "A connection is already in progress."]) }
        if action == "forget" {
            do { try logins.forget(id); return (200, ["connected": false]) }
            catch { return (500, ["error": "Couldn’t remove the login on the server."]) }
        }
        guard eligible(target) else { return (409, ["error": "This workspace replaces the built-in Infrastructure MCP server."]) }
        switch action {
        case "status":
            await logins.restore(id, session: session)
            if let problem = logins.failures[id] { return (200, ["connected": false, "problem": problem]) }
        case "connect":
            guard let raw = body["grant"] as? String, raw.count <= 131072, let data = Data(base64Encoded: raw),
                  let grant = try? JSONDecoder().decode(SysopsGrant.self, from: data).checked(for: id),
                  let remember = body["remember"] as? Bool else {
                return (400, ["error": "The login doesn’t match the selected workspace."])
            }
            guard SysopsLink.connections[id] == nil, logins.restoring[id] == nil else {
                return (409, ["error": "Check the existing Sysops connection before signing in again."])
            }
            installing.insert(id)
            defer { installing.remove(id) }
            let link = SysopsLink(saved: grant, session: session)
            do {
                try await link.loadTools()
                guard profile(id).map(eligible) == true, SysopsLink.connections[id] == nil else {
                    link.disconnect()
                    return (409, ["error": "The workspace changed during sign-in. Reopen Connect to Sysops."])
                }
                if remember { try logins.remember(link, for: id) }
                else { try logins.forget(id) }
                SysopsLink.connections[id] = link
            } catch {
                link.disconnect()
                if let issue = error as? SysopsLink.AccessIssue {
                    return (403, ["issue": issue.rawValue])
                }
                return (502, ["error": "The remote server couldn’t open Sysops. Check its network access, certificate and login store."])
            }
        default: return (400, ["error": "Unknown Sysops action."])
        }
        guard let link = SysopsLink.connections[id] else { return (200, ["connected": false]) }
        bind(id)
        return (200, ["connected": true, "status": SysopsStatus(link).wire])
    }
}
