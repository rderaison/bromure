import Foundation
#if canImport(os)
import os
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto   // swift-crypto: the same API off Apple platforms
#endif

// MARK: - Fat-client shared types (platform-independent)
//
// The portable half of the fat-client transport layer: host records, probe
// results, the keychain-backed client identity, and the observable host store.
// Split out of FatClientRemote.swift so the iOS/iPadOS client (which compiles
// a subset of these sources; see ios/) can share them — everything here is
// Foundation + Security only. The Process-based `RemoteTransport`/`SSHTunnel`
// (system ssh, ssh-keygen, ssh-agent) stay macOS-only in FatClientRemote.swift;
// iOS provides its own `RemoteTransport` with the same static API over an
// in-process NIOSSH client (ios/RemoteTransportMobile.swift).

// MARK: - Fat-client diagnostics

/// Unbuffered stderr logging for the fat-client path (print() is fully buffered
/// when stdout is redirected, so it's unreliable for a GUI process we kill).
enum FatClientLog {
    static let enabled = ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_LOG"] != nil
        || ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_OPEN"] != nil
    /// When set to a path, also append to that file (survives pty/stderr mixing).
    static let filePath = ProcessInfo.processInfo.environment["BROMURE_ATTACH_DEBUG"]
    static func log(_ msg: @autoclosure () -> String) {
        let text = msg()
        FatClientSystemLog.notice(text)
        guard enabled || filePath != nil else { return }
        let line = "[fatclient] \(text)\n"
        if enabled { FileHandle.standardError.write(Data(line.utf8)) }
        if let filePath {
            if !FileManager.default.fileExists(atPath: filePath) {
                FileManager.default.createFile(atPath: filePath, contents: nil)
            }
            if let h = FileHandle(forWritingAtPath: filePath) {
                _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)); try? h.close()
            }
        }
    }
}

/// Unified-logging sink so the fat-client trace is visible on a PHYSICAL
/// device with NO env var — the stderr/file sinks above need an env var that
/// can't be set on a real phone. Read it over USB with:
///   log stream --device --style compact \
///     --predicate 'subsystem == "io.bromure.fatclient"'
/// (or the same predicate in Console.app). Emitted at `.notice` so it shows
/// without a `--level` flag and is persisted to the log store.
/// (Apple platforms. On Linux, stderr, which the server's systemd units
/// keep in the journal: `journalctl -u bromure-ac@<user>`. Not twice when
/// BROMURE_FATCLIENT_LOG already sends it there.)
private enum FatClientSystemLog {
    #if canImport(os)
    private static let logger = Logger(subsystem: "io.bromure.fatclient", category: "trace")
    static func notice(_ text: String) { logger.notice("\(text, privacy: .public)") }
    #else
    // @port-skip linux-only: the journal (stderr) stands in for unified logging
    static func notice(_ text: String) {
        guard !FatClientLog.enabled else { return }
        FileHandle.standardError.write(Data("[fatclient] \(text)\n".utf8))
    }
    #endif
}

// MARK: - Fat-client remote transport types

/// An environment on a Bromure Cloud server (BromureCloud.swift): a hosted
/// bromure-ac reached over https, not SSH.
struct CloudEnvironment: Codable, Equatable, Hashable {
    /// Bromure's own cloud; another server is added by its address.
    static let bromure = "https://cloud.bromure.io"
    /// The server's origin, "https://host" or "https://host:port".
    var base: String
    var env: String

    /// What the server is called: "Bromure Cloud", or the host of another.
    var serverLabel: String { Self.serverLabel(base) }
    static func serverLabel(_ base: String) -> String {
        if base == bromure { return "Bromure Cloud" }
        return base.range(of: "://").map { String(base[$0.upperBound...]) } ?? base
    }

    /// What the environment is called, `envs` being all of its user's in the
    /// server's order: the server's name when it's the only one, else that
    /// with the name a person gave it, or a number in place of one the server
    /// made up. Only shown: `env` is what everything goes by.
    func displayName(among envs: [String]) -> String {
        guard envs.count > 1 else { return serverLabel }
        guard Self.isGenerated(env) else { return "\(serverLabel): \(env)" }
        let n = envs.filter(Self.isGenerated).firstIndex(of: env) ?? 0
        return n == 0 ? serverLabel : "\(serverLabel) \(n + 1)"
    }

