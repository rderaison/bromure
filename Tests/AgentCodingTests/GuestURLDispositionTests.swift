import Foundation
import Testing
@testable import bromure_ac

/// Finding (CWE-918): "Guest URL gate permits private-network browser
/// requests through DNS names and redirects". The gate read only the URL's
/// spelling and let every public-looking name through, and the host opened
/// it unasked: a guest's `http://rebind.attacker.example/` resolving to
/// 127.0.0.1 or the LAN, or a public page redirecting to 192.168.1.1, sent
/// the user's browser there. Now only an agent's own sign-in page opens by
/// itself; any other public page waits for the user.
@Suite("Guest URLs: sign-in pages open, other pages ask, local ones never")
struct GuestURLDispositionTests {
    private static func src(_ p: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8)
    }

    private static func d(_ s: String) -> GuestURLGate.Disposition {
        GuestURLGate.disposition(for: URL(string: s)!)
    }

    @Test("an agent's sign-in page opens without asking")
    func signInPagesOpen() {
        let id = AgentScreen.claudeClientID
        for s in ["https://claude.ai/oauth/authorize?client_id=\(id)&redirect_uri=http%3A%2F%2Flocalhost%3A54545%2Fcallback",
                  "https://claude.com/cai/oauth/authorize?code=true&client_id=\(id)"
                    + "&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&state=s",
                  "https://auth.openai.com/codex/device",
                  "https://auth.kimi.ai/device"] {
            #expect(Self.d(s) == .open, "\(s)")
        }
    }

    /// Finding CWE-345, "Unbound Nous device code bypasses guest URL
    /// confirmation": a device page carrying its code approves whichever
    /// device printed it -- from a guest, maybe an attacker's own login.
    @Test("a device page carrying its code opens unasked only for the sign-in Bromure is waiting on")
    func prefilledDeviceCodes() {
        let nous = "https://portal.nousresearch.com/manage-subscription?user_code=84RM-5NER"
        let grok = "https://accounts.x.ai/oauth2/device?user_code=QZQD-KPB5"
        let kimi = "https://auth.kimi.ai/device?code=AB12-CD34"
        for s in [nous, grok, kimi] {
            #expect(AgentScreen.prefillsDeviceCode(s), "\(s)")
            #expect(Self.d(s) == .ask, "unbound: \(s)")
        }
        func bound(_ s: String, _ agent: String) -> GuestURLGate.Disposition {
            GuestURLGate.disposition(for: URL(string: s)!, signInFor: agent)
        }
        #expect(bound(nous, "hermes") == .open)
        #expect(bound(grok, "grok") == .open)
        #expect(bound(kimi, "kimi") == .open)
        // Another agent's sign-in in flight doesn't vouch for it.
        #expect(bound(nous, "codex") == .ask)
        #expect(bound(grok, "hermes") == .ask)
        // A device page with no code shows a form for the one the agent
        // printed: it opens as before, and an authorize page is unaffected.
        #expect(!AgentScreen.prefillsDeviceCode("https://auth.openai.com/codex/device"))
        #expect(Self.d("https://auth.openai.com/codex/device") == .open)
        #expect(!AgentScreen.prefillsDeviceCode("https://claude.ai/oauth/authorize?client_id=\(AgentScreen.claudeClientID)"
                                                + "&redirect_uri=http%3A%2F%2Flocalhost%3A1%2Fcb"))
        // A local host is still refused, bound or not.
        #expect(bound("http://127.0.0.1/manage-subscription?user_code=X", "hermes") == .refuse)
    }

    @Test("each Bromure-started sign-in binds its page to its agent; a card read off the terminal asks")
    func signInsBindTheirAgent() throws {
        let ac = try Self.src("Sources/AgentCoding/BromureAC.swift")
        #expect(ac.contains("let waiting = self.proxySignIns[pid].flatMap { $0.finished ? nil : $0.provider.rawValue }"))
        #expect(ac.contains("Self.openGuestRelayedURL(url, workspace: self.profile(for: pid)?.name, signInFor: waiting)"))
        let reg = try Self.src("Sources/AgentCoding/ClaudeRegistrationCoordinator.swift")
        #expect(reg.contains("url, signInFor: self.claudeRegistration.flatMap { $0.finished ? nil : $0.provider.rawValue })"))
        let wizard = try Self.src("Sources/AgentCoding/OnboardingWizard.swift")
        #expect(wizard.contains("ACAppDelegate.openGuestRelayedURL(u, signInFor: signIn.provider.rawValue)"))
        let card = try Self.src("Sources/AgentCoding/BeautifiedSessionView.swift")
        let fn = try #require(card.range(of: "func openLoginURL() {"))
        #expect(card[fn.upperBound...].prefix(700).contains(
            "if AgentScreen.prefillsDeviceCode(s) {\n            ACAppDelegate.openGuestRelayedURL(url)\n            return\n        }"))
        let fc = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(fc.contains("self.adoptRegistrationReply(run: resp?.json[\"registration\"] as? String, provider: provider, request: request)"))
    }

    @Test("any other public page asks: a name can resolve to the LAN, a page redirect there")
    func otherPagesAsk() {
        let id = AgentScreen.claudeClientID
        for s in ["http://rebind.attacker.example/admin/reboot",            // resolves to 127.0.0.1 / 192.168.x
                  "https://public.example/r?to=http%3A%2F%2F192.168.1.1%2F",  // redirects to the LAN
                  "https://github.com/rderaison/bromure",                      // an ordinary link
                  "https://8.8.8.8/",
                  // Look-alikes of a sign-in page.
                  "https://claude.ai.evil.example/oauth/authorize?client_id=\(id)",
                  "http://claude.ai/oauth/authorize?client_id=\(id)&redirect_uri=http%3A%2F%2Flocalhost%3A1%2F",
                  "https://claude.ai/oauth/authorize?client_id=\(id)&redirect_uri=https%3A%2F%2Fattacker.example%2Fcb",
                  "https://claude.ai/oauth/authorize?client_id=attacker&redirect_uri=http%3A%2F%2Flocalhost%3A1%2F"] {
            #expect(Self.d(s) == .ask, "\(s)")
        }
    }

    @Test("a local or private host never opens, asked or not")
    func localRefused() {
        for s in ["http://127.0.0.1:8080/", "http://localhost/", "http://192.168.1.1/", "http://[::1]/",
                  "http://printer.local/", "http://0x7f000001/", "mailto:a@b.com", "file:///etc/passwd"] {
            #expect(Self.d(s) == .refuse, "\(s)")
        }
    }

    /// Finding (CWE-451): "Guest link confirmation can hide the destination
    /// host". A long, trusted-looking user name pushed the real host past
    /// the 400 characters the ask showed; "Open in Browser" opened it.
    @Test("a page carrying a user name or password never opens; the ask shows the host in full")
    @MainActor func credentialsRefusedHostShown() {
        for s in ["https://accounts.google.com" + String(repeating: "x", count: 500) + "@evil.example/",
                  "https://user@example.com/", "https://user:pw@example.com/", "https://:pw@example.com/"] {
            #expect(Self.d(s) == .refuse, "\(s.prefix(40))")
            #expect(GuestURLGate.relayedDisposition(for: URL(string: s)!) == .refuse)
        }
        let host = "https://" + (0..<4).map { String(repeating: String($0), count: 55) }.joined(separator: ".") + ".evil.example:8443"
        #expect(Self.d(host + "/") == .ask)
        // A name longer than DNS allows isn't asked about at all.
        #expect(Self.d("https://" + String(repeating: "a.", count: 130) + "evil.example/") == .refuse)
        // Finding CWE-193, "Guest links silently discard maximum-length DNS
        // names with a trailing dot": the optional root dot isn't part of the 253.
        let longest = ["a", "b", "c"].map { String(repeating: $0, count: 63) }.joined(separator: ".")
            + "." + String(repeating: "d", count: 57) + ".com"
        #expect(longest.count == 253)
        #expect(Self.d("https://" + longest + "/") == .ask)
        #expect(Self.d("https://" + longest + "./") == .ask)
        #expect(Self.d("https://" + longest + "s/") == .refuse)
        #expect(Self.d("https://" + longest + "s./") == .refuse)
        #expect(GuestURLGate.shownInAsk("https://e.com\\" + String(repeating: "q", count: 500)) == "https://e.com\\" + String(repeating: "q", count: 399) + "…")
        let shown = GuestURLGate.shownInAsk(host + "/" + String(repeating: "p", count: 600) + "?q=1")
        #expect(shown == host + "/" + String(repeating: "p", count: 399) + "…")
        #expect(GuestURLGate.shownInAsk(host) == host)
        #expect(GuestURLGate.shownInAsk("https://e.com/short") == "https://e.com/short")
        #expect(GuestURLGate.shownInAsk("https://e.com?" + String(repeating: "q", count: 500)) == "https://e.com?" + String(repeating: "q", count: 399) + "…")
        let alert = ACAppDelegate.guestURLOpenAlert(URL(string: host + "/x")!, workspace: "W")
        #expect(alert.informativeText.contains(host + "/x"))
    }

    @Test("a page that isn't a web page never opens, even on a public host")
    func otherSchemesRefused() {
        for s in ["smb://public.example/share", "ftp://public.example/f", "slack://public.example/open",
                  "vnc://8.8.8.8", "ssh://github.com", "afp://public.example/vol"] {
            #expect(Self.d(s) == .refuse, "\(s)")
        }
        #expect(Self.d("HTTPS://github.com/") == .ask)
    }

    @Test("every guest-URL hand-off goes through the disposition")
    func handOffsUseIt() throws {
        let ac = try Self.src("Sources/AgentCoding/BromureAC.swift")
        let fn = try #require(ac.range(of: "static func openGuestRelayedURL(_ url: URL, workspace: String? = nil, signInFor: String? = nil) {"))
        let body = ac[fn.upperBound...].prefix(700)
        #expect(body.contains("switch GuestURLGate.disposition(for: url, signInFor: signInFor) {"))
        #expect(body.contains("case .ask:\n            askBeforeOpeningGuestURL(url, workspace: workspace)"))
        // The fat client (Mac and iOS) opens a published sign-in URL only when
        // it is one: no ask there, the VM terminal still shows the URL.
        let fc = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(fc.contains("guard GuestURLGate.disposition(for: url, signInFor: signInFor(pendingRegistration: reg)) == .open else {"))
        #expect(fc.contains("guard case .open(let url) = page else { return }"))
        #expect(!fc.contains("GuestURLGate.opensInRealBrowser(url)"))
    }

    @Test("the prompt is in every locale")
    func localized() throws {
        for loc in ["en", "fr", "de", "es", "pt", "ja", "zh-Hans", "zh-Hant"] {
            let s = try Self.src("Sources/AgentCoding/\(loc).lproj/Localizable.strings")
            for key in ["Open a Page from the Workspace?", "Open in Browser",
                        "Something in “%1$@” wants to open this page in your browser:",
                        "Something in a workspace wants to open this page in your browser:"] {
                #expect(s.contains("\n\"\(key)"), "\(loc): \(key)")
            }
        }
    }
}
