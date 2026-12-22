import Foundation
#if os(Linux)
protocol SysopsLoginStore: AnyObject {}
#else
import Security
import Combine
typealias SysopsLoginStore = ObservableObject
#endif

/// No profiles, backups or VM shares contain this value. Keep the endpoint,
/// certificate pin and rotating credentials together as one local Keychain item.
struct SysopsGrant: Codable {
    let workspace: UUID
    let endpoint: URL
    let fingerprint: String?
    let state: MCPOAuthState

    func pinned(to fingerprint: String) -> Self {
        SysopsGrant(workspace: workspace, endpoint: endpoint, fingerprint: fingerprint, state: state)
    }

    @MainActor func checked(for id: UUID) throws -> Self {
        let base = endpoint.deletingLastPathComponent()
        guard workspace == id, try SysopsLink.endpoint(for: base.absoluteString) == endpoint,
              state.tokenEndpoint == base.appendingPathComponent("oauth/token").absoluteString,
              !state.accessToken.isEmpty else { throw SysopsLink.Failure("Invalid saved Sysops login.") }
        return self
    }
}

struct SysopsVault {
    var read: (UUID) throws -> Data?
    var write: (UUID, Data?) throws -> Void

    #if os(Linux)
    private static let service = "io.bromure.agentic-coding.sysops.v1"
    static let local = SysopsVault(read: { id in
        try VaultItems.get(service: service, account: id.uuidString)
    }, write: { id, data in
        if let data {
            try VaultItems.set(data, service: service, account: id.uuidString)
        } else {
            VaultItems.delete(service: service, account: id.uuidString)
            guard try VaultItems.get(service: service, account: id.uuidString) == nil else {
                throw SysopsLink.Failure("Couldn’t remove the saved Sysops login.")
            }
        }
    })
    #else
    private static func key(_ id: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecUseDataProtectionKeychain: true,
         kSecAttrService: "io.bromure.agentic-coding.sysops.v1", kSecAttrAccount: id.uuidString]
    }
    /// After the first unlock since startup, as Bromure's other secrets: a
    /// server's screen is locked most of the time, and "when unlocked" refused
    /// every save there (errSecInteractionNotAllowed).
    static let access = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    static func check(_ code: OSStatus) throws {
        guard code != errSecSuccess else { return }
        throw SysopsLink.Failure(code == errSecInteractionNotAllowed
            ? "Keychain is locked on this Mac (\(code)). Unlock it once, then try again."
            : "Keychain refused the Sysops login (\(code)).")
    }
    static let local = SysopsVault(read: { id in
        var query = key(id)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        try check(result)
        // One saved "when unlocked" by an earlier version: readable with the
        // screen locked from now on.
        _ = SecItemUpdate(key(id) as CFDictionary, [kSecAttrAccessible: access] as CFDictionary)
        return item as? Data
    }, write: { id, data in
        var query = key(id)
        guard let data else {
            let result = SecItemDelete(query as CFDictionary)
            if result != errSecItemNotFound { try check(result) }
            return
        }
        let fields: [CFString: Any] = [kSecValueData: data, kSecAttrAccessible: access]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        // An earlier version's item can't be changed with the screen locked,
        // only replaced; what it holds is out of date by now.
        if status == errSecInteractionNotAllowed, SecItemDelete(query as CFDictionary) == errSecSuccess {
            status = errSecItemNotFound
        }
        if status == errSecItemNotFound {
            query.merge(fields) { _, new in new }
            try check(SecItemAdd(query as CFDictionary, nil))
        } else { try check(status) }
    })
    #endif
}

@MainActor
final class SysopsLogins: SysopsLoginStore {
    static let shared = SysopsLogins()
    private let vault: SysopsVault
    #if !os(Linux)
    @Published
    #endif
    private(set) var failures: [UUID: String] = [:]
    #if !os(Linux)
    @Published
    #endif
    private(set) var restoring: [UUID: Task<Void, Never>] = [:]
    private var pending: [UUID: SysopsLink] = [:]
    init(vault: SysopsVault = .local) { self.vault = vault }

    func remember(_ link: SysopsLink, for id: UUID) throws {
        let grant = try link.grant(for: id).checked(for: id)
        try vault.write(id, JSONEncoder().encode(grant))
        observe(link, id)
        failures[id] = nil
    }

    private func observe(_ link: SysopsLink, _ id: UUID) {
        link.saveRotation = { [weak self, weak link] in
            guard let self, let link else { return }
            do { try self.vault.write(id, JSONEncoder().encode(link.grant(for: id))) }
            catch { self.failures[id] = "Couldn’t save the renewed login. Reconnect before quitting." }
        }
    }

    func forget(_ id: UUID) throws {
        try vault.write(id, nil)
        restoring[id]?.cancel()
        pending.removeValue(forKey: id)?.disconnect()
        SysopsLink.connections.removeValue(forKey: id)?.disconnect()
        failures[id] = nil
    }

    func restore(_ id: UUID, session: SysopsSession? = nil) async {
        if SysopsLink.connections[id] != nil { return }
        if let task = restoring[id] { return await task.value }
        let task = Task { @MainActor in
            defer { restoring[id] = nil; pending[id] = nil }
            do {
                guard !Task.isCancelled else { return }
                let saved: Data?
                do { saved = try vault.read(id) } catch {
                    // The login itself may be fine: say what kept it from being read.
                    failures[id] = "Couldn’t read the saved Sysops login: " + SysopsWorkspace.reason(error)
                    return
                }
                guard let bytes = saved else { return }
                let grant = try JSONDecoder().decode(SysopsGrant.self, from: bytes).checked(for: id)
                let link = SysopsLink(saved: grant, session: session)
                pending[id] = link
                failures[id] = nil
                observe(link, id)
                try await link.loadTools()
                guard !Task.isCancelled, SysopsLink.connections[id] == nil else { return }
                SysopsLink.connections[id] = link
            } catch {
                guard !Task.isCancelled else { return }
                failures[id] = "Couldn’t restore Sysops. Retry or forget this login and sign in again."
            }
        }
        restoring[id] = task
        await task.value
    }
}
