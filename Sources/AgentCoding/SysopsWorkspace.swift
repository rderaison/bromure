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

    /// What went wrong between this host and the console, for the client's window.
    static func failure(_ error: Error, _ link: SysopsLink) -> String {
        let host = link.endpoint.host ?? "Sysops"
        if link.certificateRefused(error) {
            return link.certificate == nil
                ? "The server doesn’t trust the certificate of \(host)."
                : "The certificate \(host) shows the server isn’t the one your Mac accepted. Check what is between them."
        }
        switch error {
        case let e as SysopsLink.Failure: return "The server couldn’t open Sysops: \(e.message)"
        case let e as URLError where [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                                      .networkConnectionLost, .notConnectedToInternet].contains(e.code):
            return "The server can’t reach \(host). Your Mac can, so check the server’s own network access."
        default: return "The server couldn’t open Sysops: \(error.localizedDescription)"
        }
    }

    /// Why the server's own login store refused, as it says it.
    static func reason(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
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
            catch { return (500, ["error": "Couldn’t remove the login on the server: \(reason(error))"]) }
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
            var link = SysopsLink(saved: grant, session: session)
            do {
                do { try await link.loadTools() } catch {
                    // The client's own trust store took this certificate during
                    // sign-in (a private CA, a self-signed one it knows), and this
                    // host's doesn't: that very certificate is trusted here too.
                    guard link.certificateRefused(error), grant.fingerprint == nil, let seen = body["seen"] as? String,
                          seen.count == 64, seen.allSatisfy({ $0.isHexDigit }) else { throw error }
                    link.finishHandoff()   // not a disconnect: that would revoke the login
                    link = SysopsLink(saved: grant.pinned(to: seen), session: session)
                    try await link.loadTools()
                }
                guard profile(id).map(eligible) == true, SysopsLink.connections[id] == nil else {
                    link.disconnect()
                    return (409, ["error": "The workspace changed during sign-in. Reopen Connect to Sysops."])
                }
                do {
                    if remember { try logins.remember(link, for: id) }
                    else { try logins.forget(id) }
                } catch {
                    link.disconnect()
                    FileHandle.standardError.write(Data("[sysops] couldn't save the login: \(reason(error))\n".utf8))
                    return (500, ["error": "The server couldn’t save the login: \(reason(error)) You can also turn off “Remember this login on the server”."])
                }
                SysopsLink.connections[id] = link
            } catch {
                link.disconnect()
                if let issue = error as? SysopsLink.AccessIssue {
                    return (403, ["issue": issue.rawValue])
                }
                return (502, ["error": failure(error, link)])
            }
        default: return (400, ["error": "Unknown Sysops action."])
        }
        guard let link = SysopsLink.connections[id] else { return (200, ["connected": false]) }
        bind(id)
        return (200, ["connected": true, "status": SysopsStatus(link).wire])
    }
}
