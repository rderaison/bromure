import AppKit
import AuthenticationServices

/// A sign-in to a cloud server in the user's browser. The return comes to
/// this app alone: the system hands `bromure-client:` to the session that
/// opened the page, whatever other app has the scheme.
@MainActor
final class CloudSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// Tests stand in for the browser.
    static var browse: ((URL) async throws -> URL)?

    private var session: ASWebAuthenticationSession?
    private var waiting: CheckedContinuation<URL, Error>?
    private var attempt = 0

    /// Throws CancellationError when the user cancels, here or there.
    func run(_ base: String) async throws -> BromureCloud.Me {
        cancel()
        let mine = attempt
        let pending = BromureCloud.Pending(base: base)
        let back = try await open(try pending.page())
        // Cancelled, or another began: a late return signs nobody in.
        guard mine == attempt else { throw CancellationError() }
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

    private func open(_ page: URL) async throws -> URL {
        if let browse = Self.browse { return try await browse(page) }
        let mine = attempt
        return try await withCheckedThrowingContinuation { k in
            waiting = k
            let s = ASWebAuthenticationSession(url: page, callbackURLScheme: BromureCloud.callbackScheme) { [weak self] url, error in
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
