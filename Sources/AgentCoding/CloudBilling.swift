import AppKit
import SwiftUI

// MARK: - What Bromure Cloud costs, and what this account has of it
//
// The app has no price, number of hours, terms or offer of its own: bromure.io
// tells them, and while it tells nothing the app shows nothing. Paying is done
// on its pages, in the browser. No key of the payment provider is ever here.

struct CloudPrice: Equatable {
    /// In the currency's smallest unit, as Stripe has it.
    var amount: Int
    var currency: String
    /// Nil: bromure.io doesn't say, and neither does the app.
    var taxIncluded: Bool?

    init?(_ v: Any?) {
        guard let o = v as? [String: Any], let a = o["amount"] as? Int, a >= 0, a < 100_000_000,
              let c = o["currency"] as? String, c.count == 3 else { return nil }
        amount = a
        currency = c.uppercased()
        taxIncluded = o["taxBehavior"] as? String == "unspecified" ? nil : o["taxIncluded"] as? Bool
    }

    /// Tax is mentioned where it comes on top.
    var monthly: String {
        String(format: taxIncluded == false ? NSLocalizedString("%@ a month, plus tax", comment: "cloud billing: a price")
               : NSLocalizedString("%@ a month", comment: "cloud billing: a price"), text())
    }

    /// "$9", "$9.50", "¥900".
    func text(_ locale: Locale = .current) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.locale = locale
        f.currencyCode = currency
        let digits = min(4, max(0, f.maximumFractionDigits))
        let v = NSDecimalNumber(mantissa: UInt64(amount), exponent: Int16(-digits), isNegative: false)
        if amount % Int(pow(10, Double(digits))) == 0 { f.maximumFractionDigits = 0; f.minimumFractionDigits = 0 }
        return f.string(from: v) ?? "\(v) \(currency)"
    }
}

/// `GET /v1/cloud/offer`: the same for everybody, asked without saying who asks.
struct CloudOffer: Equatable {
    struct Trial: Equatable {
        var hours: Int
        /// How long it lasts, in hours.
        var lasts: Int
        var card: Bool
        var url: URL
    }
    struct Clause: Equatable { var title: String; var text: String }

    var price: CloudPrice
    var vms: Int
    var hours: Int
    var url: URL
    var trial: Trial?
    var terms: URL
    var clauses: [Clause]
    /// A special offer, in bromure.io's words, and its end.
    var special: Clause?
    var specialUntil: Date?

    /// Nil when there is none, or one this version can't read.
    init?(_ v: Any?) {
        guard let o = v as? [String: Any], o["v"] as? Int == 1, o["available"] as? Bool == true,
              let p = o["plan"] as? [String: Any], let price = CloudPrice(p["price"]), p["interval"] as? String == "month",
              let vms = p["vms"] as? Int, (1...1000).contains(vms), let hours = p["hours"] as? Int, (1...100_000).contains(hours),
              let url = (p["url"] as? String).flatMap(CloudQuota.ours),
              let t = o["terms"] as? [String: Any], let terms = (t["url"] as? String).flatMap(CloudQuota.ours) else { return nil }
        self.price = price
        self.vms = vms
        self.hours = hours
        self.url = url
        self.terms = terms
        clauses = (t["summary"] as? [[String: Any]] ?? []).prefix(20).compactMap(Self.clause)
        if let t = o["trial"] as? [String: Any], let h = t["hours"] as? Int, h > 0, let s = t["lasts"] as? Int, s >= 3600,
           let u = (t["url"] as? String).flatMap(CloudQuota.ours) {
            // Not said: assume that it asks for one.
            trial = Trial(hours: h, lasts: s / 3600, card: t["card"] as? Bool != false, url: u)
        }
        if let s = o["special"] as? [String: Any], let c = Self.clause(s) {
            special = c
            specialUntil = BromureCloud.date(s["until"])
        }
    }

    private static func clause(_ o: [String: Any]) -> Clause? {
        guard let t = o["title"] as? String, !t.isEmpty else { return nil }
        return Clause(title: String(t.prefix(120)), text: String((o["text"] as? String ?? "").prefix(1200)))
    }

