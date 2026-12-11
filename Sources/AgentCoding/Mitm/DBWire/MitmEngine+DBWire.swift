import Foundation
import CryptoKit
import SandboxEngine

extension MitmEngine {
    /// The database proxy's view of this engine for one workspace's flow.
    @available(macOS, deprecated: 10.15)
    nonisolated func wireProxyContext(profileID: UUID,
                                      identity: OpenShellPolicy.BinaryIdentity?) -> WireProxyContext {
        let swapper = self.swapper
        let consent = self.consent
        let guardrailsBroker = self.guardrailsBroker
        let certCache = self.certCache
        let traceStore = self.traceStore
        return WireProxyContext(
            profileID: profileID,
            realSecret: { route in
                // The live swap entry: a 1Password reference is resolved (and
                // kept fresh) there; an unresolved one is no password.
                guard let e = swapper.entries(for: profileID).first(where: { $0.fake == route.fake }),
                      !e.isPlaceholder else { return nil }
                return e.real
            },
            approveCredential: { route in
                await consent.consent(profileID: profileID,
                                      credentialID: ConsentCredentialID.httpDatabase(route.endpointID),
                                      credentialDisplayName: route.displayName,
                                      scopeHint: "\(route.host):\(route.port)")
            },
            approveWrite: { route, sql, verdict in
                // The grant covers exactly this statement.
                let digest = SHA256.hash(data: Data(sql.utf8)).map { String(format: "%02x", $0) }.joined()
                let shown = sql.count > 120 ? String(sql.prefix(120)) + "…" : sql
                return await guardrailsBroker.consent(
                    profileID: profileID,
                    scope: "dbwire:\(route.endpointID.uuidString):\(digest)",
                    scopeDisplayName: "\(route.label) \(route.host): \(shown)",
                    operation: sql)
            },
            dialUpstream: { [weak self] route in
                let policy = self?.guardrailsConfig(for: profileID)?.egressPolicy
                let p16 = UInt16(truncatingIfNeeded: route.port)
                // The switch judged the address the guest dialed; the proxy
                // dials the configured name, so the firewall judges that too.
                if let policy, policy.verdict(ip: nil, hostnames: [route.host], proto: .tcp, port: p16,
                                              identity: identity) == .deny {
                    throw WireError.upstream("the firewall denies \(route.host):\(route.port)")
                }
                let addrs: [UpstreamPinning.IPAddress]
                switch UpstreamPinning.pin(policy: policy?.openShell, host: route.host, port: route.port,
                                           identity: identity, enforceBinaries: policy?.enforceBinaries ?? false) {
                case .success(let pinned?): addrs = pinned
                case .success(nil):
                    guard let checked = UpstreamPinning.checkedForDial(host: route.host, port: route.port) else {
                        throw WireError.upstream("\(route.host) resolves to a blocked address")
                    }
                    addrs = checked
                case .failure(let denial):
                    throw WireError.upstream(denial.reason)
                }
                guard !addrs.isEmpty else { throw WireError.upstream("\(route.host) doesn't resolve") }
                return try UpstreamPinning.connect(addrs, port: route.port)
            },
            guestTLSIdentity: { host in try certCache.identity(for: host) },
            pinnedFingerprints: { [weak self] host in
                self?.guardrailsConfig(for: profileID)?.pinnedFingerprints(for: host) ?? []
            },
            recordStatement: { [weak self] route, sql, verdict, refusal in
                guard let trace = self?.sessionTrace(for: profileID), trace.level.recordsActivity else { return }
                let oneLine = sql.split(whereSeparator: \.isNewline).joined(separator: " ")
                let body = trace.level == .all ? Data(sql.utf8) : nil
                let rec = TraceRecord(
                    sessionID: trace.sessionID, profileID: profileID,
                    host: route.host, port: route.port,
                    method: verdict.operation.uppercased(),
                    path: String(oneLine.prefix(500)),
                    statusCode: refusal == nil ? 200 : 403,
                    requestBytes: sql.utf8.count, responseBytes: 0, latencyMs: 0,
                    swaps: [], leaks: [], bodyStored: body != nil, wire: route.engine.rawValue)
                traceStore.record(rec, requestBody: body, responseBody: nil)
            },
            emit: { type, data in
                BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: type, eventData: data)
            },
            register: { [weak self] route, usesDefaultDatabase, cut in
                // The firewall cuts it when a rule denies its server; the
                // route registry when its credential changes or goes.
                let token = EgressConnectionRegistry.shared.register(
                    profileID: profileID, host: route.host, port: route.port, route: "transparent",
                    rule: nil, identity: identity, cut: cut)
                let unregisterRoute = self?.wireRegistry.register(
                    profileID: profileID, route: route, usesDefaultDatabase: usesDefaultDatabase, cut: cut) ?? {}
                return {
                    EgressConnectionRegistry.shared.unregister(token)
                    unregisterRoute()
                }
            })
    }
}
