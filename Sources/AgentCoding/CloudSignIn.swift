import AppKit
import AuthenticationServices

/// A page in the user's browser that comes back with an address. It comes to
/// this app alone: the system hands the scheme to the session that opened
/// the page, whatever other app has it. The browser's own cookies: who is
/// signed in there isn't asked again.
@MainActor
final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var waiting: CheckedContinuation<URL, Error>?
    private var attempt = 0

    func cancel() {
        attempt += 1
        session?.cancel()
        done(.failure(CancellationError()))
    }

    /// The first word on the page that is open: cancelling it here doesn't
    /// have the system say so.
    private func done(_ r: Result<URL, Error>) {
        session = nil
        let k = waiting
        waiting = nil
        k?.resume(with: r)
    }

    /// Throws CancellationError when the user cancels, here or there.
    func open(_ page: URL, scheme: String) async throws -> URL {
        cancel()
        let mine = attempt
        return try await withCheckedThrowingContinuation { k in
            waiting = k
            let s = ASWebAuthenticationSession(url: page, callbackURLScheme: scheme) { [weak self] url, error in
                let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
                let r: Result<URL, Error> = url.map { .success($0) }
                    ?? .failure(cancelled ? CancellationError() : error ?? CancellationError())
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.attempt == mine { self?.done(r) } } }
            }
            s.presentationContextProvider = self
            session = s
            if !s.start() {
                done(.failure(CloudError(message: NSLocalizedString("Couldn't open the sign-in page.", comment: "cloud"))))
            }
        }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
    }
}

/// A sign-in to a cloud server.
@MainActor
final class CloudSignIn {
    /// Tests stand in for the browser.
    static var browse: ((URL) async throws -> URL)?

    private let browser = BrowserSignIn()
    private var attempt = 0
    private(set) var cancelledHere = false

    /// Throws CancellationError when the user cancels, here or there.
    func run(_ base: String) async throws -> BromureCloud.Me {
        cancel()
        cancelledHere = false
        let mine = attempt
        let pending = BromureCloud.Pending(base: base)
        let back = try await open(try pending.page())
        // Cancelled, or another began: a late return signs nobody in.
        guard mine == attempt else { throw CancellationError() }
        if let no = pending.refusal(from: back) { throw no }
        guard let code = pending.code(from: back) else {
            throw CloudError(message: NSLocalizedString("That sign-in didn't come from this app: try again.", comment: "cloud"))
        }
        let me = try await BromureCloud.redeem(code, pending, device: Host.current().localizedName ?? "Mac")
        guard mine == attempt else {
            await BromureCloud.signOut(base)
            throw CancellationError()
        }
        return me
    }

    func cancel() {
        attempt += 1
        cancelledHere = true
        browser.cancel()
    }

    private func open(_ page: URL) async throws -> URL {
        if let browse = Self.browse { return try await browse(page) }
        return try await browser.open(page, scheme: BromureCloud.callbackScheme)
    }
}

// MARK: - One sign-in for both

/// "Sign in with bromure.io" in the connect window: this Mac's enrollment,
/// then the cloud's own sign-in, which finds the browser signed in already.
/// Two tokens all the same: the enrollment's says which Mac this is, not who
/// is at it, and opens nothing in the cloud.
@MainActor
@Observable
final class AccountSignIn {
    static let shared = AccountSignIn()

    private(set) var running = false
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private let browser = BrowserSignIn()
    @ObservationIgnored private let clouds: CloudServers
    /// This Mac's enrollment, and how to get it: whether it was got.
    @ObservationIgnored private let enrolled: @MainActor () -> Bool
    @ObservationIgnored private let enroll: @MainActor (BrowserSignIn) async -> Bool

    init(clouds: CloudServers = .shared,
         enrolled: @escaping @MainActor () -> Bool = { P2PEnrollmentCoordinator.shared.signedIn },
         enroll: @escaping @MainActor (BrowserSignIn) async -> Bool = { b in
             await P2PEnrollmentCoordinator.shared.signIn { try await b.open($0, scheme: "bromure") }
         }) {
        self.clouds = clouds
        self.enrolled = enrolled
        self.enroll = enroll
    }

    /// The steps that are missing. The cloud's comes only after the first
    /// went well; what it answers takes nothing back from the first.
    func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        attempt += 1
        let mine = attempt
        if !enrolled() {
            // Enrolled by a link that came to the app instead: the page has
            // nothing left to do.
            let seen = NotificationCenter.default.addObserver(forName: .p2pIdentityChanged, object: nil, queue: .main) { [browser] _ in
                MainActor.assumeIsolated { browser.cancel() }
            }
            defer { NotificationCenter.default.removeObserver(seen) }
            guard await enroll(browser), mine == attempt else { return }
        }
        let base = CloudEnvironment.bromure
        switch clouds.servers.first(where: { $0.base == base })?.status {
        case .signedOut, .refused: await clouds.signIn(base)
        default: break
        }
    }

    /// Cancelled between the two, the Mac stays enrolled.
    func cancel() {
        guard running else { return }
        attempt += 1
        browser.cancel()
        clouds.cancelSignIn(CloudEnvironment.bromure)
    }
}
