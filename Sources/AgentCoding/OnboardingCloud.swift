import AppKit
import SwiftUI

// MARK: - The setup window's Account and Cloud steps
//
// Shown once, at the first run, only while bromure.io offers a plan, and each
// with a Skip. What is on offer comes with the offer (CloudBilling.swift).

private func say(_ s: String) -> String { NSLocalizedString(s, comment: "wizard cloud") }

private struct WizardPoint: View {
    let symbol: String
    let title: String
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct WizardHead: View {
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 21, weight: .semibold))
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct WizardAccountStep: View {
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            WizardHead(title: say("Register with bromure.io"),
                       text: say("A free account links your devices, so you can reach your agents from any of them."))
            HStack(spacing: 26) {
                device("iphone", 44)
                link
                device("laptopcomputer", 74)
                link
                device("pc", 54)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 138)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityHidden(true)
            WizardPoint(symbol: "globe", title: say("Your Macs, from anywhere"),
                        text: say("No port to open, no VPN, and bromure.io can’t read what passes between your devices."))
            WizardPoint(symbol: "iphone", title: say("Your sessions on iPhone and iPad"),
                        text: say("Follow your agents and answer them from Bromure Remote."))
            WizardPoint(symbol: "desktopcomputer", title: say("Your other computers"),
                        text: say("Attach a PC or another Mac to run coding agents on it from here."))
            Spacer(minLength: 0)
            Text(error ?? say("Bromure works without an account too. You can register at any time."))
                .font(.system(size: 12)).foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
        }
        .padding(28)
    }

    private func device(_ symbol: String, _ size: CGFloat) -> some View {
        Image(systemName: symbol).font(.system(size: size, weight: .light)).foregroundStyle(Color.accentColor)
    }

    private var link: some View {
        HStack(spacing: 6) { ForEach(0..<4, id: \.self) { _ in Circle().fill(Color.accentColor.opacity(0.4)).frame(width: 4, height: 4) } }
    }
}

struct WizardCloudStep: View {
    let offer: CloudOffer
    @Binding var agreed: Bool
    let error: String?
    @State private var showsTerms = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WizardHead(title: say("Run your VMs in the cloud"),
                       text: say("Bromure Cloud: the same workspaces, on our servers instead of your Mac."))
            HStack(spacing: 18) {
                CloudStackArt(stage: .environment, still: true)
                    .frame(width: 220, height: 176).scaleEffect(0.72).frame(width: 158, height: 128)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(offer.price.text()).font(.system(size: 40, weight: .semibold))
                        Text(offer.price.taxIncluded == false ? say("a month, plus tax") : say("a month")).font(.system(size: 14))
                    }
                    Text(String(format: say("%1$d VMs at once, %2$d hours a month"), offer.vms, offer.hours)).font(.system(size: 13, weight: .semibold))
                    Text(say("Only the time a VM is awake counts. Cancel any time.")).font(.system(size: 13)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let s = offer.special(at: Date()) { strip(s.title, s.text) }
            if let t = offer.trial {
                strip(String(format: say("Try it free for %d hours"), t.lasts),
                      String(format: t.card ? say("%d VM hours, and it ends by itself.") : say("%d VM hours, no card, and it ends by itself."), t.hours))
            }
            WizardPoint(symbol: "arrow.down.to.line", title: say("A data center’s connection"),
                        text: say("Repositories, packages and images come in over our network, not yours."))
            WizardPoint(symbol: "checkmark.shield", title: say("Isolated"),
                        text: say("Each workspace gets a virtual machine of its own, apart from your Mac and from other customers."))
            WizardPoint(symbol: "cpu", title: say("Light on your Mac"),
                        text: say("The VMs use our servers’ memory and sleep when nothing needs them."))
            Spacer(minLength: 0)
            Text(error ?? say("AI usage isn’t included: your agents keep using your own accounts."))
                .font(.system(size: 12)).foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            HStack(spacing: 5) {
                Toggle(say("I agree to the"), isOn: $agreed).toggleStyle(.checkbox)
                Button(say("Bromure Cloud terms")) {
                    if offer.clauses.isEmpty { NSWorkspace.shared.open(offer.terms) } else { showsTerms = true }
                }
                .buttonStyle(.link)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 28)
        .padding(.bottom, 14)
        .sheet(isPresented: $showsTerms) { terms }
    }