    static func isGenerated(_ env: String) -> Bool {
        env.range(of: #"^u[0-9a-f]{16}\z"#, options: .regularExpression) != nil
    }
}

/// A configured remote bromure-ac instance the fat client can mirror.
struct RemoteHost: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String            // display label ("rack mini")
    var address: String         // hostname or IP the SSH server listens on
    var port: Int = 2222
    var user: String            // the macOS account running the remote app
    /// TOFU-pinned SSH host-key fingerprint (`SHA256:…`). Set on first trust;
    /// a mismatch on a later connect is flagged as a possible MITM.
    var pinnedHostKey: String? = nil
    /// Last successful connect — orders the "Recent Servers" list.
    var lastConnected: Date? = nil
    /// When set, this host is reached peer-to-peer through the P2P broker
    /// (docs/plans/remote-p2p.md) rather than by dialing `address:port` directly. The
    /// broker resolves it to a live loopback endpoint; `address`/`port` then
    /// carry that `127.0.0.1:N` for the session. Absent ⇒ the classic direct
    /// dial, unchanged. Optional so existing hosts.json decodes untouched.
    var peerDeviceID: String? = nil
    /// When set, this host is an environment on a Bromure Cloud server:
    /// reached over https, with no address, user, SSH key or host key. Its
    /// token is in the keychain (CloudTokenStore), never here.
    var cloud: CloudEnvironment? = nil

    /// A cloud environment as a host, the same at every sign-in.
    static func cloudHost(_ c: CloudEnvironment, among envs: [String] = []) -> RemoteHost {
        RemoteHost(id: stableID("bromure-cloud-host|\(c.base)|\(c.env)"), name: c.displayName(among: envs),
                   address: "", port: 0, user: "", cloud: c)
    }

    /// A peer's id, the same at every connect: derived from its directory
    /// device id. Peers aren't saved, and a fresh id each connect made a new
    /// host of the same machine -- its Security Timeline rows went to a new
    /// bucket beside the old one (counted twice, a stale machine in the
    /// filter), and its per-host data folder started over (Finding:
    /// "Reconnecting to a peer duplicates its security timeline history").
    static func stablePeerID(_ deviceID: String) -> UUID {
        stableID("bromure-peer-host|\(deviceID)")
    }

    private static func stableID(_ name: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(name.utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50   // a name-based UUID (version 5 layout)
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    var connectLabel: String {
        if let cloud { return "\(cloud.env) on \(cloud.serverLabel)" }
        return peerDeviceID.map { "\(user)@peer:\(String($0.prefix(8)))" } ?? "\(user)@\(address):\(port)"
    }

    /// How the dialer reaches this host.
    enum Kind: Equatable { case direct, peer(String), cloud(CloudEnvironment) }
    var kind: Kind { cloud.map { .cloud($0) } ?? peerDeviceID.map { .peer($0) } ?? .direct }
    var isPeer: Bool { peerDeviceID != nil }
    var isCloud: Bool { cloud != nil }
    /// What the user calls it: its name, or user@address:port for a host
    /// added by address.
    var displayLabel: String { isPeer || isCloud ? name : connectLabel }

    /// A stable known_hosts alias for a peer connection. The loopback endpoint's
    /// port changes per session, so the SSH host-key pin must key on the peer's
    /// device identity, not on `127.0.0.1:<ephemeral>` (`-o HostKeyAlias=`).
    var hostKeyAlias: String? {
        peerDeviceID.map { "bromure-peer-\($0)" }
    }

    /// Charset accepted for an SSH login name. A peer publishes its own
    /// `sshUsername` to the bromure.io directory, so this string is
    /// attacker-influenced: anything outside the whitelist — and especially a
    /// leading `-`, which ssh would parse as another option (e.g.
    /// `-oProxyCommand=…`) — must never reach an ssh argv. `@` is allowed for
    /// `user@realm`-style logins.
    static func isValidSSHUser(_ user: String) -> Bool {
        guard !user.isEmpty, user.utf8.count <= 64, !user.hasPrefix("-") else { return false }
        return user.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" || $0 == "@")
        }
    }

    /// The `user@address` ssh destination argument, or nil when either side is
    /// unsafe to place on an ssh command line (see `isValidSSHUser`; the
    /// address likewise must never begin with `-`). Every ssh invocation must
    /// build its destination through this, never by interpolating `user` /
    /// `address` directly.
    var sshDestination: String? {
        guard cloud == nil, Self.isValidSSHUser(user), !address.isEmpty, !address.hasPrefix("-") else { return nil }
        return "\(user)@\(address)"
    }
}

/// Result of probing a remote with a given credential, classified from ssh's
/// exit + stderr so the connect UI can react (retry password, warn on host-key
/// change, etc.).
enum RemoteProbe: Equatable {
    case ok
    case authFailed          // key/password rejected
    case hostKeyChanged      // pinned host key no longer matches — possible MITM
    case unreachable(String) // refused / timeout / DNS / remote access off
}

/// A scanned remote host key: the `known_hosts` line + its SHA256 fingerprint.
struct HostKeyInfo: Equatable {
    let line: String
    let fingerprint: String
}

/// The fat client's private key at rest: one generic-password item in the
/// data-protection keychain (app-scoped by code signature, no UI — the
/// SecretsVault choice). Both platforms hand it straight to the in-process
/// NIOSSH dialer; macOS stores it as an OpenSSH PEM (decoded by
/// `OpenSSHKeyFormat.ed25519Seed(fromPEM:)`), iOS as a raw base64 seed.
/// (Apple platforms only: the Linux server keeps no client identity.)
#if canImport(Security)
enum FatClientKeyStore {
    private static let service = "io.bromure.agentic-coding.fatclient"
    private static let account = "client-key-ed25519"

