import CryptoKit
import Foundation
import Security

// MARK: - Bromure Cloud: addresses, sign-in, token
//
// A cloud server hosts bromure-ac environments. People sign in to it in
// their browser (OAuth 2 authorization code with PKCE); the token it gives
// opens its API and the streams to their environments (CloudDialer.swift).
// web-client/src/core/cloud is the web and Electron client's version.

/// A sentence for the user.
struct CloudError: LocalizedError, Equatable {
    var message: String
    /// The server's code ("signed_out", "limit"…), if it gave one.
    var code = ""
    var errorDescription: String? { message }
}

enum BromureCloud {
    static let clientID = "bromure"
    static let callbackScheme = "bromure-client"
    static let redirect = "bromure-client://signin"
    static let streamProtocol = "bromure.control.v1"

    /// A server's address as its origin: https only (http for a server on
    /// this computer, for tests), nothing after the host and port.
    static func origin(_ typed: String) throws -> String {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw CloudError(message: NSLocalizedString("Enter the server's address.", comment: "cloud")) }
        if s.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) == nil { s = "https://" + s }
        guard let u = URLComponents(string: s), let host = u.host?.lowercased(), !host.isEmpty,
              host.range(of: #"^(\[[0-9a-f:.]+\]|[a-z0-9.-]+)$"#, options: .regularExpression) != nil
        else { throw CloudError(message: NSLocalizedString("That isn't a server address.", comment: "cloud")) }
        guard u.user == nil, u.password == nil else {
            throw CloudError(message: NSLocalizedString("Leave the user name and password out of the address.", comment: "cloud"))
        }
        guard u.path.isEmpty || u.path == "/", u.query == nil, u.fragment == nil else {
            throw CloudError(message: NSLocalizedString("Give only the server's address, without a path.", comment: "cloud"))
        }
        let scheme = u.scheme?.lowercased() ?? ""
        let loopback = ["127.0.0.1", "localhost", "[::1]"].contains(host)
        guard scheme == "https" || scheme == "http" && loopback else {
            throw CloudError(message: NSLocalizedString("The server must use https.", comment: "cloud"))
        }
        let port = u.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    static func url(_ base: String, _ path: String) throws -> URL {
        // What is in hosts.json is checked again: the token goes to it.
        guard try origin(base) == base, let u = URL(string: base + path) else {
            throw CloudError(message: NSLocalizedString("That isn't a server address.", comment: "cloud"))
        }
        return u
    }

    static func streamURL(_ c: CloudEnvironment) throws -> URL {
        let u = try url(c.base, "/v1/envs/\(ControlClient.encodeSegment(c.env))/stream")
        var p = URLComponents(url: u, resolvingAgainstBaseURL: false)!
        p.scheme = p.scheme == "http" ? "ws" : "wss"
        return p.url!
    }

    // MARK: Sign-in

    /// A sign-in on its way: what its return has to match.
    struct Pending: Equatable {
        let base: String
        let verifier: String
        let state: String

        init(base: String) {
            self.base = base
            verifier = BromureCloud.random()
            state = BromureCloud.random()
        }

        var challenge: String { BromureCloud.base64url(Data(SHA256.hash(data: Data(verifier.utf8)))) }

        func page() throws -> URL {
            var c = URLComponents(url: try BromureCloud.url(base, "/signin"), resolvingAgainstBaseURL: false)!
            c.queryItems = [
                .init(name: "client_id", value: BromureCloud.clientID),
                .init(name: "redirect_uri", value: BromureCloud.redirect),
                .init(name: "state", value: state),
                .init(name: "code_challenge", value: challenge),
                .init(name: "code_challenge_method", value: "S256"),
                // Someone it doesn't let in comes back too, instead of
                // staying on a page of its own.
                .init(name: "refusal", value: "return"),
            ]
            return c.url!
        }

        /// The code in a return, or nil when it isn't this sign-in's: another
        /// address, another state (a link someone made can't sign this app in
        /// to their account), or another server's (`iss`, RFC 9207).
        func code(from url: URL) -> String? { answer(url, "code") }

        /// Why the server lets nobody in, when that is this sign-in's return.
        func refusal(from url: URL) -> CloudError? {
            guard let e = answer(url, "error") else { return nil }
            let name = CloudEnvironment.serverLabel(base)
            if e == "access_denied" {
                return CloudError(message: String(format: NSLocalizedString("%@ isn't open to this account.", comment: "cloud: server"), name), code: "refused")
            }
            return CloudError(message: String(format: NSLocalizedString("%@ couldn't sign you in. Try again in a moment.", comment: "cloud: server"), name))
        }

        private func answer(_ url: URL, _ name: String) -> String? {
            guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  c.scheme?.lowercased() == BromureCloud.callbackScheme, c.host == "signin",
                  c.path.isEmpty || c.path == "/" else { return nil }
            func one(_ n: String) -> String? {
                let v = (c.queryItems ?? []).filter { $0.name == n }
                return v.count == 1 ? v[0].value : nil
            }
            guard one("state") == state, one("iss") == base, let v = one(name), !v.isEmpty else { return nil }
            return v
        }
    }

    static func random() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, b.count, &b) == errSecSuccess)
        return base64url(Data(b))
    }

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    // MARK: API

    /// Who is signed in, with their environments.
    struct Me: Equatable {
        var who = ""
        var envs: [String] = []
        /// The quota when there is no environment to ask it of.
        var quota: CloudQuota?

        init(_ j: [String: Any]) {
            let u = j["user"] as? [String: Any] ?? [:]
            who = [u["email"], u["name"]].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
            envs = (j["envs"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.filter { !$0.isEmpty }
            quota = CloudQuota(j["quota"])
        }
    }

    /// The code for a token, kept in the keychain.
    static func redeem(_ code: String, _ p: Pending, device: String, session: URLSession = http) async throws -> Me {
        let j = try await call(p.base, "POST", "/v1/auth/token", token: nil, body: [
            "code": code, "code_verifier": p.verifier, "redirect_uri": redirect, "device": device,
        ], session: session)
        guard let t = j["token"] as? String, isToken(t) else {
            throw CloudError(message: NSLocalizedString("The server didn't accept the sign-in.", comment: "cloud"))
        }
        let me = Me(j)
        let kept = CloudTokenStore.Entry(token: t, who: me.who, expires: date(j["expiresAt"]), envs: me.envs)
        guard CloudTokenStore.save(kept, for: p.base) else {
            _ = try? await call(p.base, "DELETE", "/v1/me/session", token: t, session: session)
            throw CloudError(message: NSLocalizedString("Couldn't keep the sign-in in this Mac's keychain.", comment: "cloud"))
        }
        return me
    }

    /// GET /v1/me also tells the server its user is coming: not to be polled.
    static func me(_ base: String, session: URLSession = http) async throws -> Me {
        Me(try await signedCall(base, "GET", "/v1/me", session: session))
    }

    /// What the account of an environment may use, and did.
    static func quota(_ c: CloudEnvironment, session: URLSession = http) async throws -> CloudQuota? {
        CloudQuota(try await signedCall(c.base, "GET", "/v1/envs/\(ControlClient.encodeSegment(c.env))/quota", session: session))
    }

    /// Ends the session on the server, then forgets it here whatever it said.
    static func signOut(_ base: String, session: URLSession = http) async {
        let kept = CloudTokenStore.load(base)
        CloudTokenStore.forget(base)
        if let kept { _ = try? await call(base, "DELETE", "/v1/me/session", token: kept.token, session: session) }
    }

    static func signedCall(_ base: String, _ method: String, _ path: String, session: URLSession = http) async throws -> [String: Any] {
        guard let e = CloudTokenStore.load(base), !e.isOver() else { throw signedOut }
        do { return try await call(base, method, path, token: e.token, session: session) }
        catch let err as CloudError where err.code == "signed_out" {
            CloudTokenStore.forget(base, token: e.token)
            throw err
        }
    }

    static var signedOut: CloudError {
        CloudError(message: NSLocalizedString("Signed out: sign in again.", comment: "cloud"), code: "signed_out")
    }

    static func call(_ base: String, _ method: String, _ path: String, token: String?,
                     body: [String: Any]? = nil, session: URLSession = http) async throws -> [String: Any] {
        // Longer than the cloud holds a request while its front is replaced.
        var r = URLRequest(url: try url(base, path), timeoutInterval: 60)
        r.httpMethod = method
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        var status = 0, j: [String: Any] = [:]
        let since = Date(), host = r.url?.host?.lowercased() ?? ""
        let bare = method == "GET" || host == "bromure.io" || host.hasSuffix(".bromure.io")
        while true {
            let data: Data, resp: URLResponse
            do { (data, resp) = try await session.data(for: r, delegate: NoRedirects.shared) }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw CloudError(message: String(format: NSLocalizedString("Couldn't reach %1$@: %2$@", comment: "cloud: host, reason"),
                                                 CloudEnvironment.serverLabel(base), error.localizedDescription))
            }
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            guard CloudLink.restarting(status, j, bare: bare, since: since) else { break }
            try await Task.sleep(nanoseconds: UInt64(CloudLink.restartPause * 1e9))
        }
        guard (200..<300).contains(status) else {
            if status == 401 { throw signedOut }
            throw CloudError(message: j["error"] as? String
                ?? String(format: NSLocalizedString("The server answered with an error (%d).", comment: "cloud"), status),
                code: j["code"] as? String ?? "")
        }
        return j
    }

    static let http: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// The token goes to the server that gave it and nowhere it points to.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirects()
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// What may go in a header: no spaces, no line ends.
    static func isToken(_ t: String) -> Bool {
        !t.isEmpty && t.utf8.count <= 4096 && t.utf8.allSatisfy { $0 > 32 && $0 < 127 }
    }

    static func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        // The server writes up to nine decimals; the formatter reads three.
        let whole = s.replacingOccurrences(of: #"\.[0-9]+"#, with: "", options: .regularExpression)
        return f.date(from: whole)
    }
}