    func special(at now: Date) -> Clause? { specialUntil.map { $0 > now } == false ? nil : special }

    static func fetch(_ session: URLSession = plain) async throws -> CloudOffer? {
        var c = URLComponents(string: "https://bromure.io/api/v1/cloud/offer")!
        c.queryItems = [URLQueryItem(name: "lang", value: Bundle.main.preferredLocalizations.first ?? "en")]
        return CloudOffer(try await CloudAccount.get(c.url!, bearer: nil, session))
    }

    /// No cookies and nothing kept.
    static let plain: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()
}

/// `GET /v1/cloud/entitlement`: what this account has.
struct CloudEntitlement: Equatable {
    enum State: String { case none, trial, active, grace, suspended, expired, blocked }
    var state: State
    var plan: String
    var price: CloudPrice?
    var periodEnd: Date?
    /// Cancelled: it ends then instead of renewing.
    var ends: Bool
    /// May buy and change the plan.
    var owner: Bool
    var subscribeURL: URL?
    var manageURL: URL?
    var buyURL: URL?
    var invoicesURL: URL?
    var hours: CloudHours?

    /// Nil where there is nothing to pay for.
    init?(_ v: Any?) {
        guard let o = v as? [String: Any], o["billing"] as? Bool == true,
              let s = (o["state"] as? String).flatMap(State.init(rawValue:)) else { return nil }
        func url(_ k: String) -> URL? { (o[k] as? String).flatMap(CloudQuota.ours) }
        state = s
        plan = (o["plan"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? "Bromure Cloud"
        price = CloudPrice(o["price"])
        periodEnd = BromureCloud.date(o["periodEnd"])
        ends = o["cancelAtPeriodEnd"] as? Bool == true
        owner = o["owner"] as? Bool == true
        subscribeURL = url("subscribeURL")
        manageURL = url("manageURL")
        buyURL = url("buyURL")
        invoicesURL = url("invoicesURL")
        hours = CloudHours.read(o)
        if state != .trial { hours?.trial = nil }
    }

    /// VMs may run now.
    var isOn: Bool { state == .trial || state == .active || state == .grace }

    var status: String {
        let day = periodEnd.map { d -> String in
            var f = Date.FormatStyle.dateTime.month(.wide).day()
            f.timeZone = TimeZone(secondsFromGMT: 0)!
            f.calendar = Calendar(identifier: .gregorian)
            return d.formatted(f)
        }
        switch state {
        case .none: return NSLocalizedString("You have no plan.", comment: "cloud billing")
        case .trial: return NSLocalizedString("Free trial", comment: "cloud billing")
        case .grace:
            let failed = NSLocalizedString("The last payment didn’t go through.", comment: "cloud billing")
            return owner ? failed + " " + NSLocalizedString("Update your payment method to keep your VMs running.", comment: "cloud billing") : failed
        case .suspended: return NSLocalizedString("Suspended: your plan isn’t paid for.", comment: "cloud billing")
        case .expired: return NSLocalizedString("Your plan has ended.", comment: "cloud billing")
        case .blocked: return NSLocalizedString("This account is blocked. Contact support.", comment: "cloud billing")
        case .active:
            guard let day else { return NSLocalizedString("Active", comment: "cloud billing") }
            return String(format: ends ? NSLocalizedString("Cancelled. Ends %@.", comment: "cloud billing: a day")
                          : NSLocalizedString("Renews %@.", comment: "cloud billing: a day"), day)
        }
    }
}

/// Both, as last told.
@MainActor
@Observable
final class CloudAccount {
    static let shared = CloudAccount()
    private(set) var offer: CloudOffer?
    private(set) var entitlement: CloudEntitlement?
    /// The last question about the account got no answer.
    private(set) var failed = false
    @ObservationIgnored private var asked: String?
    @ObservationIgnored private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .p2pIdentityChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.drop(unless: P2PIdentity.current()?.bearer) }
        }
    }

    /// What was told to another sign-in than `kept` isn't this one's.
    func drop(unless kept: String?) {
        guard kept == nil || kept != asked else { return }
        entitlement = nil
        asked = nil
        failed = false
    }

    func refreshOffer() async {
        // One that got no answer leaves none: a price may have changed.
        offer = (try? await CloudOffer.fetch()) ?? nil
    }

    /// Only bromure.io is asked, with this Mac's own sign-in to it.
    func refresh(_ session: URLSession = CloudOffer.plain) async {
        guard let me = P2PIdentity.current(), let page = Self.page(me.apiBase) else {
            drop(unless: nil)
            return
        }
        drop(unless: me.bearer)
        asked = me.bearer
        do {
            let e = CloudEntitlement(try await Self.get(page, bearer: me.bearer, session))
            guard asked == me.bearer else { return }
            failed = false
            if entitlement != e { entitlement = e }
        } catch {
            guard asked == me.bearer else { return }
            // No longer let in: nothing here is known to be true any more.
            if (error as? URLError)?.code == .userAuthenticationRequired { entitlement = nil } else { failed = true }
        }
    }

    nonisolated static func page(_ apiBase: String) -> URL? {
        guard let e = try? ControlPlaneEndpoint(base: apiBase), CloudQuota.ours(e.base.absoluteString) != nil else { return nil }
        return e.url("/v1/cloud/entitlement")
    }

    /// Nil: the server has no such thing (yet).
    nonisolated static func get(_ url: URL, bearer: String?, _ session: URLSession) async throws -> [String: Any]? {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        r.setValue(ControlPlaneClient.userAgent, forHTTPHeaderField: "User-Agent")
        if let bearer { r.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await session.data(for: r, delegate: BromureCloud.NoRedirects.shared)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 { return nil }
        if code == 401 || code == 403 { throw URLError(.userAuthenticationRequired) }
        guard code == 200, data.count < 1 << 20 else { throw URLError(.badServerResponse) }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    #if DEBUG
    func show(offer: CloudOffer?, entitlement: CloudEntitlement?, to bearer: String? = nil) {
        asked = bearer
        self.offer = offer
        self.entitlement = entitlement
    }
    #endif
}

// MARK: - Preferences, Billing

struct CloudBillingView: View {
    var account = CloudAccount.shared
    /// Off for pictures.
    var refreshes = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let e = account.entitlement { plan(e) }
        }
        .task { if refreshes { await account.refresh() } }
        // Back from the browser: something may have been paid.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if refreshes { Task { await account.refresh() } }
        }
    }

    @ViewBuilder private func plan(_ e: CloudEntitlement) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(e.plan).font(.system(size: 15, weight: .semibold))
                Text(e.status).font(.system(size: 12))
                    .foregroundStyle([.grace, .suspended, .blocked].contains(e.state) ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if e.state == .active || e.state == .grace || e.state == .suspended, let p = e.price {
                Text(p.monthly).font(.system(size: 13, weight: .medium))
            }
        }
        if let h = e.hours { CloudHoursCard(hours: h) }
        if e.owner {
            HStack(spacing: 10) {
                if !e.isOn, e.state != .blocked, let u = e.subscribeURL {
                    page(NSLocalizedString("Subscribe…", comment: "cloud"), u).buttonStyle(.borderedProminent)
                } else if e.state == .trial, let u = e.subscribeURL {
                    page(NSLocalizedString("Subscribe…", comment: "cloud"), u)
                }
                if let u = e.manageURL { page(NSLocalizedString("Manage Plan…", comment: "cloud hours"), u) }
                if let u = e.buyURL { page(NSLocalizedString("Buy More Hours…", comment: "cloud hours"), u) }
                if let u = e.invoicesURL { page(NSLocalizedString("Invoices…", comment: "cloud billing"), u) }
            }
        }
        Text(e.owner ? NSLocalizedString("You pay on bromure.io, in your browser. Your card details never reach this app.", comment: "cloud billing")
             : NSLocalizedString("Only the owner of your bromure.io account can change the plan.", comment: "cloud billing"))
            .font(.system(size: 11)).foregroundStyle(.secondary)
        if account.failed {
            Text(NSLocalizedString("Couldn’t reach bromure.io. This may be out of date.", comment: "cloud billing"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func page(_ title: String, _ url: URL) -> some View {
        Button(title) { NSWorkspace.shared.open(url) }
    }
}
