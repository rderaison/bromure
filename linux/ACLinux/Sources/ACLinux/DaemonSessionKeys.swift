import Foundation

/// The keys panel's server half: `GET` and `POST /profiles/{id}/keys`
/// (session-keys.md), the shared SessionKeysHost run on this daemon's own
/// workspaces.
extension Daemon {
    /// `GET` (`body` nil) or `POST /profiles/{id}/keys`.
    ///
    /// `others` are this daemon's other workspaces. On a multi-user server
    /// each user has a daemon of their own (bromure-ac@<user>, its own
    /// profile store), so a member's call never reaches, names or copies
    /// from another user's workspace; there is no workspace shared between
    /// users to view but not edit. The change is saved under ProfileWrites'
    /// lock through the shared persistEditedProfile (the save PUT
    /// /profiles/{id} makes), and applied to a running VM as a live edit:
    /// nothing here starts or wakes one.
    // partial: `running` and the profile its VM booted with are the daemon's live VMs (Live.booted; an adopted VM's is the workspace at adoption)
    // @port ACAppDelegate.sessionKeys(_: String, body: [String:Any]?) h=dba754b0fae4d789 @146b48773
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onProfileKeys h=d8691751859b6048 @146b48773
    func sessionKeys(_ prof: Profile, method: String, body: JSONValue) async -> ControlResponse {
        guard method == "GET" || method == "POST" else { return .error(405, "GET or POST only") }
        let post: [String: Any]? = method == "POST" ? (body.foundationObject as? [String: Any] ?? [:]) : nil
        // The running VMs, by workspace, and what each booted with: read on
        // this actor, for the shared route's synchronous question.
        var up: [UUID: Profile?] = [:]
        for (key, l) in live { if let id = UUID(uuidString: key) { up[id] = l.booted } }
        let running = up
        let r: (status: Int, body: [String: Any]) = await MainActor.run {
            ProfileWrites.locked {
                guard let host = LinuxSessionHost.shared else { return (503, ["ok": false, "error": "unavailable"]) }
                return host.sessionKeysRoute(prof.id.uuidString, body: post, others: host.profiles) { id in
                    (running[id] != nil, running[id] ?? nil)
                }
            }
        }
        return ControlResponse(r.status, JSONValue(foundation: r.body) ?? .object([:]))
    }
}