// MARK: - Token at rest

/// Each server's token: an item in the data-protection keychain, readable
/// only by this app, on this Mac, after its first unlock (terminals open
/// while the screen is locked; as FatClientKeyStore). A terminal's
/// `__attach-window` process reads it here: it is never in an argument, in
/// hosts.json or in a log.
enum CloudTokenStore {
    struct Entry: Codable, Equatable {
        var token: String
        var who: String
        var expires: Date?
        /// Their environments when last asked, for the connect window.
        var envs: [String] = []
        func isOver(now: Date = Date()) -> Bool { expires.map { $0 <= now } ?? false }
    }

    private static let service = "io.bromure.agentic-coding.cloud"
    /// Tests keep tokens here instead of the user's keychain.
    static var memory: MemoryStore?
    final class MemoryStore: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        subscript(_ k: String) -> Data? {
            get { lock.withLock { items[k] } }
            set { lock.withLock { items[k] = newValue } }
        }
    }

    private static func item(_ base: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: base,
         kSecUseDataProtectionKeychain: true]
    }

    static func load(_ base: String) -> Entry? {
        let data: Data?
        if let memory { data = memory[base] } else {
            var out: AnyObject?
            let q = item(base).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
            data = SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
        }
        return data.flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
            .flatMap { BromureCloud.isToken($0.token) ? $0 : nil }
    }

    static func save(_ e: Entry, for base: String) -> Bool {
        guard let data = try? JSONEncoder().encode(e) else { return false }
        if let memory { memory[base] = data; return true }
        SecItemDelete(item(base) as CFDictionary)
        return SecItemAdd(item(base).merging([
            kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    static func note(_ me: BromureCloud.Me, for base: String) {
        guard var e = load(base), e.envs != me.envs || e.who != me.who else { return }
        e.envs = me.envs
        e.who = me.who
        _ = save(e, for: base)
    }

    /// With `token`, only while that is still the one kept: a stream refused
    /// late doesn't undo a sign-in made since.
    static func forget(_ base: String, token: String? = nil) {
        if let token, load(base)?.token != token { return }
        if let memory { memory[base] = nil } else { SecItemDelete(item(base) as CFDictionary) }
    }
}

// MARK: - What the server says of limits

/// What an account may run (Quota in the server's API). Read leniently.
/// Plans and payment are only ever mentioned with `billing`.
struct CloudQuota: Equatable {
    struct VM: Equatable, Identifiable { var id: String; var name: String }
    var billing: Bool
    var maxVMs: Int
    var running: [VM]
    var stage: String
    var manageURL: URL?
    /// Nil: hours aren't limited.
    var hours: CloudHours?
    /// Where to buy more; nil when this person can't now.
    var buyURL: URL?

    /// A page where money is spent: only bromure.io's own.
    static func ours(_ s: String) -> URL? {
        guard let u = URL(string: s), u.scheme == "https", u.user == nil, u.port == nil, let host = u.host?.lowercased(),
              host == "bromure.io" || host.hasSuffix(".bromure.io") else { return nil }
        return u
    }

    init?(_ v: Any?) {
        guard let o = v as? [String: Any], !o.isEmpty else { return nil }
        billing = o["billing"] as? Bool == true
        maxVMs = max(0, o["maxVMs"] as? Int ?? 0)
        running = (o["running"] as? [[String: Any]] ?? []).compactMap { r in
            guard let id = r["id"] as? String, !id.isEmpty else { return nil }
            let n = r["name"] as? String ?? ""
            return VM(id: id, name: n.isEmpty ? id : n)
        }
        stage = o["stage"] as? String ?? "active"
        hours = CloudHours.read(o)
        buyURL = billing ? (o["buyURL"] as? String).flatMap(Self.ours) : nil
        manageURL = billing ? (o["manageURL"] as? String).flatMap(Self.ours) : nil
    }
}

/// An answer of the cloud server's own, before the environment's bromure-ac.
enum CloudAnswer: Equatable {
    /// No server is up for the environment yet: ask again, which is also what
    /// keeps the start wanted. `ready` is an estimate.
    case starting(ready: Date?)
    /// Every server is full.
    case busy(String)
    /// `limit`, `unpaid` or `blocked`.
    case refused(code: String, message: String, quota: CloudQuota?)

    init?(status: Int, json: [String: Any], now: Date = Date()) {
        let code = json["code"] as? String ?? ""
        let said = json["error"] as? String ?? ""
        switch (status, code) {
        case (503, "starting"):
            let left = (json["details"] as? [String: Any])?["seconds"] as? Double
            self = .starting(ready: left.map { now.addingTimeInterval(min(max($0, 0), 3600)) })
        case (507, "no_capacity"): self = .busy(said)
        case (400..<500, "limit"), (400..<500, "unpaid"), (400..<500, "blocked"):
            self = .refused(code: code, message: said, quota: CloudQuota(json["details"]))
        default: return nil
        }
    }

    static func estimate(_ ready: Date?, now: Date = Date()) -> String {
        guard let ready else { return NSLocalizedString("A minute or two.", comment: "cloud: a server is starting") }
        let left = ready.timeIntervalSince(now)
        if left <= 10 { return NSLocalizedString("Any moment now.", comment: "cloud: a server is starting") }
        if left < 45 { return NSLocalizedString("Less than a minute.", comment: "cloud: a server is starting") }
        if left < 90 { return NSLocalizedString("About a minute.", comment: "cloud: a server is starting") }
        return String(format: NSLocalizedString("About %d minutes.", comment: "cloud: a server is starting"), Int((left / 60).rounded()))
    }

    /// The headline and what goes under it.
    var text: (title: String, detail: String) {
        switch self {
        case .starting(let ready):
            return (NSLocalizedString("Starting your cloud environment…", comment: "cloud"), Self.estimate(ready))
        case .busy:
            return (NSLocalizedString("All servers are busy", comment: "cloud"),
                    NSLocalizedString("Try again in a few minutes.", comment: "cloud"))
        case .refused("limit", _, let q):
            let title: String
            switch (q?.maxVMs ?? 0, q?.billing == true) {
            case (0, _): title = NSLocalizedString("You're running all the VMs you can", comment: "cloud")
            case (1, true): title = NSLocalizedString("Your plan runs one VM at once", comment: "cloud")
            case (1, false): title = NSLocalizedString("You can run one VM at once", comment: "cloud")
            case (let n, true): title = String(format: NSLocalizedString("Your plan runs %d VMs at once", comment: "cloud"), n)
            case (let n, false): title = String(format: NSLocalizedString("You can run %d VMs at once", comment: "cloud"), n)
            }
            let names = (q?.running ?? []).map(\.name).joined(separator: ", ")
            let free = NSLocalizedString("Suspend one to free a slot.", comment: "cloud")
            return (title, names.isEmpty ? free
                : String(format: NSLocalizedString("Running: %@.", comment: "cloud: VM names"), names) + " " + free)
        case .refused("unpaid", _, let q) where q?.billing == true:
            return (q?.stage == "none" ? NSLocalizedString("Choose a plan to start", comment: "cloud")
                                       : NSLocalizedString("Your subscription needs payment", comment: "cloud"), "")
        // Without billing there is nothing to pay: access is off.
        case .refused:
            return (NSLocalizedString("Your access is turned off", comment: "cloud"),
                    NSLocalizedString("Ask whoever runs this server.", comment: "cloud"))
        }
    }
}
