import Foundation
import FoundationNetworking
import SandboxEngine

/// The console completes browser login. The daemon owns the resulting
/// session, including policy checks, refresh, file transfers and revocation.
final class SysopsSession: @unchecked Sendable {
    @MainActor private static var multiUser = true
    @MainActor static func configure(multiUser: Bool) { self.multiUser = multiUser }

    private let workspace: UUID
    private let endpoint: URL
    private let pin: String?
    private let lock = NSLock()
    private var closed = false
    private var refused = false
    /// The console's certificate isn't trusted here, or isn't the approved one.
    // partial: from PinnedHTTPS's refusal (UpstreamFailure .untrusted), not a URLSession delegate's
    // @port SysopsTransport.var refused h=be5087084a7b9663 @11a6db9fb
    var certificateRefused: Bool { lock.withLock { refused } }

    init(grant: SysopsGrant) {
        workspace = grant.workspace
        endpoint = grant.endpoint
        pin = grant.fingerprint
    }

    func invalidateAndCancel() { lock.withLock { closed = true } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, url.scheme == "https", let host = url.host,
              host == endpoint.host, url.port == endpoint.port, url.user == nil, url.password == nil,
              let profile = ProfileStore().loadAll().first(where: { $0.id == workspace }),
              !lock.withLock({ closed }) else { throw URLError(.cancelled) }
        let policy = MCPOAuthBroker.EndpointPolicy(multiUser: await Self.multiUser, egress: profile.resolvedEgressPolicy)
        let addresses: [OpenShellPolicy.IPAddress]
        switch await MCPOAuthBroker.endpointAddresses(url, policy) {
        case .refused(let reason): throw SysopsLink.Failure(reason.replacingOccurrences(of: "the token endpoint", with: host))
        case .pinned(let checked): addresses = checked
        case .unchecked:
            addresses = await SecureDir.offPool { MitmProxy.resolve(host, port: url.port ?? 443) }
        }
        for ip in addresses {
            try Task.checkCancellation()
            guard !lock.withLock({ closed }) else { throw URLError(.cancelled) }
            do {
                let (response, data) = try await PinnedHTTPS.send(request, to: ip, leafFingerprint: pin, timeout: 45)
                guard !lock.withLock({ closed }) else { throw URLError(.cancelled) }
                return (data, response)
            } catch is PinnedHTTPS.ConnectFailed {
                continue
            } catch {
                if UpstreamFailure(error) == .untrusted { lock.withLock { refused = true } }
                throw error
            }
        }
        throw URLError(.cannotConnectToHost)
    }
}

extension Daemon {
    @MainActor static func sysopsRequest(_ body: JSONValue, daemon: Daemon) async -> ControlResponse {
        let result = await SysopsWorkspace.handle(body.foundationObject as? [String: Any] ?? [:],
            profile: { id in ProfileStore().loadAll().first { $0.id == id } },
            bind: { bindSysopsFiles($0, daemon: daemon) })
        return ControlResponse(result.0, JSONValue(foundation: result.1) ?? .null)
    }

    @MainActor static func restoreSysops(_ id: UUID, daemon: Daemon) async {
        guard let profile = ProfileStore().loadAll().first(where: { $0.id == id }),
              SysopsWorkspace.eligible(profile) else { return }
        await SysopsLogins.shared.restore(id)
        bindSysopsFiles(id, daemon: daemon)
    }

    @MainActor private static func bindSysopsFiles(_ id: UUID, daemon: Daemon) {
        guard let link = SysopsLink.connections[id] else { return }
        link.guestFiles = { [weak daemon, weak link] op in
            guard let daemon, let link, op["op"] as? String == "remove" || SysopsLink.connections[id] === link else {
                throw SysopsLink.Failure("Sysops disconnected.")
            }
            _ = try await daemon.guestFileOp(profileID: id, op: op, timeout: 60)
        }
    }
}