    private func strip(_ title: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(text).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor.opacity(0.4)))
    }

    private var terms: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(say("Bromure Cloud terms")).font(.system(size: 17, weight: .semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(offer.clauses.enumerated()), id: \.offset) { _, c in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: c.title).font(.system(size: 13, weight: .semibold))
                            Text(verbatim: c.text).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(say("Read the Full Terms…")) { NSWorkspace.shared.open(offer.terms) }.buttonStyle(.link)
                Spacer()
                Button(say("Close")) { showsTerms = false }.keyboardShortcut(.cancelAction)
                Button(say("Agree")) { agreed = true; showsTerms = false }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 480, height: 420)
    }
}

/// The page is open in the browser, and then: it worked.
struct WizardCloudResult: View {
    let title: String
    let text: String
    let note: String
    var body: some View {
        VStack(spacing: 11) {
            CloudStackArt(stage: .environment, still: true).frame(width: 220, height: 176).accessibilityHidden(true)
            Text(title).font(.system(size: 21, weight: .semibold)).padding(.top, 8)
            Text(text).foregroundStyle(.secondary)
            Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 390)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func waiting(trial: Bool) -> WizardCloudResult {
        .init(title: say("Finish in your browser"),
              text: trial ? say("The page is open on bromure.io. This window moves on by itself once your trial is ready.")
                          : say("The payment page is open on bromure.io. This window moves on by itself once you’re subscribed."),
              note: say("Your card details never reach this app."))
    }

    static func ready(_ offer: CloudOffer, trial: Bool) -> WizardCloudResult {
        guard trial, let t = offer.trial else {
            return .init(title: say("Bromure Cloud is ready"),
                         text: String(format: say("%1$d VMs at once, %2$d hours a month"), offer.vms, offer.hours),
                         note: say("See your hours and change your plan in Preferences, under Billing."))
        }
        return .init(title: say("Your trial is ready"),
                     text: String(format: say("It lasts %1$d hours from your first cloud VM, with %2$d VM hours to use."), t.lasts, t.hours),
                     note: say("Then the VMs stop, and nothing is charged."))
    }
}

extension OnboardingWizardModel {
    /// After the models, or This Mac's agents. The offer is asked for when
    /// setup opens; one that comes later than this isn't waited for.
    func advanceToCloud(_ account: CloudAccount = .shared, signedIn: Bool? = nil, managed: Bool? = nil) {
        let me = P2PEnrollmentCoordinator.shared
        guard purpose == .firstRun, !(managed ?? me.isEnterprise), let offer = account.offer, account.entitlement?.isOn != true else { step = .done; return }
        cloudOffer = offer
        step = (signedIn ?? me.signedIn) ? .cloud : .account
    }

    /// Opens the page of the plan or the trial, signed in to bromure.io first.
    func openCloudPage(trial: Bool) {
        guard let offer = cloudOffer, agreedToCloud, let url = trial ? offer.trial?.url : offer.url else { return }
        guard P2PEnrollmentCoordinator.shared.signedIn else {
            cloudWants = trial
            P2PEnrollmentCoordinator.shared.signIn()
            return
        }
        cloudWants = nil
        cloudTrial = trial
        step = .cloudPage
        NSWorkspace.shared.open(url)
    }

    /// bromure.io signed this Mac in while a step waited for it.
    func signedInToAccount() {
        if step == .account { step = .cloud } else if step == .cloud, let trial = cloudWants { openCloudPage(trial: trial) }
    }

    /// While the browser has the page: asks every few seconds whether it worked.
    func waitForCloud(_ account: CloudAccount = .shared) async {
        while !Task.isCancelled, step == .cloudPage {
            await account.refresh()
            guard step == .cloudPage, !Task.isCancelled else { return }
            if let e = account.entitlement, e.isOn {
                cloudTrial = e.state == .trial
                step = .cloudReady
                return
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }
}
