import Foundation

/// The database servers each workspace brokers, and the sessions open
/// under them.
///
/// A session signs in under one route — its Guardrails mode, approval,
/// server, user, password and TLS — and keeps it: a Read-only session is
/// read-only on the server, and its inspector judges statements by that
/// route. So when a profile edit changes or removes the credential, the
/// sessions opened under the old one are cut, and the client signs in again
/// under the current one.
final class WireSessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [UUID: [WireDatabaseRoute]] = [:]
    private var sessions: [UUID: [UInt64: (route: WireDatabaseRoute, cut: @Sendable () -> Void)]] = [:]
    private var nextToken: UInt64 = 0

    func routes(for profileID: UUID) -> [WireDatabaseRoute] {
        lock.lock(); defer { lock.unlock() }
        return routes[profileID] ?? []
    }

    /// Replace the workspace's routes; cut every open session whose route
    /// isn't among them any more — its credential removed, or changed in
    /// anything the session depends on (`WireDatabaseRoute.sameSession`; a
    /// rename isn't).
    func setRoutes(_ new: [WireDatabaseRoute], for profileID: UUID) {
        lock.lock()
        routes[profileID] = new.isEmpty ? nil : new
        var stale: [@Sendable () -> Void] = []
        for (token, s) in sessions[profileID] ?? [:] where !new.contains(where: { $0.sameSession(as: s.route) }) {
            stale.append(s.cut)
            sessions[profileID]?[token] = nil
        }
        if sessions[profileID]?.isEmpty == true { sessions[profileID] = nil }
        lock.unlock()
        for cut in stale { cut() }
    }

    /// Track a session signed in under `route`. A route that is no longer
    /// current (an edit landed while it signed in) is cut at once. Returns
    /// the unregister call.
    func register(profileID: UUID, route: WireDatabaseRoute,
                  cut: @escaping @Sendable () -> Void) -> () -> Void {
        lock.lock()
        guard (routes[profileID] ?? []).contains(where: { $0.sameSession(as: route) }) else {
            lock.unlock()
            cut()
            return {}
        }
        nextToken += 1
        let token = nextToken
        sessions[profileID, default: [:]][token] = (route, cut)
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.sessions[profileID]?[token] = nil
            if self.sessions[profileID]?.isEmpty == true { self.sessions[profileID] = nil }
            self.lock.unlock()
        }
    }

    /// Open sessions of a workspace (tests).
    func openSessions(for profileID: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return sessions[profileID]?.count ?? 0
    }
}
