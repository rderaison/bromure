#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto   // swift-crypto: the same SHA256 API off Apple platforms
#endif
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
#if canImport(OpenDirectory)
import OpenDirectory
#endif
// The agent host (Sources/AgentHost) compiles this file too, with small
// stand-ins for SandboxEngine / ProfileStore / SupplyChainLog.
#if !AGENT_HOST
import SandboxEngine
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// libc by name, for calls made inside types that have same-named methods
/// (close, read, write…): `Darwin.close` on macOS/iOS, `Glibc.close` on Linux.
enum LibC {
    #if canImport(Darwin)
    @discardableResult static func close(_ fd: Int32) -> Int32 { Darwin.close(fd) }
    @discardableResult static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ n: Int) -> Int { Darwin.read(fd, buf, n) }
    @discardableResult static func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ n: Int) -> Int { Darwin.write(fd, buf, n) }
    @discardableResult static func shutdown(_ fd: Int32, _ how: Int32) -> Int32 { Darwin.shutdown(fd, how) }
    static func connect(_ fd: Int32, _ a: UnsafePointer<sockaddr>?, _ l: socklen_t) -> Int32 { Darwin.connect(fd, a, l) }
    static let sockStream = SOCK_STREAM
    static func socket(_ d: Int32, _ t: Int32, _ p: Int32) -> Int32 { Darwin.socket(d, t, p) }
    @discardableResult static func fsync(_ fd: Int32) -> Int32 { Darwin.fsync(fd) }
    #else
    // @port-skip linux-only: the Glibc side of LibC (this file is shared with the Linux build)
    @discardableResult static func close(_ fd: Int32) -> Int32 { Glibc.close(fd) }
    // @port-skip linux-only: the Glibc side of LibC
    @discardableResult static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ n: Int) -> Int { Glibc.read(fd, buf, n) }
    // @port-skip linux-only: the Glibc side of LibC
    @discardableResult static func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ n: Int) -> Int { Glibc.write(fd, buf, n) }
    // @port-skip linux-only: the Glibc side of LibC
    @discardableResult static func shutdown(_ fd: Int32, _ how: Int) -> Int32 { Glibc.shutdown(fd, Int32(how)) }
    // @port-skip linux-only: the Glibc side of LibC
    static func connect(_ fd: Int32, _ a: UnsafePointer<sockaddr>?, _ l: socklen_t) -> Int32 { Glibc.connect(fd, a, l) }
    static let sockStream = Int32(SOCK_STREAM.rawValue)
    // @port-skip linux-only: the Glibc side of LibC
    static func socket(_ d: Int32, _ t: Int32, _ p: Int32) -> Int32 { Glibc.socket(d, t, p) }
    // @port-skip linux-only: the Glibc side of LibC
    @discardableResult static func fsync(_ fd: Int32) -> Int32 { Glibc.fsync(fd) }
    #endif
}

enum RemoteSSHError: Error { case invalidChannelType, tooManyChannels, noAccountPin }

/// What one SSH connection's session channels may hold together: how many
/// are open, and the bytes they keep before an exec or shell opens their fd
/// (each has its own cap too, SSHPTYSessionHandler.maxPendingInbound). A
/// client that opens channels and sends without ever asking for one can't
/// grow them past these. The channel cap is generous: a fat client opens
/// one per forwarded TCP connection (a browser through its SOCKS proxy).
final class RemoteConnectionBudget: @unchecked Sendable {
    static let maxChannels = 256
    static let maxPendingBytes = 4 << 20
    private let lock = NSLock()
    private var channels = 0
    private var pending = 0

    /// A new session channel, if there's room for it.
    func openChannel() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard channels < Self.maxChannels else { return false }
        channels += 1
        return true
    }
    func closeChannel() { lock.lock(); channels = max(0, channels - 1); lock.unlock() }

    /// `n` more bytes held before an exec, if the connection has room for them.
    func reserve(_ n: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending + n <= Self.maxPendingBytes else { return false }
        pending += n
        return true
    }
    func release(_ n: Int) { lock.lock(); pending = max(0, pending - n); lock.unlock() }

    var openChannels: Int { lock.lock(); defer { lock.unlock() }; return channels }
    var pendingBytes: Int { lock.lock(); defer { lock.unlock() }; return pending }
}

/// Close the connection on any pipeline error.
final class RemoteErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

// MARK: - Authentication

/// An app-generated login for the fat-client E2E suite (Tests/ac-fatclient-e2e.mjs):
/// a random user name + password the SSH front door accepts besides the
/// owner's macOS password, so a test can sign in with a password and enroll
/// the client key without anyone's real account password.
///
/// Debug-only and ephemeral: only the control-socket route `POST
/// /remote/test-login` mints one, and that route answers only when the app
/// runs with BROMURE_DEBUG_CLAUDE. It lives in memory (never persisted), a
/// new mint replaces the old one, and `DELETE /remote/test-login` or a
/// relaunch ends it. Sessions still run as the owner, as with every login.
///
/// A key enrolled over the test login (the fat client's password bootstrap)
/// is the test login's own: kept here, in memory, never in authorized_keys,
/// it signs in only under the test login's name, and goes with the login
/// (cleared, replaced, or the app quitting). Otherwise it would have stayed
/// an owner key for good (CWE-613).
final class RemoteTestLogin: @unchecked Sendable {
    static let shared = RemoteTestLogin()

    struct Credential: Equatable { let user: String; let password: String }

    /// The line the SSH front door writes ahead of a test-login connection's
    /// control-socket request, followed by the login's name and CRLF. The
    /// control socket strips it and scopes what the request enrolls to that
    /// login. Anyone else sending it only makes their own key temporary.
    static let bridgeMarker = "BROMURE-TEST-LOGIN "

    private let lock = NSLock()
    private var _current: Credential?
    private var _keys: [NIOSSHPublicKey: String] = [:]   // key → fingerprint

    var current: Credential? { lock.lock(); defer { lock.unlock() }; return _current }

    /// Mint a fresh login, replacing any earlier one.
    func mint() -> Credential {
        let hex = Array("0123456789abcdef")
        let alnum = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var rng = SystemRandomNumberGenerator()
        let user = "bromure-e2e-" + String((0..<6).map { _ in hex.randomElement(using: &rng)! })
        let password = String((0..<24).map { _ in alnum.randomElement(using: &rng)! })
        let c = Credential(user: user, password: password)
        lock.lock(); _current = c; _keys = [:]; lock.unlock()
        return c
    }

    func clear() { lock.lock(); _current = nil; _keys = [:]; lock.unlock() }

    /// Enroll `line` (an OpenSSH public key) for the test login named `user`.
    /// Its fingerprint, or nil when the key doesn't parse or `user` isn't the
    /// current test login.
    func addKey(_ line: String, user: String) -> String? {
        let key = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let blob = key.split(separator: " ").prefix(2).joined(separator: " ")
        guard let pk = try? NIOSSHPublicKey(openSSHPublicKey: blob),
              let raw = Data(base64Encoded: String(blob.split(separator: " ")[1])) else { return nil }
        // As RemoteAccessServer lists authorized keys: SHA256:<unpadded base64>.
        let fp = "SHA256:" + Data(SHA256.hash(data: raw)).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        lock.lock(); defer { lock.unlock() }
        guard let c = _current, c.user == user else { return nil }
        _keys[pk] = fp
        return fp
    }

    /// Whether `key` was enrolled for the current test login and `user` is its name.
    func authorizes(user: String, key: NIOSSHPublicKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let c = _current, c.user == user else { return false }
        return _keys[key] != nil
    }

    /// The fingerprints of the keys enrolled for the current test login.
    var keyFingerprints: [String] { lock.lock(); defer { lock.unlock() }; return _keys.values.sorted() }