    /// The three states a keychain read can honestly be in. Collapsing
    /// "the keychain won't serve it RIGHT NOW" into "it doesn't exist"
    /// was how a long screen lock ended in the enrolled identity being
    /// regenerated over — and a password re-pair on the next connect.
    enum LoadResult {
        case found(String)
        case notFound
        /// The item exists but is unreadable at this moment (device
        /// locked before first unlock, post-wake window, other transient
        /// Security errors). Callers must fail the attempt — NEVER mint a
        /// replacement identity.
        case unavailable(OSStatus)
    }

    static func load() -> LoadResult {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain: true,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let dict = out as? [CFString: Any],
                  let data = dict[kSecValueData] as? Data,
                  let pem = String(data: data, encoding: .utf8) else {
                return .unavailable(status)
            }
            // Migrate items stored with the original WhenUnlocked class:
            // the fat client opens SSH channels while the screen is locked
            // (background mirroring), so the key must be readable after
            // first unlock. Re-store is safe — we hold the pem.
            if let acc = dict[kSecAttrAccessible] as? String,
               acc == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String) {
                store(pem)
            }
            return .found(pem)
        case errSecItemNotFound:
            return .notFound
        default:
            return .unavailable(status)
        }
    }

    @discardableResult
    static func store(_ pem: String) -> Bool {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: true,
        ] as CFDictionary)
        let attrs: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: Data(pem.utf8),
            // After-first-unlock, not when-unlocked: still device-bound and
            // encrypted at rest until the first unlock after boot, but
            // readable while the screen is locked — new terminals must be
            // able to open SSH channels on a locked Mac.
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecUseDataProtectionKeychain: true,
        ]
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }
}
#endif

// The Bromure Agent Host dials servers but keeps no host list; the Linux
// server dials none.
#if !AGENT_HOST && !BROMURE_LINUX
/// UI-facing, observable store of configured remote hosts. Delegates all path /
/// transport work to `RemoteTransport`.
@MainActor
@Observable
final class RemoteHostStore {
    static let shared = RemoteHostStore()

    private(set) var hosts: [RemoteHost] = []

    init() { hosts = RemoteTransport.loadHosts() }

    func reload() { hosts = RemoteTransport.loadHosts() }

    @discardableResult
    func upsert(_ host: RemoteHost) -> RemoteHost {
        if let i = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[i] = host
        } else {
            hosts.append(host)
        }
        RemoteTransport.saveHosts(hosts)
        return host
    }

    /// Forget = UNPAIR: best-effort revoke this client's key on the server
    /// (over the still-authenticated tunnel), then drop the record.
    /// Without the revoke, a "removed" server kept trusting this client
    /// forever. The key itself stays — other pairings share it.
    func remove(_ id: UUID) {
        if let host = hosts.first(where: { $0.id == id }), !host.isCloud,
           let fp = RemoteTransport.clientKeyFingerprint() {
            DispatchQueue.global(qos: .utility).async {
                _ = try? RemoteTransport.client(for: host).request(
                    "DELETE", "/remote/keys/\(ControlClient.encodeSegment(fp))")
            }
        }
        hosts.removeAll { $0.id == id }
        RemoteTransport.saveHosts(hosts)
    }

    func host(_ id: UUID) -> RemoteHost? { hosts.first { $0.id == id } }

    @discardableResult
    func ensureClientKey() -> String? { RemoteTransport.ensureClientKey() }

    func client(for host: RemoteHost) -> ControlClient { RemoteTransport.client(for: host) }
}
#endif

// MARK: - Guest file names

/// Names the guest reports for its files are untrusted: a crafted listing
/// entry must not be able to walk out of the directory it was listed in
/// when a client turns it into a path (a download under the local cache,
/// a follow-up guest op). One check for every file browser, both platforms.
enum GuestFileNames {
    /// A single path component: not a traversal shape, no separators, no NUL.
    nonisolated static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }
}
