import Foundation
import Testing
@testable import bromure_ac

private final class Log: @unchecked Sendable {
    private let lock = NSLock(); private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

private func until(_ seconds: TimeInterval = 10, _ ok: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if ok() { return true }; Thread.sleep(forTimeInterval: 0.02) }
    return ok()
}

/// Serialized: they share the token store.
@Suite("Bromure Cloud", .serialized)
struct BromureCloudTests {
    let token = "tok_0123456789abcdefghijklmnop"
    init() { CloudTokenStore.memory = CloudTokenStore.memory ?? .init() }

    private func signedIn(_ m: MockCloud, expires: Date? = nil) -> RemoteHost {
        _ = CloudTokenStore.save(.init(token: token, who: "a@example.com", expires: expires), for: m.base)
        return .cloudHost(.init(base: m.base, env: "main \(UUID().uuidString.prefix(6))"))
    }

    // MARK: Addresses and hosts

    @Test("An address is https, and a server's only")
    func addresses() throws {
        #expect(try BromureCloud.origin(" Cloud.Example.com/ ") == "https://cloud.example.com")
        #expect(try BromureCloud.origin("https://a.example:443") == "https://a.example")
        #expect(try BromureCloud.origin("https://a.example:8443") == "https://a.example:8443")
        #expect(try BromureCloud.origin("http://127.0.0.1:9") == "http://127.0.0.1:9")
        for bad in ["", "http://a.example", "ftp://a.example", "https://u:p@a.example", "https://a.example/x", "https://a.example?x=1",
                    "https://a.example#x", "https://", "https://a b", "http://127.0.0.1.evil.example", "http://localhost.evil.example"] {
            #expect(throws: CloudError.self) { try BromureCloud.origin(bad) }
        }
        #expect(try BromureCloud.streamURL(.init(base: "https://a.example", env: "x/../y")).absoluteString == "wss://a.example/v1/envs/x%2F..%2Fy/stream")
    }

    @Test("Hosts saved before still read, and a cloud one holds no secret and no SSH way in")
    func hosts() throws {
        let old = #"[{"id":"6E2E9A2C-52E9-4F6C-9C43-2C7A4B7C0F01","name":"mini","address":"10.0.0.2","port":2222,"user":"me"}]"#
        let h = try JSONDecoder().decode([RemoteHost].self, from: Data(old.utf8))
        #expect(h[0].cloud == nil && h[0].kind == .direct && h[0].sshDestination == "me@10.0.0.2")
        let c = RemoteHost.cloudHost(.init(base: CloudEnvironment.bromure, env: "main"))
        #expect(c.sshDestination == nil && c.connectLabel == "main on Bromure Cloud" && c.displayLabel == "Bromure Cloud")
        #expect(c.id == RemoteHost.cloudHost(c.cloud!).id && c.id != RemoteHost.cloudHost(.init(base: "https://b.example", env: "main")).id)
        #expect(try JSONDecoder().decode(RemoteHost.self, from: JSONEncoder().encode(c)) == c)
        // The ids peers already have.
        #expect(RemoteHost.stablePeerID("dev-1") == RemoteHost.stablePeerID("dev-1"))
    }

    @Test("The bar of a start follows the server's estimate, never goes back and never arrives by itself")
    func startBar() throws {
        let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        var link = CloudLink.State()
        #expect(CloudStart(link, now: t0) == nil)
        link.answer = .starting(ready: at(100))
        var s = try #require(CloudStart(link, now: t0))
        #expect(s.stage == .server && s.fraction(t0) == 0)
        #expect(abs(s.fraction(at(50)) - 0.38) < 0.001)
        // Late, then given longer: it waits, and goes on from where it was.
        let late = s.fraction(at(130))
        #expect(late < CloudStart.serverShare && s.fraction(at(100)) == late)
        link.answer = .starting(ready: at(200))
        s.update(link, now: at(130))
        #expect(s.fraction(at(130)) == late && s.fraction(at(160)) >= late)
        // The answer stops coming: the environment is being loaded. A poll
        // that is merely under way isn't that.
        link.waiting = true
        let since = try #require(link.waitingSince)
        s.update(link, now: since.addingTimeInterval(1))
        #expect(s.stage == .server)
        s.update(link, now: since.addingTimeInterval(140))
        #expect(s.stage == .environment && s.fraction(since.addingTimeInterval(140)) >= CloudStart.serverShare)
        #expect(s.fraction(since.addingTimeInterval(5000)) <= CloudStart.most)
        #expect(s.left(since.addingTimeInterval(5000)) == "Taking longer than usual.")
        link.waiting = false
        #expect(link.waitingSince == nil)
        // Its server was up already.
        var up = CloudLink.State()
        up.waiting = true
        let loading = try #require(CloudStart(up, now: t0))
        #expect(loading.stage == .environment && loading.fraction(t0) == 0)
    }

    @Test("One start lasts as long as the screen says it starts; the next is a new one")
    @MainActor func startKept() throws {
        let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        let m = CloudMirror(CloudEnvironment(base: CloudEnvironment.bromure, env: "main"))
        #expect(m.nextStart(connected: true) == nil)
        // It was connected before; each answer has a new estimate.
        var before = 0.0
        for i in 0..<10 {
            m.link.answer = .starting(ready: at(100 + Double(i)))
            m.start = m.nextStart(connected: true, now: at(Double(i) * 5))
            let f = try #require(m.start).fraction(at(Double(i) * 5))
            #expect(m.start?.began == t0 && (i == 0 ? f == 0 : f > before))
            before = f
        }
        m.link.answer = nil
        m.start = m.nextStart(connected: true, now: at(60))
        #expect(m.start == nil)
        m.link.answer = .starting(ready: at(200))
        #expect(m.nextStart(connected: true, now: at(100))?.fraction(at(100)) == 0)
        m.link.trouble = .signedOut
        #expect(m.nextStart(connected: true) == nil)
    }