    /// Whether `user` is the minted login's name.
    func isUser(_ user: String) -> Bool { current?.user == user }

    /// Whether `user` + `password` match the minted login (constant-time on
    /// the password bytes).
    func matches(user: String, password: String) -> Bool {
        guard let c = current, c.user == user else { return false }
        let a = Array(c.password.utf8), b = Array(password.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// Verifies the macOS account password unprivileged via OpenDirectory. This is
/// what lets us offer password login without root and without enabling Remote
/// Login (which the stock sshd's PAM path would require).
enum SystemPassword {
    static func verify(user: String, password: String) -> Bool {
        guard !password.isEmpty else { return false }
        return accountPasswordMatches(user: user, password: password)
    }

    /// The platform's check: OpenDirectory on macOS; on Linux, ACLinux's
    /// LinuxAccountPassword (a one-time enrollment code, or PAM).
    private static func accountPasswordMatches(user: String, password: String) -> Bool {
        #if canImport(OpenDirectory)
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: user, attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
        #else
        return LinuxAccountPassword.verify(user: user, password: password)
        #endif
    }
}

/// One server in front of several accounts (the Linux multi-user gateway):
/// which keys and passwords open which account, and where its requests go.
/// Unset (macOS, a single-user Linux daemon): this process's own account, as
/// ever. A routed connection only reaches its account's control socket and
/// its guests (forwards); no shell, menu or machine link runs in the server.
/// How a key may log in to an account: with all of it, or (a Bromure Agent
/// Host's, tagged `bromure-account:machine:<device>`) only to attach that
/// machine.
enum RemoteKeyAccess: Equatable, Sendable {
    case full
    case machineOnly(device: String)
}

protocol RemoteAccountRouter: AnyObject, Sendable {
    /// How `key` may log in to `user`'s account, from one look at the
    /// account's keys (so whether it may and how far can't disagree); nil
    /// when it may not: no such account, not one of its keys, or its keys
    /// couldn't be read. The login then fails.
    func keyAccess(user: String, key: NIOSSHPublicKey) -> RemoteKeyAccess?
    /// Whether `password` (an enrollment code) opens `user`'s account; false
    /// for an unknown user, taking about as long.
    func verifyPassword(user: String, password: String) -> Bool
    /// The control socket `user`'s requests are bridged to.
    func controlSocketPath(user: String) -> String
    /// A stream to `ip:port` (`port` nil: the UDP relay) in `user`'s guest
    /// network, or -1: the account's own daemon decides.
    func forward(user: String, ip: String, port: Int?, completion: @escaping @Sendable (Int32) -> Void)
    /// The browser-MCP stream of `user`'s VM `vm` (its agents' browser
    /// tools, relayed to this client), or -1.
    func browserMCP(user: String, vm: String, completion: @escaping @Sendable (Int32) -> Void)
}

/// What a connection may do once authenticated. Filled in by its
/// `RemoteAuthDelegate`, read by its channels (`SSHPTYSessionHandler`).
final class RemoteGrant: @unchecked Sendable {
    private let lock = NSLock()
    private var _account: String?
    /// Set when a `RemoteAccountRouter` authenticated the connection: the
    /// account it was let into.
    var account: String? {
        get { lock.lock(); defer { lock.unlock() }; return _account }
        set { lock.lock(); _account = newValue; lock.unlock() }
    }
    private var _machineOnly: String?
    /// Set when the key is a Bromure Agent Host's: the account device it
    /// belongs to. Such a connection may only attach that machine
    /// (`machine-link` / `machine-detach`) — never the control API, a shell,
    /// or a forward.
    var machineOnly: String? {
        get { lock.lock(); defer { lock.unlock() }; return _machineOnly }
        set { lock.lock(); _machineOnly = newValue; lock.unlock() }
    }
    private var _testLoginUser: String?
    /// Set when the connection signed in with the E2E test login (its
    /// password, or a key enrolled over it): that login's name. What its
    /// control requests enroll stays the test login's (RemoteTestLogin).
    var testLoginUser: String? {
        get { lock.lock(); defer { lock.unlock() }; return _testLoginUser }
        set { lock.lock(); _testLoginUser = newValue; lock.unlock() }
    }
}

/// Single-user auth: only the user who launched bromure-ac, via an enrolled
/// public key and/or that user's macOS account password.
final class RemoteAuthDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let allowPassword: Bool
    private let allowPubkey: Bool
    private let authorizedKeys: Set<NIOSSHPublicKey>
    /// Keys that may only attach a machine → the account device they're for.
    private let machineOnlyKeys: [NIOSSHPublicKey: String]
    /// This connection's grant, decided here.
    let grant = RemoteGrant()
    /// Shared across every connection; rate-limits password attempts per
    /// source IP. See `RemoteAuthThrottle`.
    private let throttle: RemoteAuthThrottle
    /// This connection's source IP, for the per-IP bucket.
    private let peerIP: String
    /// Several accounts behind this server (see RemoteAccountRouter).
    private let router: RemoteAccountRouter?
    /// The one account this connection may log in to, when the listener
    /// knows it before the client says anything (RemoteAccessServer
    /// .accountPin); any other user name fails. nil: the name decides.
    private let pinnedAccount: String?

    init(username: String, allowPassword: Bool, allowPubkey: Bool,
         authorizedKeys: Set<NIOSSHPublicKey>, machineOnlyKeys: [NIOSSHPublicKey: String] = [:],
         throttle: RemoteAuthThrottle, peerIP: String, router: RemoteAccountRouter? = nil,
         pinnedAccount: String? = nil) {
        self.router = router
        self.pinnedAccount = pinnedAccount
        self.username = username
        self.allowPassword = allowPassword
        self.allowPubkey = allowPubkey
        self.authorizedKeys = authorizedKeys
        self.machineOnlyKeys = machineOnlyKeys
        self.throttle = throttle
        self.peerIP = peerIP
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        var m: NIOSSHAvailableUserAuthenticationMethods = []
        if allowPassword || RemoteTestLogin.shared.current != nil { m.insert(.password) }
        if allowPubkey { m.insert(.publicKey) }
        return m
    }

    func requestReceived(request: NIOSSHUserAuthenticationRequest,
                         responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        // The username IS enforced (the owner's short name). On a single-user
        // server it isn't a secrecy boundary — pubkey identity is the enrolled
        // key, password auth verifies the OWNER's password, sessions run as
        // the owner — but a server that greets any username reads as a
        // misconfiguration in security reviews. The P2P dialer's can't-know-
        // the-name problem is handled client-side (editable user field,
        // remembered per peer device).
        // A pinned connection is that account's only: another name fails
        // before any account is asked about. No name at all means that
        // account (a P2P dialer can't know the login it reaches).
        let user = Self.effectiveUser(request.username, pinnedAccount: pinnedAccount)
        if let pinnedAccount, user != pinnedAccount {
            FatClientLog.log("srv-auth: user=\(request.username) on a connection pinned to another account → FAILURE")
            responsePromise.succeed(.failure)
            return
        }
        if let router {
            routedRequest(request, user: user, router: router, responsePromise: responsePromise)
            return
        }
        switch request.request {
        case .publicKey(let pk):
            // NIO-SSH has already verified the signature; we only decide if
            // the key is enrolled. Wrong-name and unenrolled-key failures are
            // identical (both instant), so this path leaks nothing about
            // which name is right.
            // The E2E test login's name signs in only with a key enrolled
            // over that login, and an owner key never under it: each name
            // has its own keys (RemoteTestLogin).
            let isTest = request.username != username && RemoteTestLogin.shared.isUser(request.username)
            let nameOK = request.username == username || isTest
            let ok = allowPubkey && (isTest
                ? RemoteTestLogin.shared.authorizes(user: request.username, key: pk.publicKey)
                : nameOK && authorizedKeys.contains(pk.publicKey))
            if ok {
                if isTest { grant.testLoginUser = request.username }
                else { grant.machineOnly = machineOnlyKeys[pk.publicKey] }
            }
            FatClientLog.log("srv-auth: publickey user=\(request.username) allow=\(allowPubkey) "
                + "nameMatch=\(nameOK) inSet=\(authorizedKeys.contains(pk.publicKey)) "
                + "keys=\(authorizedKeys.count) → \(ok ? "SUCCESS" : "FAILURE")")
            responsePromise.succeed(ok ? .success : .failure)
        case .password(let pw):
            let testLogin = RemoteTestLogin.shared.current != nil
            guard allowPassword || testLogin else { responsePromise.succeed(.failure); return }
            let user = username
            let password = pw.password
            let ownerPasswordAllowed = allowPassword
            // Per-IP rate limit with TEETH. `reserve` hands each attempt a
            // slot on a per-IP monotonic schedule (burst budget first, then
            // one attempt per refill interval) and REFUSES once the queue is
            // full — nil means fail now, without touching OpenDirectory.
            // The old capped-delay version scheduled every guess concurrently
            // ~8s out, which enforced no rate at all and let a flood queue
            // unbounded verification work. A global in-flight cap bounds the
            // verifier even across an IP spray.
            guard let delay = throttle.reserve(ip: peerIP),
                  throttle.beginVerification() else {
                responsePromise.succeed(.failure)
                return
            }
            let throttle = self.throttle
            let requestedUser = request.username
            let grant = self.grant
            let work: @Sendable () -> Void = {
                defer { throttle.endVerification() }
                // The username check rides INSIDE the throttled verification,
                // and the owner's password is verified regardless of the name,
                // so a wrong username costs a rate-limit slot and fails with
                // the same timing as a wrong password — no enumeration oracle
                // revealing the owner's short name. (An up-front name check
                // would fail instantly and give the valid name away.)
                // The E2E test login (debug-only, RemoteTestLogin) is checked
                // first; it never falls through to OpenDirectory.
                let ok: Bool
                if RemoteTestLogin.shared.isUser(requestedUser) {
                    ok = RemoteTestLogin.shared.matches(user: requestedUser, password: password)
                    if ok { grant.testLoginUser = requestedUser }
                } else {
                    ok = ownerPasswordAllowed
                        && SystemPassword.verify(user: user, password: password)
                        && requestedUser == user
                }
                responsePromise.succeed(ok ? .success : .failure)
            }
            let q = DispatchQueue.global(qos: .utility)
            if delay > 0 { q.asyncAfter(deadline: .now() + delay, execute: work) }
            else { q.async(execute: work) }
        default:
            responsePromise.succeed(.failure)
        }
    }
}

extension RemoteAuthDelegate {
    /// The account a request's user name asks for: on a connection pinned to
    /// an account, an empty name is that account; otherwise the name as sent.
    static func effectiveUser(_ requested: String, pinnedAccount: String?) -> String {
        if requested.isEmpty, let pinnedAccount { return pinnedAccount }
        return requested
    }

    /// requestReceived with a router: the user name picks the account, whose
    /// keys or enrollment codes decide, asked off the event loop (the account
    /// may have to start). Passwords go through the same throttle; an unknown
    /// account fails like a wrong key or code.
    fileprivate func routedRequest(_ request: NIOSSHUserAuthenticationRequest, user: String, router: RemoteAccountRouter,
                                   responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        let grant = self.grant
        switch request.request {
        case .publicKey(let pk):
            guard allowPubkey else { responsePromise.succeed(.failure); return }
            let key = pk.publicKey
            DispatchQueue.global(qos: .userInitiated).async {
                let access = router.keyAccess(user: user, key: key)
                let ok = access != nil
                if let access {
                    grant.account = user
                    if case .machineOnly(let device) = access { grant.machineOnly = device }
                }
                FatClientLog.log("srv-auth: routed publickey user=\(user) → \(ok ? "SUCCESS" : "FAILURE")")
                responsePromise.succeed(ok ? .success : .failure)
            }
        case .password(let pw):
            // A pinned connection's attempt takes a slot in its client's
            // bucket and in its account's own (a user faking client addresses
            // still meets the account's rate), within the account's own cap
            // on verifications in flight.
            let pinned = pinnedAccount
            guard allowPassword, let ipDelay = throttle.reserve(ip: peerIP),
                  let accountDelay = pinned.map({ throttle.reserve(ip: "account:" + $0) }) ?? .some(0),
                  throttle.beginVerification(account: pinned) else {
                responsePromise.succeed(.failure)
                return
            }
            let delay = max(ipDelay, accountDelay)
            let throttle = self.throttle, password = pw.password
            let work: @Sendable () -> Void = {
                defer { throttle.endVerification(account: pinned) }
                let ok = router.verifyPassword(user: user, password: password)
                if ok { grant.account = user }
                responsePromise.succeed(ok ? .success : .failure)
            }
            let q = DispatchQueue.global(qos: .utility)
            if delay > 0 { q.asyncAfter(deadline: .now() + delay, execute: work) } else { q.async(execute: work) }
        default:
            responsePromise.succeed(.failure)
        }
    }
}

/// Builds a per-connection `RemoteAuthDelegate` (each carries its peer's IP for
/// the rate limiter) from the listener-wide config + shared throttle. Wrapping
/// the non-Sendable `authorizedKeys` here keeps it out of the bootstrap's
/// `@Sendable` child-channel closure.
final class RemoteAuthDelegateFactory: @unchecked Sendable {
    private let username: String
    private let allowPassword: Bool
    private let allowPubkey: Bool
    private let lock = NSLock()
    private var authorizedKeys: Set<NIOSSHPublicKey>
    private var machineOnlyKeys: [NIOSSHPublicKey: String]
    private let throttle: RemoteAuthThrottle
    private let router: RemoteAccountRouter?

    init(username: String, allowPassword: Bool, allowPubkey: Bool,
         authorizedKeys: Set<NIOSSHPublicKey>, machineOnlyKeys: [NIOSSHPublicKey: String] = [:],
         throttle: RemoteAuthThrottle, router: RemoteAccountRouter? = nil) {
        self.router = router
        self.username = username
        self.allowPassword = allowPassword
        self.allowPubkey = allowPubkey
        self.authorizedKeys = authorizedKeys
        self.machineOnlyKeys = machineOnlyKeys
        self.throttle = throttle
    }

    /// Hot-swap the enrolled key set on the LIVE listener — no restart, so a key
    /// sync (e.g. a peer device publishing its key the moment it connects) never
    /// drops live SSH sessions. New connections authenticate against the updated
    /// set; connections already past auth are untouched. Called off the event
    /// loop (the key-sync path); `make` reads it on the loop — hence the lock.
    func updateAuthorizedKeys(_ keys: Set<NIOSSHPublicKey>, machineOnly: [NIOSSHPublicKey: String] = [:]) {
        lock.lock(); authorizedKeys = keys; machineOnlyKeys = machineOnly; lock.unlock()
    }

    var currentAuthorizedKeys: Set<NIOSSHPublicKey> {
        lock.lock(); defer { lock.unlock() }
        return authorizedKeys
    }

    func make(peerIP: String, pinnedAccount: String? = nil) -> RemoteAuthDelegate {
        lock.lock(); let keys = authorizedKeys; let machine = machineOnlyKeys; lock.unlock()
        return RemoteAuthDelegate(username: username, allowPassword: allowPassword,
                                  allowPubkey: allowPubkey, authorizedKeys: keys, machineOnlyKeys: machine,
                                  throttle: throttle, peerIP: peerIP, router: router, pinnedAccount: pinnedAccount)
    }
}

// MARK: - Password brute-force rate limiter

/// Per-source-IP token bucket for password authentication, shared across every
/// connection to the listener.
///
/// Design goals, in order: (1) make online password guessing slow enough to be
/// useless, (2) never lock anyone out — an over-budget attempt just waits its
/// turn, the door is never shut, and (3) isolate IPs from each other so a flood
/// from one address can't slow the legitimate owner connecting from another.
///
/// Each IP gets a small burst (`capacity` attempts at full speed), then refills
/// at `refillPerSec`. When the bucket is empty an attempt is delayed until the
/// next token (capped at `maxDelay`), so sustained guessing from one IP settles
/// to roughly `refillPerSec` attempts/second — ~7–8 attempts/minute at the cap.
/// Public-key auth is never throttled.
final class RemoteAuthThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private struct Bucket { var tokens: Double; var last: Date; var nextSlot: Date }
    private var inFlight = 0
    /// Verifications in flight per pinned account (`perAccountInFlight`
    /// each, within the global 16): one local user can't take every slot.
    private var accountInFlight: [String: Int] = [:]
    static let perAccountInFlight = 4
    private var buckets: [String: Bucket] = [:]
    private let capacity: Double
    private let refillPerSec: Double
    private let maxDelay: TimeInterval
    private var lastPrune = Date.distantPast

    init(capacity: Double = 5, refillPerSec: Double = 0.5, maxDelay: TimeInterval = 8) {
        self.capacity = capacity
        self.refillPerSec = refillPerSec
        self.maxDelay = maxDelay
    }

    /// Reserve one attempt for `ip`, or nil to refuse it outright.
    ///
    /// Every accepted attempt takes a slot on the IP's MONOTONIC schedule:
    /// the burst budget (`capacity`) runs at once, after which slots advance
    /// by the refill interval — so N parallel guesses serialize to
    /// ~refillPerSec regardless of how many connections carry them. Once
    /// the schedule is more than `maxDelay` in the future the queue is
    /// full and further attempts are refused instead of piled up.
    func reserve(ip: String) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        prune(now: now)
        var b = buckets[ip] ?? Bucket(tokens: capacity, last: now, nextSlot: now)
        // Refill proportional to elapsed time, capped at capacity.
        b.tokens = min(capacity, b.tokens + now.timeIntervalSince(b.last) * refillPerSec)
        b.last = now
        let delay: TimeInterval
        if b.tokens >= 1 {
            delay = 0
            b.nextSlot = max(b.nextSlot, now)
        } else {
            let slot = max(b.nextSlot, now)
            delay = slot.timeIntervalSince(now)
            guard delay <= maxDelay else { return nil }   // queue full — refuse
            b.nextSlot = slot.addingTimeInterval(1 / refillPerSec)
        }
        b.tokens = max(0, b.tokens - 1)
        buckets[ip] = b
        return delay
    }

    /// Global bound on concurrently-running password verifications — an IP
    /// spray can't stack unbounded OpenDirectory work. Pair every true
    /// return with `endVerification()`.
    func beginVerification(account: String? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard inFlight < 16 else { return false }
        if let account {
            guard accountInFlight[account, default: 0] < Self.perAccountInFlight else { return false }
            accountInFlight[account, default: 0] += 1
        }
        inFlight += 1
        return true
    }

    func endVerification(account: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        inFlight -= 1
        if let account {
            let left = accountInFlight[account, default: 1] - 1
            accountInFlight[account] = left > 0 ? left : nil
        }
    }

    /// Drop idle, fully-refilled buckets and hard-cap the map so an IP-spray
    /// flood can't grow memory without bound.
    private func prune(now: Date) {
        guard now.timeIntervalSince(lastPrune) > 300 else { return }
        lastPrune = now
        buckets = buckets.filter { _, b in
            now.timeIntervalSince(b.last) < 600 || b.tokens < capacity
        }
        if buckets.count > 8192 {
            let keep = buckets.sorted { $0.value.last > $1.value.last }.prefix(4096)
            buckets = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }
}

// MARK: - Session: bridge an SSH channel to a forced menu on a real PTY

/// Forces every session into `bromure-ac __remote-menu` running on a real PTY,
/// and pumps bytes between the SSH channel and the PTY master. A real PTY means
/// the menu's TUI and the `tmux attach` path work unmodified (they assume a
/// tty on fd 0/1).
/// `@unchecked Sendable`: every stored property is read and written only on the
/// channel's event loop. The async fd resolvers (`forward`, `browser-mcp`) call
/// back on an arbitrary thread and capture `self` weakly, but each hops back via
/// `el.execute` before touching anything — the capture is a reference handoff,
/// not shared mutable access.
final class SSHPTYSessionHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let menuExe: String
    private let user: String
    /// Path to the app's owner-only control socket. When a fat client sends the
    /// `FatClient.controlVerb` exec command, we bridge the SSH channel straight
    /// to this socket (no PTY, no menu) so the client can speak the control-plane
    /// HTTP API — including the hijacked interactive-exec pump for terminals.
    private let controlSocketPath: String
    /// Several accounts behind this server: a routed connection's requests
    /// go to its account (`grant.account`), see RemoteAccountRouter.
    private let router: RemoteAccountRouter?
    /// Resolves a `forward <ip> <port>` to a guest-loopback-relay fd (vsock).
    private let forwardResolver: RemoteAccessServer.ForwardResolver?
    private let udpForwardResolver: RemoteAccessServer.UDPForwardResolver?
    private let browserMCPResolver: RemoteAccessServer.BrowserMCPResolver?
    private let delegationMCPResolver: RemoteAccessServer.StreamResolver?
    /// What this connection may do (a Bromure Agent Host's key: attach only).
    private let grant: RemoteGrant?
    /// Inbound SSH bytes that arrived before the forward fd was ready (the vsock
    /// connect is async), flushed once it is. Capped: a channel that sends
    /// without ever asking for exec or a shell is closed past it.
    private var pendingInbound: [UInt8] = []
    /// The connection's share of what its channels hold (RemoteConnectionBudget).
    private let budget: RemoteConnectionBudget?
    static let maxPendingInbound = 1 << 20
    private var term = "xterm-256color"
    private var cols: UInt16 = 80
    private var rows: UInt16 = 24
    /// The fd we pump bytes to/from: a PTY master (menu path) or the control
    /// socket (fat-client path). Reused by the single read pump + `channelRead`.
    private var master: Int32 = -1
    private var childPID: pid_t = -1
    private var started = false
    private var terminated = false
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "io.bromure.remote.pty")
    /// The most recent pump write's completion. NIO does NOT flush queued
    /// writes before an explicit close — closing on fd-EOF while megabytes
    /// sat in the channel's outbound buffer truncated large control-plane
    /// responses (fat-client file downloads arrived 4 MB short). The EOF
    /// path waits on this before finish().
    private var lastPumpWrite: EventLoopFuture<Void>?

    /// Forward one pumped chunk and remember its completion; on fd EOF the
    /// teardown chains behind the last write instead of racing it (ioQueue).
    ///
    /// Backpressure: stop reading the fd while the channel can't take more
    /// (the client's window is full, or the connection's socket is backed
    /// up). Without it a 30 MB transcript was read off the control socket
    /// at once and queued in the connection ahead of everything else, so
    /// the next `/state` reply on another channel waited behind all of it —
    /// on a slow WAN link, long enough for the client to call it a drop.
    /// Paused, every channel's pump resumes together when the socket
    /// drains, so their replies interleave a chunk at a time.
    ///
    /// Two bounds, both decided here on ioQueue from what the loop reports:
    /// the bytes written and not yet completed (`maxPumpInFlight`), and the
    /// channel's writability as the loop saw it after each write. A check of
    /// `isWritable` here, right after `writeAndFlush` handed the write to the
    /// loop, saw the state from before it -- a fast fd sent its whole output
    /// while the loop was busy -- and only a writable change was handled,
    /// never a non-writable one (Finding: "SSH read pump can outrun the new
    /// backpressure check").
    private func pumpWrite(_ channel: Channel, _ bb: ByteBuffer) {
        let n = bb.readableBytes
        let p = channel.eventLoop.makePromise(of: Void.self)
        lastPumpWrite = p.futureResult
        pumpInFlight += n
        p.futureResult.whenComplete { [weak self] result in
            self?.ioQueue.async { [weak self] in
                guard let self else { return }
                self.pumpInFlight -= n
                // Failed writes release capacity during channel shutdown.
                // Resuming here would read more bytes from the still-live fd
                // and enqueue writes on an event loop that is going away.
                if case .failure = result {
                    guard !self.terminated, !self.draining else { return }
                    self.draining = true
                    self.cancelReadSource()
                    if channel.isActive { channel.close(promise: nil) }
                    return
                }
                self.updateReadPump()
            }
        }
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(bb)),
                              promise: p)
        // On the loop after the write (a task submitted after it runs after
        // it): its writability now, the write counted.
        channel.eventLoop.execute { [weak self] in
            let writable = channel.isWritable
            self?.ioQueue.async { self?.channelWritable = writable; self?.updateReadPump() }
        }
        updateReadPump()
    }

    /// A pumped fd's read-source event: read until it would block, the pump
    /// pauses or the fd ends (every pumped fd is non-blocking). Reading on
    /// past the first chunk matters on Linux, where libdispatch doesn't fire
    /// again for an EOF that came in with the data (a control reply written
    /// and closed at once): the channel then never closed.
    private func pumpReadable(_ fd: Int32, channel: Channel, pid: pid_t) {
        guard !terminated else { return }
        var buf = [UInt8](repeating: 0, count: 1 << 15)
        while !pumpPaused, !draining {
            let n = LibC.read(fd, &buf, buf.count)
            if n > 0 {
                var bb = channel.allocator.buffer(capacity: n)
                bb.writeBytes(buf[0..<n])
                pumpWrite(channel, bb)
            } else if n < 0 && errno == EINTR {
                continue
            } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                finishAfterDrain(channel: channel, pid: pid, master: fd)
                return
            } else {
                return
            }
        }
    }

    /// The pumped fd hit EOF and the drain-then-finish is under way
    /// (ioQueue only).
    private var draining = false
    private var drainCalls = 0
    /// Tests: how many times the pumped fd's EOF reached the drain.
    func drainCallsForTesting() -> Int { ioQueue.sync { drainCalls } }

    /// The read pump is suspended for backpressure (ioQueue only).
    private var pumpPaused = false
    /// Pumped bytes handed to the channel and not yet written (ioQueue only).
    private var pumpInFlight = 0
    /// The channel's writability, as the loop last reported it, in the
    /// loop's order (ioQueue only).
    private var channelWritable = true
    /// How many pumped bytes may wait in the channel: a few chunks, so the
    /// pipe stays full without one channel's reply crowding out the rest.
    static let maxPumpInFlight = 256 << 10
    /// Tests: the pumped bytes not yet written, and whether the pump waits.
    func pumpStateForTesting() -> (inFlight: Int, paused: Bool) { ioQueue.sync { (pumpInFlight, pumpPaused) } }

    /// Suspend or resume the read pump for what's in flight and the
    /// channel's writability (ioQueue only).
    private func updateReadPump() {
        guard !terminated, let src = readSource else { return }
        let wait = !channelWritable || pumpInFlight >= Self.maxPumpInFlight
        if wait, !pumpPaused {
            pumpPaused = true
            src.suspend()
        } else if !wait, pumpPaused {
            pumpPaused = false
            src.resume()
            // Linux's libdispatch doesn't fire a resumed source again for
            // bytes (or an EOF) that were already waiting: a reply written
            // whole and closed would stall here. Read on now, after this.
            if let resumePump { ioQueue.async(execute: resumePump) }
        }
    }

    /// Reads the pumped fd after a pause (set in attach; ioQueue only).
    private var resumePump: (() -> Void)?

    /// A suspended source must be resumed before it's cancelled/released
    /// (libdispatch traps on releasing a suspended object).
    private func cancelReadSource() {
        if pumpPaused { pumpPaused = false; readSource?.resume() }
        readSource?.cancel()
        readSource = nil
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        // Both ways: a non-writable channel pauses the pump, a writable one
        // lets it go (if what's in flight allows).
        let writable = context.channel.isWritable
        ioQueue.async { [weak self] in self?.channelWritable = writable; self?.updateReadPump() }
        context.fireChannelWritabilityChanged()
    }

    /// finish() only after every queued pump write has actually left the
    /// channel — then back on ioQueue, where the pump state lives.
    private func finishAfterDrain(channel: Channel, pid: pid_t, master: Int32) {
        // A read source stays readable at EOF and fires again on every pass
        // until it's cancelled — and finish() only cancels it once the last
        // write has left. Without this, each pass queued another event-loop
        // task and another callback on that write: tens of millions while a
        // slow client took it, gigabytes of RAM and a pegged SSH loop.
        drainCalls += 1
        guard !draining else { return }
        draining = true
        cancelReadSource()
        let pending = lastPumpWrite
        let el = channel.eventLoop
        el.execute { [weak self] in
            (pending ?? el.makeSucceededVoidFuture()).whenComplete { _ in
                guard let self else { return }
                self.ioQueue.async {
                    self.finish(channel: channel, pid: pid, master: master)
                }
            }
        }
    }
    /// SSH→master bytes awaiting a writable `master` (a slow guest/control reader
    /// fills the send buffer). Drained by `writeSource` when the fd is writable,
    /// so a stalled reader never busy-spins or blocks the SSH event loop. Only
    /// touched on `ioQueue`.
    private var outBuffer: [UInt8] = []
    private var writeSource: DispatchSourceWrite?
    /// The client sent EOF: once everything before it is written, `master`
    /// is half-closed so its reader sees the end (ioQueue only).
    private var inputEOF = false
    private var eofForwarded = false

    init(menuExe: String, user: String, controlSocketPath: String,
         forwardResolver: RemoteAccessServer.ForwardResolver? = nil,
         udpForwardResolver: RemoteAccessServer.UDPForwardResolver? = nil,
         browserMCPResolver: RemoteAccessServer.BrowserMCPResolver? = nil,
         delegationMCPResolver: RemoteAccessServer.StreamResolver? = nil,
         grant: RemoteGrant? = nil, router: RemoteAccountRouter? = nil,
         budget: RemoteConnectionBudget? = nil) {
        self.router = router
        self.budget = budget
        self.menuExe = menuExe
        self.user = user
        self.controlSocketPath = controlSocketPath
        self.forwardResolver = forwardResolver
        self.udpForwardResolver = udpForwardResolver
        self.browserMCPResolver = browserMCPResolver
        self.delegationMCPResolver = delegationMCPResolver
        self.grant = grant
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .whenFailure { _ in }
        // Drive teardown off the channel's closeFuture, NOT just channelInactive.
        // A multiplexed SSH child channel does not reliably deliver channelInactive
        // to this handler when the PARENT connection drops — which left the bridged
        // control-socket fd (`master`) open, so the AutomationServer pump/subscribe
        // on the far end blocked forever (seen as dozens of orphaned control.sock
        // fds with ZERO live SSH connections → main-thread starvation, death
        // spiral). closeFuture always fires on close; hold a strong ref so the
        // handler can't dealloc before it runs (the callback releases once fired,
        // so no cycle). teardown is idempotent via `terminated`.
        context.channel.closeFuture.whenComplete { [self] _ in
            ioQueue.async { self.teardown() }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        ioQueue.async { [weak self] in self?.teardown() }
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let e as ChannelEvent where e == .inputClosed:
            // The far end is done writing (a Bromure Sidecar answering over a
            // machine link, say): pass the EOF on. Dropping it left the
            // control socket's reader waiting for a close that never came.
            ioQueue.async { [weak self] in
                self?.inputEOF = true
                self?.forwardEOFIfDrained()
            }
        case let e as SSHChannelRequestEvent.PseudoTerminalRequest:
            term = e.term
            cols = UInt16(clamping: e.terminalCharacterWidth)
            rows = UInt16(clamping: e.terminalRowHeight)
            if e.wantReply {
                context.channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            }
        case let e as SSHChannelRequestEvent.ShellRequest:
            guard grant?.machineOnly == nil, grant?.account == nil else { refuse(context, e.wantReply, "a shell"); return }
            startMenu(context: context, wantReply: e.wantReply)
        case let e as SSHChannelRequestEvent.ExecRequest:
            if let account = grant?.account, let router {
                routedExec(context: context, e, account: account, router: router)
                return
            }
            // A Bromure Agent Host's key attaches its machine, and that's all.
            let owner = grant?.machineOnly.map { "device:" + $0 }
            if let link = FatClient.parseMachineLink(e.command) {
                startMachineLink(context: context, wantReply: e.wantReply, request: "/machines/link",
                                 id: link.id, name: link.name, owner: owner)
                return
            }
            if let id = FatClient.parseMachineDetach(e.command) {
                startMachineLink(context: context, wantReply: e.wantReply, request: "/machines/detach",
                                 id: id, name: nil, owner: owner)
                return
            }
            guard owner == nil else { refuse(context, e.wantReply, e.command); return }
            // A fat client asks for the control-socket bridge or a guest TCP
            // forward by name. Anything else keeps ForceCommand semantics:
            // ignore the command, run the menu.
            if e.command == FatClient.controlVerb {
                startControlBridge(context: context, wantReply: e.wantReply)
            } else if let fwd = FatClient.parseForward(e.command) {
                startForwardBridge(context: context, wantReply: e.wantReply,
                                   ip: fwd.ip, port: fwd.port)
            } else if let ip = FatClient.parseForwardUDP(e.command) {
                startUDPForwardBridge(context: context, wantReply: e.wantReply, ip: ip)
            } else if let vm = FatClient.parseBrowserMCP(e.command) {
                startBrowserMCPBridge(context: context, wantReply: e.wantReply, vm: vm)
            } else if e.command == FatClient.delegationMCPVerb {
                startDelegationMCPBridge(context: context, wantReply: e.wantReply)
            } else {
                startMenu(context: context, wantReply: e.wantReply)
            }
        case let e as SSHChannelRequestEvent.WindowChangeRequest:
            cols = UInt16(clamping: e.terminalCharacterWidth)
            rows = UInt16(clamping: e.terminalRowHeight)
            applyWinsize()
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case .byteBuffer(var buf) = channelData.data, case .channel = channelData.type else { return }
        guard let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        // Hand off to the io queue so the write path (buffer + writable-drain)
        // never runs on — or blocks — the SSH event loop.
        let channel = context.channel
        ioQueue.async { [weak self] in self?.deliverInbound(bytes, channel: channel) }
    }

    // MARK: SSH → master write path (non-blocking, backpressure-aware; ioQueue only)

    private func deliverInbound(_ bytes: [UInt8], channel: Channel) {
        // The forward/control fd opens asynchronously; buffer bytes that beat it
        // (up to maxPendingInbound: more is a channel that never asked for one).
        guard !terminated else { return }
        if master < 0 {
            guard pendingInbound.count + bytes.count <= Self.maxPendingInbound,
                  budget?.reserve(bytes.count) ?? true else {
                FatClientLog.log("srv: \(pendingInbound.count + bytes.count) bytes before exec or shell: closing the channel")
                budget?.release(pendingInbound.count)
                pendingInbound = []
                channel.close(promise: nil)
                return
            }
            pendingInbound.append(contentsOf: bytes)
            return
        }
        outBuffer.append(contentsOf: bytes)
        drainOut()
    }

    /// Make `fd` (and `pid`, the PTY's child, or -1) what this channel is
    /// pumped to and from. In one ioQueue block: bytes that came in before
    /// it go out first, ahead of any chunk queued behind this.
    private func attach(_ fd: Int32, pid: pid_t, channel: Channel) {
        // Non-blocking first, so the write path can't block on a full buffer.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        ioQueue.async { [self] in
            guard !terminated else {   // the channel closed first
                LibC.close(fd)
                if pid > 0 { Self.hangUp(pid) }
                return
            }
            master = fd
            childPID = pid
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
            let pump: () -> Void = { [weak self] in self?.pumpReadable(fd, channel: channel, pid: pid) }
            src.setEventHandler(handler: pump)
            readSource = src
            resumePump = pump
            src.resume()
            updateReadPump()
            flushPending()
        }
    }

    /// Move any pre-fd bytes into the write buffer once `master` is up (`attach`).
    private func flushPending() {
        defer { forwardEOFIfDrained() }
        guard master >= 0, !pendingInbound.isEmpty else { return }
        outBuffer.insert(contentsOf: pendingInbound, at: 0)   // pre-fd bytes come first
        budget?.release(pendingInbound.count)
        pendingInbound = []
        drainOut()
    }

    /// Write as much of `outBuffer` as `master` accepts; on EAGAIN, stop and arm
    /// a write source to finish when the fd is writable. Never spins/blocks.
    private func drainOut() {
        guard master >= 0 else { return }
        while !outBuffer.isEmpty {
            let n = outBuffer.withUnsafeBytes { LibC.write(master, $0.baseAddress, outBuffer.count) }
            if n > 0 {
                outBuffer.removeFirst(n)
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                armWriteSource(); return
            } else {
                return   // fd error; the read pump / channel close drives teardown
            }
        }
        writeSource?.cancel(); writeSource = nil   // fully drained
        forwardEOFIfDrained()
    }

    /// Half-close `master` after the client's EOF, once nothing is left to
    /// write. A PTY isn't a socket: shutdown fails there, harmlessly.
    private func forwardEOFIfDrained() {
        guard inputEOF, !eofForwarded, master >= 0, outBuffer.isEmpty, pendingInbound.isEmpty else { return }
        eofForwarded = true
        LibC.shutdown(master, SHUT_WR)
    }

    private func armWriteSource() {
        guard writeSource == nil, master >= 0 else { return }
        let src = DispatchSource.makeWriteSource(fileDescriptor: master, queue: ioQueue)
        src.setEventHandler { [weak self] in self?.drainOut() }
        writeSource = src
        src.resume()
    }

    // MARK: PTY child

    #if os(Linux) || os(Windows)
    /// The Linux (and Windows) server's counterpart of the passthrough above: the menu
    /// drives the daemon this SSH server runs in (its own control socket,
    /// named outright), with that daemon's state and data dirs.
    // @port-skip linux-only: the menu's environment on the Linux server
    static func serverMenuEnvironment(controlSocketPath: String) -> [String] {
        let inherited = ProcessInfo.processInfo.environment
        return ["XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_DATA_HOME"].compactMap { k in inherited[k].map { "\(k)=\($0)" } }
            + ["BROMURE_AC_CONTROL_SOCKET=\(controlSocketPath)"]
    }
    #else
    /// Nothing more on macOS: the menu finds the app's socket itself.
    static func serverMenuEnvironment(controlSocketPath: String) -> [String] { [] }
    #endif

    private func startMenu(context: ChannelHandlerContext, wantReply: Bool) {
        guard !started else { return }
        started = true
        let channel = context.channel

        var win = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        let home = NSHomeDirectory()
        var env = ["TERM=\(term)",
                   "PATH=/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin",
                   "HOME=\(home)", "USER=\(user)", "LOGNAME=\(user)",
                   "LANG=en_US.UTF-8"]
        // An instance running under a relocated home (CFFIXED_USER_HOME —
        // HOME alone doesn't move Foundation's directories) must hand it on:
        // otherwise the menu, and any agent it autostarts, resolves the REAL
        // home and drives the other instance's workspaces and clusters.
        let inherited = ProcessInfo.processInfo.environment
        for key in ["CFFIXED_USER_HOME", "BROMURE_AC_AUTOMATION_PORT", "BROMURE_AC_REMOTE_PORT",
                    "BROMURE_AC_NO_REMOTE"] {
            if let v = inherited[key] { env.append("\(key)=\(v)") }
        }
        env += Self.serverMenuEnvironment(controlSocketPath: controlSocketPath)
        let (pid, masterFD) = PTYSpawn.spawn(path: menuExe,
                                             argv: [menuExe, "__remote-menu"],
                                             env: env, win: &win)
        guard pid > 0, masterFD >= 0 else {
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        if wantReply { channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        attach(masterFD, pid: pid, channel: channel)
    }

    // MARK: Fat-client control bridge

    /// An exec on a routed connection: the account's control bridge, its
    /// guest forwards and its VMs' browser-MCP streams; nothing else runs
    /// here (the server's own user isn't the account's).
    private func routedExec(context: ChannelHandlerContext, _ e: SSHChannelRequestEvent.ExecRequest,
                            account: String, router: RemoteAccountRouter) {
        // A Bromure Agent Host's key attaches its machine to the account, and
        // that's all; the owner comes from this connection's grant.
        let owner = grant?.machineOnly.map { "device:" + $0 }
        let socket = router.controlSocketPath(user: account)
        if let link = FatClient.parseMachineLink(e.command) {
            startMachineLink(context: context, wantReply: e.wantReply, request: "/machines/link",
                             id: link.id, name: link.name, owner: owner, socketPath: socket)
            return
        }
        if let id = FatClient.parseMachineDetach(e.command) {
            startMachineLink(context: context, wantReply: e.wantReply, request: "/machines/detach",
                             id: id, name: nil, owner: owner, socketPath: socket)
            return
        }
        guard owner == nil else { refuse(context, e.wantReply, e.command); return }
        if e.command == FatClient.controlVerb {
            startControlBridge(context: context, wantReply: e.wantReply, socketPath: router.controlSocketPath(user: account))
            return
        }
        let open: (@escaping @Sendable (Int32) -> Void) -> Void
        if let fwd = FatClient.parseForward(e.command) {
            open = { router.forward(user: account, ip: fwd.ip, port: fwd.port, completion: $0) }
        } else if let ip = FatClient.parseForwardUDP(e.command) {
            open = { router.forward(user: account, ip: ip, port: nil, completion: $0) }
        } else if let vm = FatClient.parseBrowserMCP(e.command) {
            open = { router.browserMCP(user: account, vm: vm, completion: $0) }
        } else {
            refuse(context, e.wantReply, e.command); return
        }
        guard !started else { return }
        started = true
        let channel = context.channel, el = channel.eventLoop
        open { [weak self] fd in
            el.execute {
                guard let self else { if fd >= 0 { LibC.close(fd) }; return }
                self.wireResolvedFD(channel: channel, wantReply: e.wantReply, fd: fd)
            }
        }
    }

    private func refuse(_ context: ChannelHandlerContext, _ wantReply: Bool, _ what: String) {
        FatClientLog.log("srv: refused \(what.prefix(60)) — an agent host's key may only attach its machine")
        if wantReply { context.channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
        context.channel.close(promise: nil)
    }

    /// A machine link (or detach): the control socket, with the request
    /// written by us — the owner in it comes from this connection's grant,
    /// never from the client — then a plain byte pipe (the link's verbs).
    private func startMachineLink(context: ChannelHandlerContext, wantReply: Bool,
                                  request: String, id: UUID, name: String?, owner: String?,
                                  socketPath: String? = nil) {
        var body: [String: Any] = ["id": id.uuidString]
        if let name { body["name"] = name }
        if let owner { body["owner"] = owner }
        let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let head = "POST \(request) HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\n\r\n"
        startControlBridge(context: context, wantReply: wantReply, preamble: Data(head.utf8) + payload,
                           socketPath: socketPath)
    }

    /// Bridge the SSH channel to the app's owner-only control socket: no PTY, no
    /// menu — the channel becomes a raw byte pipe to `control.sock`, so the
    /// fat client speaks the existing control-plane HTTP API (state polling,
    /// commands, and the hijacked interactive-exec pump for terminals) over SSH.
    /// The SSH `authorized_keys` gate stands in for the socket's owner-only
    /// (0600) file mode. Reuses the same read-pump machinery as the menu path,
    /// with `childPID = -1` so teardown/finish skip the process reap.
    private func startControlBridge(context: ChannelHandlerContext, wantReply: Bool, preamble: Data? = nil,
                                    socketPath: String? = nil) {
        guard !started else { return }
        started = true
        let channel = context.channel

        let sockFD = Self.connectUnix(path: socketPath ?? controlSocketPath)
        guard sockFD >= 0 else {
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        // A test-login connection's request goes in marked as such, ahead of
        // anything the client sends: a key it enrolls stays the test login's.
        var preamble = preamble
        if let testUser = grant?.testLoginUser {
            preamble = Data((RemoteTestLogin.bridgeMarker + testUser + "\r\n").utf8) + (preamble ?? Data())
        }
        if let preamble {
            // Small, and the socket is still blocking: written whole.
            let ok = preamble.withUnsafeBytes { LibC.write(sockFD, $0.baseAddress, $0.count) } == preamble.count
            guard ok else {
                LibC.close(sockFD)
                if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
                channel.close(promise: nil)
                return
            }
        }
        if wantReply { channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        attach(sockFD, pid: -1, channel: channel)
    }

    /// Bridge the SSH channel to a TCP connection to a guest VM (`ip:port`) on
    /// this host's vmnet subnet — the raw pipe a fat client uses to reach the
    /// remote workspace subnet. Restricted to the vmnet subnet (guest VMs only,
    /// never the gateway/host or arbitrary internet hosts). Reuses the same
    /// byte-pump machinery as the control bridge.
    private func startForwardBridge(context: ChannelHandlerContext, wantReply: Bool,
                                    ip: String, port: Int) {
        guard !started else { return }
        started = true
        let channel = context.channel

        // Only allow forwarding to a guest on the vmnet subnet.
        let subnet = SandboxEngine.VMNetSwitch.shared.subnet
        FatClientLog.log("forward: request \(ip):\(port) subnet=\(subnet?.cidrString ?? "nil") guest=\(subnet?.containsGuest(ip) ?? false)")
        guard let subnet, subnet.containsGuest(ip), let resolver = forwardResolver else {
            SupplyChainLog.shared.record("[remote] refused forward to \(ip):\(port) — not a guest on the vmnet subnet.")
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }

        // Resolve the guest fd asynchronously (vsock connect to the guest's
        // loopback-relay). Hop back to the channel's event loop to wire it up.
        let el = channel.eventLoop
        resolver(ip, port) { [weak self] fd in
            el.execute {
                guard let self else { if fd >= 0 { LibC.close(fd) }; return }
                FatClientLog.log("forward: resolver \(ip):\(port) -> fd=\(fd)")
                self.wireResolvedFD(channel: channel, wantReply: wantReply, fd: fd)
            }
        }
    }

    /// Multiplexed UDP tunnel to a guest: the resolver dials the guest's loopback
    /// relay in UDP mode; this channel carries length-prefixed datagrams. Same
    /// subnet restriction + byte pump as the TCP forward bridge.
    private func startUDPForwardBridge(context: ChannelHandlerContext, wantReply: Bool, ip: String) {
        guard !started else { return }
        started = true
        let channel = context.channel
        let subnet = SandboxEngine.VMNetSwitch.shared.subnet
        guard let subnet, subnet.containsGuest(ip), let resolver = udpForwardResolver else {
            SupplyChainLog.shared.record("[remote] refused forward-udp to \(ip) — not a guest on the vmnet subnet.")
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        let el = channel.eventLoop
        resolver(ip) { [weak self] fd in
            el.execute {
                guard let self else { if fd >= 0 { LibC.close(fd) }; return }
                FatClientLog.log("forward-udp: resolver \(ip) -> fd=\(fd)")
                self.wireResolvedFD(channel: channel, wantReply: wantReply, fd: fd)
            }
        }
    }

    /// Bridge the SSH channel to the workspace agent's browser-MCP stream: the
    /// resolver splices the guest's vsock-5830 JSON-RPC to an fd, which this
    /// channel byte-pumps to the fat client's own BrowserMCPServer. Same
    /// machinery as the forward bridge (async-resolved fd).
    private func startBrowserMCPBridge(context: ChannelHandlerContext, wantReply: Bool, vm: String) {
        guard !started else { return }
        started = true
        let channel = context.channel
        guard let resolver = browserMCPResolver else {
            SupplyChainLog.shared.record("[remote] refused browser-mcp \(vm) — no resolver.")
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        let el = channel.eventLoop
        resolver(vm) { [weak self] fd in
            el.execute {
                guard let self else { if fd >= 0 { LibC.close(fd) }; return }
                FatClientLog.log("browser-mcp: resolver \(vm) -> fd=\(fd)")
                self.wireResolvedFD(channel: channel, wantReply: wantReply, fd: fd)
            }
        }
    }

    /// Park the channel until the agent host has an agent's delegation-MCP
    /// stream for it, then byte-pump the two (the agent host only; bromure-ac
    /// has no resolver and refuses). Same machinery as the browser-mcp bridge.
    private func startDelegationMCPBridge(context: ChannelHandlerContext, wantReply: Bool) {
        guard !started else { return }
        started = true
        let channel = context.channel
        guard let resolver = delegationMCPResolver else {
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        // Accept the request now: the stream may be hours away, and the
        // client's dial must not time out waiting for the reply.
        if wantReply { channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        let el = channel.eventLoop
        resolver { [weak self] fd in
            // A channel the client dropped while parked: decline, so the
            // stream goes to the next one.
            guard self != nil, channel.isActive else { return false }
            el.execute {
                guard let self else { LibC.close(fd); return }
                FatClientLog.log("delegation-mcp: stream -> fd=\(fd)")
                self.wireResolvedFD(channel: channel, wantReply: false, fd: fd)
            }
            return true
        }
    }

    /// Wire an async-resolved fd as this channel's byte-pump peer (shared by the
    /// forward and browser-mcp bridges). Runs on the channel event loop.
    private func wireResolvedFD(channel: Channel, wantReply: Bool, fd: Int32) {
        guard fd >= 0 else {
            if wantReply { channel.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        // The channel may have closed while the resolver dialed: its teardown
        // already ran (with no fd to close), so nothing would ever close this one.
        guard channel.isActive else {
            LibC.close(fd)
            return
        }
        if wantReply { channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil) }
        attach(fd, pid: -1, channel: channel)
    }

    /// Connect a blocking AF_UNIX stream socket to `path`. Returns -1 on failure.
    private static func connectUnix(path: String) -> Int32 {
        let fd = LibC.socket(AF_UNIX, LibC.sockStream, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < cap else { LibC.close(fd); return -1 }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: cap) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
                dst[bytes.count] = 0
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                LibC.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc != 0 { LibC.close(fd); return -1 }
        return fd
    }

    private func applyWinsize() {
        let (rows, cols) = (rows, cols)
        ioQueue.async { [weak self] in
            guard let self, self.master >= 0 else { return }
            var w = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(self.master, UInt(TIOCSWINSZ), &w)
        }
    }

    /// Child exited (PTY EOF): reap it, report exit status, close the channel.
    private func finish(channel: Channel, pid: pid_t, master: Int32) {
        guard !terminated else { return }
        terminated = true
        closeMaster()
        var status: Int32 = 0
        if pid > 0 { waitpid(pid, &status, 0) }
        let code = (status & 0x7f) == 0 ? Int((status >> 8) & 0xff) : 0
        channel.eventLoop.execute {
            channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: code))
                .whenComplete { _ in channel.close(promise: nil) }
        }
    }

    /// Client disconnected: kill the child and clean up.
    private func teardown() {
        guard !terminated else { return }
        terminated = true
        closeMaster()
        if childPID > 0 { Self.hangUp(childPID) }
    }

    /// Nothing may use the number once it's closed (ioQueue only): a late
    /// chunk from the client went to whatever connection got it next.
    private func closeMaster() {
        budget?.release(pendingInbound.count)
        pendingInbound = []
        outBuffer = []
        cancelReadSource()
        resumePump = nil   // it holds the channel
        writeSource?.cancel()
        writeSource = nil
        if master >= 0 { LibC.close(master) }
        master = -1
    }

    /// SIGHUP the menu and reap it once it exits, killing it if it hasn't
    /// after `grace` seconds.
    static func hangUp(_ pid: pid_t, grace: Double = 5) {
        kill(pid, SIGHUP)
        Thread.detachNewThread {
            var status: Int32 = 0
            for _ in 0..<Int(grace * 20) {
                if waitpid(pid, &status, WNOHANG) != 0 { return }
                usleep(50_000)
            }
            kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
    }
}

// MARK: - PTY spawn

enum PTYSpawn {
    /// forkpty + execve. All C arrays are built before the fork so the child
    /// only calls execve (async-signal-safe) — the standard safe pattern in a
    /// multithreaded process.
    static func spawn(path: String, argv: [String], env: [String],
                      win: inout winsize) -> (pid_t, Int32) {
        guard let cPath = strdup(path) else { return (-1, -1) }
        var cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgv.append(nil)
        var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) }
        cEnv.append(nil)
        defer {
            free(cPath)
            for p in cArgv where p != nil { free(p) }
            for p in cEnv where p != nil { free(p) }
        }

        var master: Int32 = 0
        var w = win
        let pid = cArgv.withUnsafeBufferPointer { argvPtr in
            cEnv.withUnsafeBufferPointer { envPtr -> pid_t in
                let p = forkpty(&master, nil, nil, &w)
                if p == 0 {
                    // Child — only async-signal-safe calls until exec.
                    // Close descriptors inherited from the app (sockets, the
                    // listening fd, etc.); forkpty already wired the slave to
                    // 0/1/2. macOS has no closefrom(), so loop.
                    var fd = Int32(3)
                    let maxFD = getdtablesize()
                    while fd < maxFD { LibC.close(fd); fd += 1 }
                    // The app ignores SIGPIPE (its socket writes want EPIPE);
                    // an ignored signal survives exec, and a shell leaves it
                    // ignored for what it runs: `yes | head` never stopped.
                    signal(SIGPIPE, SIG_DFL)
                    execve(cPath, argvPtr.baseAddress!, envPtr.baseAddress!)
                    _exit(127)
                }
                return p
            }
        }
        if pid > 0 {
            // Don't leak the PTY master into any other child we might fork.
            _ = fcntl(master, F_SETFD, fcntl(master, F_GETFD) | FD_CLOEXEC)
        }
        return (pid, pid > 0 ? master : -1)
    }
}