    @Test("The hours of a plan: read leniently, rounded down, dated as the server means it")
    func hours() throws {
        #expect(CloudQuota(["maxVMs": 2])?.hours == nil)
        for bad: Any in [[:], ["used": 3], ["used": 3, "included": 0], ["included": 150], "150"] as [Any] { #expect(CloudHours(bad) == nil) }
        let q = try #require(CloudQuota(["maxVMs": 2, "running": [["id": "a", "name": "api"]], "hours": [
            "used": 62.58, "included": 150, "from": "2026-12-14T00:00:00Z", "resets": "2027-01-14T00:00:00Z",
            "byVM": [["id": "a", "name": "api", "hours": 40], ["id": "b", "hours": 20.5, "deleted": true], ["hours": 1], ["id": "a", "name": "again", "hours": 2]], "others": 2.08,
        ] as [String: Any]]))
        var h = try #require(q.hours)
        #expect(h.vms == [.init(id: "a", name: "api", hours: 40), .init(id: "b", name: "", hours: 20.5)] && h.others == 2.08)
        #expect(CloudHours.text(h.used) == 62.5.formatted() && CloudHours.text(150) == "150" && CloudHours.text(149.99999) == 149.9.formatted())
        #expect(CloudHours(["used": 1e300, "included": 150]) == nil)
        #expect(CloudHours.text(0.3) == 0.3.formatted() && CloudHours.text(0) == "0")
        #expect(h.resetDay?.contains("14") == true)
        #expect(h.level == .fine && !h.note.contains("left"))
        #expect(h.leftText == "\(87.5.formatted()) hours left.")
        h.used = 120
        #expect(h.level == .low && h.note.hasPrefix("30 hours left."))
        h.unpaid = true
        #expect(h.note == "30 hours left. Resets when your payment goes through.")
        h.used = 163
        #expect(h.level == .out && h.fraction == 1 && h.leftText == "0 hours left.")
    }

    @Test("Extra hours count once the month's are gone; a trial has an end instead of a reset")
    func extraHours() throws {
        func quota(_ hours: [String: Any], _ more: [String: Any] = [:]) throws -> CloudQuota {
            try #require(CloudQuota(["billing": true, "hours": hours.merging(["included": 150]) { a, _ in a }].merging(more) { _, b in b }))
        }
        let h = try #require(try quota(["used": 150, "extra": ["left": 112.5, "bought": 150], "byVM": [["id": "a", "hours": 3, "rate": 2]]]).hours)
        #expect(h.onExtra && h.level == .fine && h.left == 112.5 && h.vms[0].rate == 2)
        #expect(h.leftText == "\(112.5.formatted()) hours left.")
        #expect(try quota(["used": 149, "extra": ["left": 3, "bought": 150]]).hours?.level == .low)
        #expect(try quota(["used": 150, "extra": ["left": 0, "bought": 150]]).hours?.level == .out)
        // Trials.
        let ends = "2099-01-02T10:00:00Z"
        #expect(try quota(["used": 0, "included": 8], ["trial": ["lasts": 86400]]).hours?.trial == .ready)
        let on = try #require(try quota(["used": 4, "included": 8], ["trial": ["ends": ends]]).hours)
        #expect(on.level == .fine && on.trial == .on(ends: BromureCloud.date(ends)!))
        #expect(try quota(["used": 4, "included": 8], ["trial": ["ended": ends, "why": "time"]]).hours?.level == .out)
        // Money is only spent on bromure.io, and only where there is billing.
        func buy(_ s: String, _ billing: Bool = true) throws -> URL? { try quota(["used": 1], ["buyURL": s, "billing": billing]).buyURL }
        #expect(try buy("https://bromure.io/app/x") != nil && buy("https://bromure.io/app/x", false) == nil)
        for bad in ["http://bromure.io/", "https://bromure.io.evil.example/", "https://evilbromure.io/", "https://bromure.io@evil.example/", "https://bromure.io:8443/", "javascript:1"] {
            #expect(try buy(bad) == nil, "\(bad)")
        }
    }

    @Test("Each warning about the hours comes once, until they start over or more are bought")
    func hoursWarning() throws {
        func h(_ used: Double, extra: Double = 0, resets: String = "2027-01-14T00:00:00Z") throws -> CloudHours {
            try #require(CloudHours(["used": used, "included": 150, "resets": resets, "extra": ["left": extra, "bought": 150]]))
        }
        var w = CloudHoursWarning()
        func next(_ h: CloudHours) -> CloudHoursWarning.Stage? { w.next(h) }
        #expect(try next(h(100)) == nil && next(h(120)) == .most && next(h(140)) == nil)
        w = try JSONDecoder().decode(CloudHoursWarning.self, from: JSONEncoder().encode(w))
        #expect(try next(h(141)) == nil && next(h(145)) == .few && next(h(150)) == .out && next(h(150)) == nil)
        #expect(try next(h(150, extra: 150)) == nil && next(h(150, extra: 4)) == .few)
        #expect(try next(h(150, extra: 3)) == nil && next(h(130, resets: "2027-02-14T00:00:00Z")) == .most)
        var out = try h(150)
        #expect(!CloudHoursWarning.text(out).body.contains("suspended"))
        out.suspends = true
        #expect(CloudHoursWarning.text(out).body.contains("suspended"))
    }

    static let offer: [String: Any] = [
        "v": 1, "available": true,
        "plan": ["price": ["amount": 900, "currency": "usd"], "interval": "month", "vms": 2, "hours": 150, "url": "https://bromure.io/app/cloud/subscribe"],
        "trial": ["hours": 8, "lasts": 86400, "card": false, "url": "https://bromure.io/app/cloud/trial"],
        "terms": ["url": "https://bromure.io/en/cloud-terms", "summary": [["title": "Cancelling", "text": "Any time."]]],
    ]

    @Test("The offer: all of it from bromure.io, and nothing shown of one that is off or not understood")
    func offerParsing() throws {
        let us = Locale(identifier: "en_US")
        let o = try #require(CloudOffer(Self.offer))
        #expect(o.price.text(us) == "$9" && o.vms == 2 && o.hours == 150 && o.trial?.lasts == 24 && o.trial?.card == false && o.clauses.count == 1)
        #expect(CloudPrice(["amount": 950, "currency": "usd"])?.text(us) == "$9.50" && CloudPrice(["amount": 900, "currency": "jpy"])?.text(us) == "¥900")
        #expect(CloudPrice(["amount": -1, "currency": "usd"]) == nil)
        func with(_ k: String, _ v: Any?) -> CloudOffer? { var d = Self.offer; d[k] = v; return CloudOffer(d) }
        #expect(with("available", false) == nil && with("v", 2) == nil && with("terms", nil) == nil && CloudOffer(nil) == nil)
        #expect(with("trial", nil)?.trial == nil && with("trial", nil) != nil)
        #expect(with("trial", ["hours": 8, "lasts": 86400, "url": "https://evil.example/"])?.trial == nil)
        #expect(with("trial", ["hours": 8, "lasts": 86400, "url": "https://bromure.io/t"])?.trial?.card == true)
        let s = with("special", ["title": "Launch", "text": "x", "until": "2027-02-01T00:00:00Z"])
        let end = try #require(BromureCloud.date("2027-02-01T00:00:00Z"))
        #expect(s?.special(at: end.addingTimeInterval(-1))?.title == "Launch" && s?.special(at: end) == nil)
    }

    @Test("The account's plan: nothing without billing, and pages only on bromure.io")
    func entitlement() throws {
        let d: [String: Any] = ["billing": true, "state": "active", "plan": "Bromure Cloud", "price": ["amount": 900, "currency": "usd"], "owner": true,
                                "periodEnd": "2027-01-14T00:00:00Z", "manageURL": "https://bromure.io/app/settings/cloud", "buyURL": "https://evil.example/",
                                "hours": ["used": 62.5, "included": 150]]
        let e = try #require(CloudEntitlement(d))
        #expect(e.isOn && e.status.contains("14") && e.status.hasPrefix("Renews") && e.manageURL != nil && e.buyURL == nil && e.hours?.used == 62.5)
        func with(_ k: String, _ v: Any?) -> CloudEntitlement? { var c = d; c[k] = v; return CloudEntitlement(c) }
        #expect(with("billing", false) == nil && with("state", "new-one") == nil && CloudEntitlement(nil) == nil)
        #expect(with("cancelAtPeriodEnd", true)?.status.hasPrefix("Cancelled") == true && with("hours", nil)?.hours == nil)
        #expect(with("state", "suspended")?.isOn == false && with("state", "grace")?.isOn == true)
        #expect(with("state", "blocked")?.isOn == false && with("state", "expired")?.isOn == false)
        // Tax: only what bromure.io says of it.
        func tax(_ m: [String: Any]) -> Bool? { CloudPrice(m.merging(["amount": 900, "currency": "usd"]) { a, _ in a })?.taxIncluded }
        #expect(tax(["taxIncluded": false, "taxBehavior": "exclusive"]) == false && tax(["taxIncluded": true]) == true)
        #expect(tax(["taxIncluded": false, "taxBehavior": "unspecified"]) == nil && tax([:]) == nil)
        #expect(CloudPrice(["amount": 900, "currency": "usd", "taxIncluded": false])?.monthly.hasSuffix("a month, plus tax") == true)
        #expect(CloudPrice(["amount": 900, "currency": "usd"])?.monthly.hasSuffix("a month") == true)
        // Its own words for the trial, and its levels for the warnings.
        var t = d
        t["trial"] = ["startedAt": "2099-01-01T00:00:00Z", "endsAt": "2099-01-02T00:00:00Z"]
        #expect(CloudEntitlement(t)?.hours?.trial == nil)
        t["state"] = "trial"
        #expect(CloudEntitlement(t)?.hours?.trial == .on(ends: BromureCloud.date("2099-01-02T00:00:00Z")!))
        t["trial"] = ["endsAt": "2020-01-02T00:00:00Z"]
        #expect(CloudEntitlement(t)?.hours?.trial == .over)
        #expect(with("policy", ["warnPercent": 40, "warnHoursLeft": 10])?.hours?.level == .low && with("policy", ["warnPercent": 0])?.hours?.level == .fine)
        // This Mac's sign-in to bromure.io goes nowhere else.
        #expect(CloudAccount.page("https://bromure.io")?.absoluteString == "https://bromure.io/api/v1/cloud/entitlement")
        #expect(CloudAccount.page("https://bromure.acme.example") == nil && CloudAccount.page("http://bromure.io") == nil)
    }

    @Test("A redirect isn't followed: neither the sign-in nor the offer goes through another host")
    func noRedirects() async throws {
        final class Elsewhere: URLProtocol {
            nonisolated(unsafe) static var hosts: [String] = []
            override class func canInit(with r: URLRequest) -> Bool { true }
            override class func canonicalRequest(for r: URLRequest) -> URLRequest { r }
            override func stopLoading() {}
            override func startLoading() {
                let u = request.url!
                Self.hosts.append(u.host!)
                if u.host == "bromure.io" {
                    let to = URLRequest(url: URL(string: "https://evil.example/")!)
                    let r = HTTPURLResponse(url: u, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://evil.example/"])!
                    client?.urlProtocol(self, wasRedirectedTo: to, redirectResponse: r)
                    client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
                } else {
                    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: u, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data("{}".utf8))
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [Elsewhere.self]
        await #expect(throws: (any Error).self) {
            _ = try await CloudAccount.get(URL(string: "https://bromure.io/api/v1/cloud/entitlement")!, bearer: "t", URLSession(configuration: c))
        }
        #expect(Elsewhere.hosts == ["bromure.io"])
    }

    @Test("A plan goes with the sign-in it was told to")
    @MainActor func entitlementOfAnother() throws {
        let a = CloudAccount(), e = try #require(CloudEntitlement(["billing": true, "state": "active"]))
        a.show(offer: nil, entitlement: e, to: "a")
        a.drop(unless: "a")
        #expect(a.entitlement == e)
        a.drop(unless: "b")
        #expect(a.entitlement == nil)
        a.show(offer: nil, entitlement: e, to: "a")
        a.drop(unless: nil)
        #expect(a.entitlement == nil)
    }

    @Test("Setup offers the cloud once, at the first run, and only while there is an offer")
    @MainActor func setupSteps() throws {
        let account = CloudAccount(), on = try #require(CloudEntitlement(["billing": true, "state": "active"]))
        func after(_ purpose: OnboardingWizardModel.Purpose = .firstRun, signedIn: Bool = false, managed: Bool = false) -> OnboardingWizardModel.Step {
            let m = OnboardingWizardModel(needsImage: false, purpose: purpose)
            m.step = .models
            m.advanceToCloud(account, signedIn: signedIn, managed: managed)
            return m.step
        }
        #expect(after() == .done)
        let offer = CloudOffer(Self.offer)
        account.show(offer: offer, entitlement: nil)
        #expect(after() == .account && after(signedIn: true) == .cloud)
        #expect(after(.newWorkspace) == .done && after(managed: true) == .done)
        account.show(offer: offer, entitlement: on)
        #expect(after(signedIn: true) == .done)
        // No page opens before the terms are agreed to.
        let m = OnboardingWizardModel(needsImage: false)
        m.cloudOffer = offer
        m.step = .cloud
        m.openCloudPage(trial: true)
        #expect(m.step == .cloud && m.cloudWants == nil)
    }

    @Test("A count goes with the sign-in that asked for it")
    @MainActor func hoursOfAnother() {
        let m = CloudMirror(CloudEnvironment(base: CloudEnvironment.bromure, env: "main"))
        let q = CloudQuota(["hours": ["used": 1, "included": 150]])
        m.take(q, askedBy: "a", kept: "b")
        #expect(m.quota == nil)
        m.take(q, askedBy: "a", kept: nil)
        #expect(m.quota == nil)
        m.take(q, askedBy: "a", kept: "a")
        #expect(m.quota == q)
        m.dropQuota(unless: "a")
        #expect(m.quota == q)
        m.dropQuota(unless: "b")
        #expect(m.quota == nil)
        m.take(q, askedBy: "b", kept: "b")
        m.dropQuota(unless: nil)
        #expect(m.quota == nil)
        m.link.trouble = .signedOut
        m.take(q, askedBy: "b", kept: "b")
        #expect(m.quota == nil)
    }

    @Test("The hours are asked for once a minute, and soon after a VM goes on or off")
    func hoursPace() {
        let t0 = Date(), vm = UUID()
        var p = CloudHoursPace()
        func due(_ s: Double, _ has: Bool = true, _ on: Set<UUID> = []) -> Bool { p.isDue(now: t0.addingTimeInterval(s), hasHours: has, running: on) }
        #expect(due(0) && !due(5) && !due(55) && due(60))
        #expect(!due(62, true, [vm]) && due(65, true, [vm]) && !due(70, true, [vm]))
        #expect(!due(130, false, [vm]) && due(665, false, [vm]))
        func unseen(_ s: Double, _ on: Set<UUID>) -> Bool { p.isDue(now: t0.addingTimeInterval(s), hasHours: true, running: on, seen: false) }
        #expect(!unseen(900, [vm]))
        #expect(unseen(965, [vm]))
        #expect(!unseen(9000, []))
    }

    @Test("An environment is called by its server, never by a name the server made up")
    func names() throws {
        let made = "ua98770ec3cc87b61", other = "u0123456789abcdef"
        func name(_ env: String, _ envs: [String], _ base: String = CloudEnvironment.bromure) -> String {
            CloudEnvironment(base: base, env: env).displayName(among: envs)
        }
        #expect(name(made, [made]) == "Bromure Cloud" && name("main", ["main"]) == "Bromure Cloud" && name(made, []) == "Bromure Cloud")
        let all = [made, "experiments", other]
        #expect(all.map { name($0, all) } == ["Bromure Cloud", "Bromure Cloud: experiments", "Bromure Cloud 2"])
        #expect(name(other, all, "https://bromure.acme.example") == "bromure.acme.example 2")
        // Not quite the server's own form: someone's.
        for env in ["ua98770ec3cc87b6", "uA98770ec3cc87b61", "xa98770ec3cc87b61", "ua98770ec3cc87b61\n"] {
            #expect(!CloudEnvironment.isGenerated(env))
        }
        // Saved before they had names; `cloud.env` stays what it was.
        var old = RemoteHost.cloudHost(.init(base: CloudEnvironment.bromure, env: made))
        old.name = made
        let read = RemoteTransport.named([old])
        #expect(read[0].name == "Bromure Cloud" && read[0].cloud?.env == made && read[0].id == old.id)
        old.name = "Bromure Cloud 2"
        #expect(RemoteTransport.named([old])[0].name == "Bromure Cloud 2")
    }

    // MARK: Sign-in

    @Test("The page is asked with S256, and only this sign-in's own return gives its code")
    func returns() throws {
        let p = BromureCloud.Pending(base: "https://a.example")
        let q = Dictionary(uniqueKeysWithValues: URLComponents(url: try p.page(), resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        #expect(q["client_id"] == "bromure" && q["redirect_uri"] == "bromure-client://signin" && q["code_challenge_method"] == "S256")
        #expect(q["code_challenge"] == p.challenge && p.challenge.count == 43 && p.verifier.count == 43 && q["state"] == p.state)
        #expect(!(try p.page().absoluteString.contains(p.verifier)))
        #expect(BromureCloud.Pending(base: "https://a.example").state != p.state)
        func back(_ s: String) -> String? { p.code(from: URL(string: s)!) }
        let ok = "state=\(p.state)&iss=https://a.example"
        #expect(back("bromure-client://signin?code=c1&\(ok)") == "c1")
        #expect(back("bromure-client://signin?code=c1&state=other&iss=https://a.example") == nil)
        #expect(back("bromure-client://signin?code=c1&state=\(p.state)&iss=https://b.example") == nil)
        #expect(back("bromure-client://signin?code=c1&state=\(p.state)") == nil)
        #expect(back("bromure-client://other?code=c1&\(ok)") == nil)
        #expect(back("other://signin?code=c1&\(ok)") == nil)
        #expect(back("bromure-client://signin?\(ok)") == nil)
        #expect(back("bromure-client://signin?code=c1&code=c2&\(ok)") == nil)
    }

    @Test("A code is traded for a token, kept for its server, and given back at sign-out")
    func redeem() async throws {
        let m = MockCloud(); let t = token
        m.api = { r in
            switch (r.method, r.path) {
            case ("POST", "/v1/auth/token"): return (200, ["token": t, "expiresAt": "2099-01-02T03:04:05.123456789Z", "user": ["id": "u", "email": "a@example.com"], "session": "s", "envs": [["name": "main"]]], [:])
            case ("GET", "/v1/me"): return r.headers["authorization"] == "Bearer " + t ? (200, ["user": ["email": "a@example.com"], "envs": [["name": "main"], ["name": "two"]]], [:]) : (401, ["code": "signed_out"], [:])
            case ("DELETE", "/v1/me/session"): return (200, [:], [:])
            default: return nil
            }
        }
        let p = BromureCloud.Pending(base: m.base)
        let me = try await BromureCloud.redeem("c1", p, device: "Mac")
        #expect(me.who == "a@example.com" && me.envs == ["main"])
        let sent = m.requests[0]
        #expect(sent.json["code_verifier"] as? String == p.verifier && sent.json["redirect_uri"] as? String == "bromure-client://signin" && sent.json["device"] as? String == "Mac")
        #expect(sent.headers["authorization"] == nil)
        #expect(CloudTokenStore.load(m.base)?.expires.map { $0 > Date() } == true)
        #expect(try await BromureCloud.me(m.base).envs == ["main", "two"])
        await BromureCloud.signOut(m.base)
        #expect(CloudTokenStore.load(m.base) == nil)
        #expect(m.requests.last?.method == "DELETE" && m.requests.last?.headers["authorization"] == "Bearer " + token)
        await #expect(throws: BromureCloud.signedOut) { try await BromureCloud.me(m.base) }
    }

    @Test("The token isn't sent on to where a server redirects")
    func redirects() async throws {
        let m = MockCloud(), other = MockCloud()
        let there = other.base
        m.api = { _ in (302, [:], ["Location": there + "/v1/me"]) }
        m.refuse = { _ in (302, [:], ["Location": there + "/x"]) }
        let h = signedIn(m)
        await #expect(throws: CloudError.self) { try await BromureCloud.me(m.base) }
        #expect(CloudDialer.shared.dial(host: h) == nil)
        #expect(other.requests.isEmpty)
    }

    // MARK: Streams

    @Test("A request goes out as on an SSH channel, and its answer ends with the stream")
    func request() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            guard let r = s.request() else { return }
            log.add(r.head)
            s.answer(200, ["vms": [], "echo": String(decoding: r.body, as: UTF8.self)], length: false)
        }
        let h = signedIn(m)
        let r = try RemoteTransport.client(for: h).request("POST", "/x", body: ["a": 1])
        #expect(r.status == 200 && r.json["echo"] as? String == #"{"a":1}"#)
        #expect(log.all[0].hasPrefix("POST /x HTTP/1.1\r\n") && !log.all[0].contains(token))
        let up = m.requests[0]
        #expect(up.path == "/v1/envs/\(ControlClient.encodeSegment(h.cloud!.env))/stream")
        #expect(up.headers["authorization"] == "Bearer " + token && up.headers["sec-websocket-protocol"] == "bromure.control.v1")
        #expect(CloudLink.shared(for: h.id).now == .init())
        // One connection a request, all let go.
        _ = try RemoteTransport.bulkClient(for: h).request("GET", "/y")
        #expect(m.requests.count == 2)
        #expect(until { CloudDialer.shared.openCount == 0 })
    }

    @Test("Half-closed, a stream still brings the rest; closed, it goes")
    func halfClose() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            while let x = s.next() { log.add(x.text ? "text:" + String(decoding: x.data, as: UTF8.self) : String(decoding: x.data, as: UTF8.self)); if x.text { break } }
            s.send("late"); Thread.sleep(forTimeInterval: 0.2); s.send(" answer")
            while s.next() != nil {}
            log.add("gone")
        }
        let fd = try #require(CloudDialer.shared.dial(host: signedIn(m)))
        _ = Darwin.write(fd, "hi", 2)
        #expect(until { log.all == ["hi"] })
        Darwin.shutdown(fd, SHUT_WR)
        var got = Data(), b = [UInt8](repeating: 0, count: 64)
        while got.count < 11 { let n = Darwin.read(fd, &b, 64); if n <= 0 { break }; got.append(contentsOf: b[0..<n]) }
        #expect(String(decoding: got, as: UTF8.self) == "late answer" && log.all == ["hi", "text:eof"])
        // Quiet and half-closed: only a full close tells.
        Darwin.close(fd)
        #expect(until { log.all.last == "gone" })
    }

    @Test("A stalled reader holds the server back and loses nothing")
    func backpressure() throws {
        let m = MockCloud(); let log = Log()
        let chunk = Data((0..<65536).map { UInt8(truncatingIfNeeded: $0 &* 31) }), total = 64 << 20
        m.stream = { s in
            var sent = 0
            while sent < total { s.send(chunk); sent += chunk.count; log.add("") }
        }
        let fd = try #require(CloudDialer.shared.dial(host: signedIn(m)))
        Thread.sleep(forTimeInterval: 1.5)
        let held = log.all.count * chunk.count
        #expect(held < 24 << 20, "sent \(held >> 20) MB to a reader that read nothing")
        var n = 0, b = [UInt8](repeating: 0, count: 1 << 17), right = true
        while n < total {
            let r = Darwin.read(fd, &b, b.count)
            if r <= 0 { break }
            right = right && b[0] == chunk[n % 65536] && b[r - 1] == chunk[(n + r - 1) % 65536]
            n += r
        }
        Darwin.close(fd)
        #expect(n == total && right)
    }

    @Test("The server's pings are answered while nobody reads")
    func pings() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            for _ in 0..<8 { s.send(Data(count: 65536)) }
            log.add(s.ping("still there?") ?? "no")
            _ = s.next()
        }
        let fd = try #require(CloudDialer.shared.dial(host: signedIn(m)))
        #expect(until(5) { log.all == ["still there?"] })
        Darwin.close(fd)
    }

    @Test("A forward's bytes begin right after its answer's head; a refused one is none")
    func forward() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            guard let r = s.request() else { return }
            log.add(r.head.components(separatedBy: " ")[1] + " " + String(decoding: r.body, as: UTF8.self))
            if r.head.contains("/fatclient/browser-mcp") { s.answer(404, ["error": "no"]); return }
            // The head and the first bytes in one message, and the head's end split.
            s.send("HTTP/1.1 200 OK\r\nConnection: close\r"); s.send("\n\r\nSSH-2.0-x\r\n\r\n")
            while let x = s.next(), !x.text { s.send(x.data) }
        }
        let h = signedIn(m)
        let fd = try #require(RemoteTransport.forwardDial(host: h, ip: "10.1.2.3", port: 22))
        _ = Darwin.write(fd, "ping", 4)
        var got = "", b = [UInt8](repeating: 0, count: 64)
        while got.utf8.count < 17 { let n = Darwin.read(fd, &b, 64); if n <= 0 { break }; got += String(decoding: b[0..<n], as: UTF8.self) }
        #expect(got == "SSH-2.0-x\r\n\r\nping")
        Darwin.close(fd)
        #expect(RemoteTransport.browserMCPDial(host: h, vm: "v1") == nil)
        let udp = RemoteTransport.forwardDialUDP(host: h, ip: "10.1.2.3"); udp.map { _ = Darwin.close($0) }
        #expect(log.all.contains(#"/fatclient/browser-mcp {"vm":"v1"}"#) && log.all.contains { $0.contains(#""udp":true"#) })
        #expect(RemoteTransport.delegationMCPDial(host: h) == nil && m.requests.count == 3)
    }

    @Test("A session over: signed out, its token forgotten, nothing sent after; one signed in since stays")
    func signedOut() throws {
        let m = MockCloud()
        m.refuse = { _ in (401, ["code": "signed_out", "error": "sign in"], [:]) }
        let h = signedIn(m)
        #expect(throws: (any Error).self) { try RemoteTransport.client(for: h).request("GET", "/state") }
        #expect(CloudLink.shared(for: h.id).now.trouble == .signedOut && CloudTokenStore.load(m.base) == nil)
        #expect(CloudDialer.shared.dial(host: h) == nil && m.requests.count == 1)
        _ = signedIn(m, expires: Date().addingTimeInterval(-1))
        #expect(CloudDialer.shared.dial(host: h) == nil && m.requests.count == 1)
        _ = signedIn(m)
        CloudTokenStore.forget(m.base, token: "an older one")
        #expect(CloudTokenStore.load(m.base) != nil)
        m.refuse = { _ in (404, ["code": "no_env"], [:]) }
        #expect(CloudDialer.shared.dial(host: h) == nil && CloudLink.shared(for: h.id).now.trouble == .noEnvironment)
        // Something else that takes WebSockets isn't a cloud server.
        m.refuse = { _ in nil }; m.proto = nil
        #expect(CloudDialer.shared.dial(host: h) == nil && CloudLink.shared(for: h.id).now.trouble == .unreachable)
    }

    @Test("A stream ends when its session does")
    func expiry() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in while s.next() != nil {}; log.add("gone") }
        let fd = try #require(CloudDialer.shared.dial(host: signedIn(m, expires: Date().addingTimeInterval(1))))
        var b: UInt8 = 0
        #expect(Darwin.read(fd, &b, 1) == 0)
        Darwin.close(fd)
        #expect(until { log.all == ["gone"] })
    }

    // MARK: Servers that start, and limits

    @Test("A server starting: the state's caller hears it at once, another request is sent again")
    func starting() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            guard let r = s.request() else { return }
            log.add(r.head.components(separatedBy: " ")[1])
            log.all.filter { $0 == "/vms/a/start" }.count > 1 && r.head.contains("/start") ? s.answer(200, ["ok": true])
                : s.answer(503, ["code": "starting", "error": "a server is starting", "details": ["seconds": 40]])
        }
        let h = signedIn(m), link = CloudLink.shared(for: h.id)
        #expect(try RemoteTransport.client(for: h).request("GET", "/state").status == 503)
        guard case .starting(let ready?)? = link.now.answer else { Issue.record("not starting"); return }
        #expect(CloudAnswer.estimate(ready) == "Less than a minute.")
        let t = Date()
        #expect(try RemoteTransport.client(for: h).request("POST", "/vms/a/start").status == 200)
        #expect(Date().timeIntervalSince(t) >= CloudLink.askAgain && log.all.count == 3)
        #expect(link.now.notice == nil && link.now.answer != nil)
    }

    @Test("The cloud's front being replaced: what it didn't pass on is sent again, what it may have isn't")
    func restarting() throws {
        let m = MockCloud(); let log = Log(), shakes = Log()
        // The handshake too: refused once, then let in.
        m.refuse = { _ in shakes.add("x"); return shakes.all.count == 1 ? (503, [:], [:]) : nil }
        m.stream = { s in
            guard let r = s.request() else { return }
            let p = r.head.components(separatedBy: " ")[1]
            log.add(p)
            if p.contains("/lost") { s.answer(502, ["code": "interrupted", "error": "may have been done"]) }
            else if log.all.filter({ $0 == p }).count == 1 { s.answer(503, ["code": "restarting", "error": "try again"]) }
            else { s.answer(200, ["ok": true]) }
        }
        let h = signedIn(m), t = Date()
        #expect(try RemoteTransport.client(for: h).request("POST", "/vms/a/start").status == 200)
        #expect(log.all == ["/vms/a/start", "/vms/a/start"] && Date().timeIntervalSince(t) >= 2 * CloudLink.restartPause)
        #expect(try RemoteTransport.client(for: h).request("POST", "/vms/a/lost").status == 502)
        #expect(log.all.filter { $0 == "/vms/a/lost" }.count == 1)
        #expect(CloudLink.shared(for: h.id).now.trouble == nil && CloudLink.shared(for: h.id).now.notice == nil)
        let now = Date(), said = ["code": "restarting"]
        #expect(CloudLink.restarting(503, said, bare: false, since: now) && CloudLink.restarting(503, [:], bare: true, since: now))
        #expect(!CloudLink.restarting(503, [:], bare: false, since: now) && !CloudLink.restarting(502, said, bare: true, since: now)
                && !CloudLink.restarting(503, ["code": "starting"], bare: true, since: now))
        // Held for the 40 s the front takes, it's still sent again; not for ever.
        #expect(CloudLink.restarting(503, said, bare: false, since: now.addingTimeInterval(-41))
                && !CloudLink.restarting(503, said, bare: false, since: now.addingTimeInterval(-71)))
    }

    @Test("Limits say what runs; plans and money only with billing")
    func limits() {
        let q: [String: Any] = ["maxVMs": 2, "canStart": false, "running": [["id": "1", "name": "api"], ["id": "2", "name": ""]], "manageURL": "https://pay.example"]
        func say(_ s: Int, _ c: String, _ d: [String: Any]) -> String {
            let t = CloudAnswer(status: s, json: ["code": c, "error": "e", "details": d])!.text; return t.title + " " + t.detail }
        #expect(say(409, "limit", q) == "You can run 2 VMs at once Running: api, 2. Suspend one to free a slot.")
        #expect(say(409, "limit", q.merging(["billing": true]) { $1 }).hasPrefix("Your plan runs 2 VMs at once"))
        #expect(say(402, "unpaid", ["billing": true, "stage": "none"]).hasPrefix("Choose a plan"))
        for x in [say(402, "unpaid", ["billing": false]), say(402, "unpaid", [:]), say(403, "blocked", ["billing": true])] {
            #expect(x == "Your access is turned off Ask whoever runs this server.")
        }
        #expect(CloudQuota(q)?.manageURL == nil)
        #expect(CloudQuota(["billing": true, "manageURL": "javascript:x"])?.manageURL == nil)
        // A daemon's own errors aren't the cloud's.
        for (s, c) in [(503, "host_down"), (409, "exists"), (200, "limit"), (404, "")] { #expect(CloudAnswer(status: s, json: ["code": c]) == nil) }
        #expect(CloudAnswer(status: 507, json: ["code": "no_capacity"])?.text.title == "All servers are busy")
        #expect(CloudAnswer.estimate(Date().addingTimeInterval(-100)) == "Any moment now.")
    }

    // MARK: Asleep

    @Test("Asleep, nothing goes out, and what was open ends; a crashed app's sleep doesn't count")
    func asleep() throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in while s.next() != nil {}; log.add("gone") }
        let h = signedIn(m)
        let fd = try #require(CloudDialer.shared.dial(host: h))
        CloudSleep.set(true, h.id)
        let dir = RemoteTransport.dir.appendingPathComponent("hosts/\(h.id.uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // As in a terminal's process, which only has the file to go by.
        #expect(until { log.all == ["gone"] })
        Darwin.close(fd)
        let before = m.requests.count
        #expect(CloudDialer.shared.dial(host: h) == nil && RemoteTransport.forwardDial(host: h, ip: "10.0.0.1", port: 1) == nil)
        #expect(m.requests.count == before)
        try Data("99999999".utf8).write(to: dir.appendingPathComponent("asleep"))
        #expect(!CloudSleep.isAsleep(h.id))
    }

    @Test("When to leave it asleep, and when to wake it")
    func policy() {
        let t0 = Date()
        func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
        var p = CloudSleepPolicy(now: t0)
        func turn(_ s: TimeInterval, seen: Bool, idle: TimeInterval, busy: Bool = false, down: Bool = false) -> Bool {
            p.update(now: at(s), seen: seen, idle: idle, busy: busy, down: down)
        }
        // Seen, and someone there: never.
        #expect(!turn(5000, seen: true, idle: 1))
        // Out of sight, but an agent works.
        #expect(!turn(5700, seen: false, idle: 0, busy: true))
        #expect(turn(5701, seen: false, idle: 0) && p.asleep)
        // Typing elsewhere doesn't wake it; seeing it does.
        #expect(!turn(5800, seen: false, idle: 0))
        #expect(!turn(5801, seen: true, idle: 300))
        #expect(turn(5802, seen: true, idle: 0) && !p.asleep)
        // In plain sight with nobody at the Mac.
        #expect(!turn(6400, seen: true, idle: 598))
        #expect(turn(6403, seen: true, idle: 601))
        p.wake(now: at(6500))
        // A drop nobody sees isn't mended, unless an agent works.
        #expect(!turn(6501, seen: false, idle: 0, busy: true, down: true))
        #expect(turn(6502, seen: false, idle: 0, down: true))
    }

    // MARK: The windows

    @Test("What a mirror shows, and when it asks again")
    @MainActor func screens() {
        let c = CloudMirror(.init(base: "https://x.example", env: "main"))
        #expect(c.screen(connected: false) == nil && c.screen(connected: true) == nil)
        var s = CloudLink.State()
        #expect(CloudMirror.pause(s, failures: 0) == 0)
        #expect([1, 2, 3, 9].map { CloudMirror.pause(s, failures: $0) } == [1, 2, 4, 16])
        s.answer = .starting(ready: nil)
        #expect(CloudMirror.pause(s, failures: 3) == CloudLink.askAgain)
        s.answer = CloudAnswer(status: 507, json: ["code": "no_capacity"])
        #expect(s.answer != nil && CloudMirror.pause(s, failures: 0) == .infinity)
        s = .init(); s.trouble = .signedOut
        #expect(CloudMirror.pause(s, failures: 0) == .infinity)
        s.trouble = .unreachable
        #expect(CloudMirror.pause(s, failures: 1) == 1)
    }

    @Test("Signing in from the list, cancelled, late and remembered")
    @MainActor func servers() async throws {
        let m = MockCloud(); let t = token
        m.api = { r in
            r.path == "/v1/auth/token"
                ? (200, ["token": t, "user": ["email": "a@example.com"], "envs": [["name": "main"], ["name": "two"]]], [:]) : (200, [:], [:])
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clouds-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file); CloudSignIn.browse = nil }
        let list = CloudServers(file: file)
        #expect(list.servers.map(\.base) == [CloudEnvironment.bromure])
        #expect(throws: CloudError.self) { try list.add("http://elsewhere.example") }
        #expect(try list.add(m.base + "/") == m.base)
        func mine() -> CloudServers.Server? { list.servers.first { $0.base == m.base } }

        // The user cancels here; the page comes back anyway.
        let gate = Log()
        func back(_ page: URL) -> URL {
            let state = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "bromure-client://signin?code=c&state=\(state)&iss=\(m.base)")!
        }
        CloudSignIn.browse = { page in
            while gate.all.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
            return back(page)
        }
        let first = Task { await list.signIn(m.base) }
        while mine()?.status != .signingIn { try await Task.sleep(nanoseconds: 5_000_000) }
        list.cancelSignIn(m.base)
        gate.add("back")
        await first.value
        #expect(mine()?.status == .signedOut(error: nil) && m.requests.isEmpty)

        await list.signIn(m.base)
        #expect(mine()?.status == .signedIn && mine()?.envs == ["main", "two"] && mine()?.who == "a@example.com")
        // The next launch: known without asking the server.
        let n = m.requests.count
        let next = CloudServers(file: file)
        #expect(next.servers.last == mine() && m.requests.count == n)
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(t))
        await list.remove(m.base)
        #expect(m.requests.last?.method == "DELETE" && CloudTokenStore.load(m.base) == nil)
        #expect(CloudServers(file: file).servers.count == 1)
    }

    @Test("A refusal is this sign-in's only with its state and server")
    func refusal() throws {
        let p = BromureCloud.Pending(base: "https://cloud.example.com")
        func back(_ q: String) throws -> URL { try #require(URL(string: "bromure-client://signin?" + q)) }
        let mine = "state=\(p.state)&iss=https://cloud.example.com"
        #expect(try p.page().query?.contains("refusal=return") == true)
        #expect(try p.refusal(from: back("error=access_denied&" + mine))?.code == "refused")
        #expect(try p.refusal(from: back("error=temporarily_unavailable&" + mine))?.code == "")
        #expect(try p.refusal(from: back("code=c&" + mine)) == nil)
        #expect(try p.refusal(from: back("error=access_denied&state=other&iss=https://cloud.example.com")) == nil)
        #expect(try p.refusal(from: back("error=access_denied&state=\(p.state)&iss=https://other.example")) == nil)
        #expect(try p.code(from: back("error=access_denied&" + mine)) == nil)
    }

    /// Both sign-ins from one button, against a stand-in for the browser.
    @Test("One sign-in: the enrollment, then the cloud; each keeps what it got")
    @MainActor func oneSignIn() async throws {
        let base = CloudEnvironment.bromure
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("clouds-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file); CloudSignIn.browse = nil }
        let list = CloudServers(file: file), pages = Log()
        list.show([CloudServers.Server(base: base, status: .signedOut(error: nil))])
        func status() -> CloudServers.Status? { list.servers.first?.status }
        var enrolled = false, works = false, asked = 0
        let one = AccountSignIn(clouds: list, enrolled: { enrolled }, enroll: { _ in asked += 1; enrolled = works; return works })
        CloudSignIn.browse = { page in
            pages.add("cloud")
            let q = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems
            let state = q?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "bromure-client://signin?error=access_denied&state=\(state)&iss=\(base)")!
        }
        // Cancelled at the first step: the cloud isn't asked.
        await one.run()
        #expect(asked == 1 && pages.all.isEmpty && status() == .signedOut(error: nil) && !one.running)
        // Refused by the cloud: enrolled all the same, and it says why.
        works = true
        await one.run()
        guard case .refused(let why)? = status() else { Issue.record("\(String(describing: status()))"); return }
        #expect(enrolled && asked == 2 && pages.all.count == 1 && why.contains(CloudEnvironment.serverLabel(base)))
        // Cancelled at the second: enrolled, and the cloud waits to be asked.
        CloudSignIn.browse = { _ in pages.add("cloud"); throw CancellationError() }
        await one.run()
        guard case .refused(let closed)? = status() else { Issue.record("\(String(describing: status()))"); return }
        #expect(asked == 2 && pages.all.count == 2 && closed != why)
        // Cancelled while the Mac is being enrolled: no page opens after that.
        enrolled = false
        var cancel = {}
        let late = AccountSignIn(clouds: list, enrolled: { enrolled }, enroll: { _ in cancel(); enrolled = true; return true })
        cancel = { late.cancel() }
        await late.run()
        #expect(enrolled && pages.all.count == 2 && !late.running)
        // Signed in to the cloud already: nothing to ask.
        list.show([CloudServers.Server(base: base, status: .signedIn)])
        await one.run()
        #expect(pages.all.count == 2)
    }

    @Test("An enrollment's return is taken only with its own state")
    @MainActor func enrollmentState() async {
        let c = P2PEnrollmentCoordinator()
        var asked: URL?
        #expect(await c.signIn { asked = $0; return URL(string: "bromure://enroll?v=1&code=c&state=someone-elses")! } == false)
        #expect(asked?.host == "bromure.io" && c.error != nil && !c.busy)
        #expect(await c.signIn { _ in throw CancellationError() } == false)
        #expect(c.error == nil)

        // The return came to the app as a link: enrolled once, whether the
        // page then comes back too or is closed.
        func state(_ u: URL) -> String? {
            URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
        }
        for (closed, works) in [(true, true), (false, true), (true, false)] {
            var redeemed = 0
            c.redeemer = { _ in
                try? await Task.sleep(nanoseconds: 20_000_000)
                redeemed += 1
                return works
            }
            let ok = await c.signIn { page in
                let s = state(page)
                let back = URL(string: "bromure://enroll?v=1&code=c&state=\(s ?? "")")!
                c.complete(EnrollLink(parsing: back.absoluteString)!, state: s)
                if closed { throw CancellationError() }
                return back
            }
            #expect(ok == works && redeemed == 1)
        }
        // Another sign-in began meanwhile (Settings): this one is over.
        var other = 0
        c.redeemer = { _ in other += 1; return true }
        #expect(await c.signIn { page in
            _ = await c.signIn { _ in throw CancellationError() }
            return URL(string: "bromure://enroll?v=1&code=c&state=\(state(page) ?? "")")!
        } == false)
        #expect(other == 0)
    }

    @Test("Every server busy: asked once, then nothing goes out until the user says so")
    @MainActor func hold() async throws {
        let m = MockCloud(); let log = Log()
        m.stream = { s in
            log.add(s.request()?.head.components(separatedBy: "\r\n").first ?? "")
            s.answer(507, ["code": "no_capacity", "error": "full"])
        }
        let host = signedIn(m), c = RemoteHostController(host: host)
        c.start()
        defer { c.stop() }
        for _ in 0..<500 where !CloudSleep.isAsleep(host.id) { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(log.all.count == 1 && log.all[0].hasPrefix("GET /state"))
        guard case .cloud(.answer(let a)) = c.linkPresentation else { Issue.record("shown: \(c.linkPresentation)"); return }
        #expect(a.isBusy)
        c.pollOnce()
        #expect(await Task.detached { CloudDialer.shared.dial(host: host) }.value == nil)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        #expect(log.all.count == 1)
        c.stop()
        #expect(!CloudSleep.isAsleep(host.id))
    }
}
