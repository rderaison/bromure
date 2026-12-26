import AppKit
import SwiftUI

// MARK: - A mirror of a Bromure Cloud environment
//
// What differs from a mirror of a Mac: its server may be starting, or full;
// the account has limits; the session ends; and a window nobody looks at
// leaves the environment asleep (CloudSleep.swift).

/// The cloud's part of a RemoteHostController; nil for any other host.
@MainActor
@Observable
final class CloudMirror {
    let environment: CloudEnvironment
    var link = CloudLink.State()
    /// Of the environment as a whole; nil once it answered.
    var start: CloudStart?
    fileprivate(set) var asleep = false
    /// As last told (CloudHours.swift), to the sign-in it is kept for: it
    /// stays while the environment sleeps, and goes with that sign-in.
    private(set) var quota: CloudQuota?
    @ObservationIgnored private var quotaToken: String?
    @ObservationIgnored fileprivate var hoursPace = CloudHoursPace()
    @ObservationIgnored fileprivate var askingQuota = false
    /// "Sign in again" is under way, or why it failed.
    fileprivate(set) var signingIn = false
    fileprivate(set) var signInError: String?
    /// The next poll of the timer's; none until the user asks when in the
    /// far future.
    @ObservationIgnored fileprivate var nextAsk = Date.distantPast
    @ObservationIgnored fileprivate var failures = 0
    @ObservationIgnored fileprivate var held = false
    /// When a further piece of a file was last asked for.
    @ObservationIgnored var downloaded = Date.distantPast
    @ObservationIgnored fileprivate var policy = CloudSleepPolicy(now: Date())
    @ObservationIgnored fileprivate var timer: Timer?
    @ObservationIgnored fileprivate var observers: [NSObjectProtocol] = []
    @ObservationIgnored fileprivate var monitor: Any?
    @ObservationIgnored let signIn = CloudSignIn()
    /// The windows that show it (the mirror's, and those popped out of it).
    @ObservationIgnored var windows: () -> [NSWindow] = { [] }

    init(_ e: CloudEnvironment) { environment = e }

    /// An answer to `token`'s question; `kept` is the sign-in there is now.
    func take(_ q: CloudQuota?, askedBy token: String, kept: String?) {
        guard token == kept, link.trouble != .signedOut, link.trouble != .noEnvironment else { return }
        quotaToken = token
        if quota != q { quota = q }
    }

    /// Drops what was told to another sign-in than `kept`.
    func dropQuota(unless kept: String?) {
        guard quota != nil, kept == nil || kept != quotaToken else { return }
        quota = nil
        quotaToken = nil
        CloudHoursWarning.forget(environment.base)
        hoursPace = CloudHoursPace()
    }

    enum Screen: Equatable { case signedOut, noEnvironment, asleep, answer(CloudAnswer) }

    /// What it shows for the link; nil: as for any other host.
    func screen(connected: Bool) -> Screen? {
        if asleep { return .asleep }
        switch link.trouble {
        case .signedOut?: return .signedOut
        case .noEnvironment?: return .noEnvironment
        default: break
        }
        if let a = link.answer { return .answer(a) }
        return !connected && link.waiting ? .answer(.starting(ready: nil)) : nil
    }

    /// `start` as the link now is: one for as long as the screen says that
    /// it starts, whatever was shown before, and a new one the next time.
    func nextStart(connected: Bool, now: Date = Date()) -> CloudStart? {
        guard case .answer(.starting)? = screen(connected: connected) else { return nil }
        guard var s = start else { return CloudStart(link, now: now) }
        s.update(link, now: now)
        return s
    }

    /// When to ask again by itself after a poll: at the usual pace, at the
    /// starting one, ever more slowly, or not until the user says so.
    static func pause(_ s: CloudLink.State, failures: Int) -> TimeInterval {
        if s.trouble == .signedOut || s.trouble == .noEnvironment { return .infinity }
        switch s.answer {
        case .starting?: return CloudLink.askAgain
        case .busy?, .refused?: return .infinity
        case nil: return failures == 0 ? 0 : min(30, pow(2, Double(min(failures, 5)) - 1))
        }
    }
}

extension RemoteHostController {
    func startCloud() {
        guard let cloud, cloud.timer == nil else { return }
        CloudSleep.set(false, host.id)
        cloud.policy.wake(now: Date())
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.cloudTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        cloud.timer = t
        // Seen again, or used: it wakes at once.
        cloud.observers = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                          NSApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.cloud?.asleep == true { self?.cloudTick() } }
            }
        }
        cloud.observers.append(NotificationCenter.default.addObserver(forName: RepoWatchNotifier.cloudHoursOpened, object: nil, queue: .main) { [weak self] n in
            let id = n.userInfo?["host"] as? UUID
            MainActor.assumeIsolated {
                guard let self, id == self.host.id else { return }
                self.cloud?.windows().first?.makeKeyAndOrderFront(nil)
            }
        })
        cloud.monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] e in
            if let self, let c = self.cloud, c.asleep, let w = e.window, c.windows().contains(where: { $0 === w }) { self.wakeCloud() }
            return e
        }
    }

    func stopCloud() {
        guard let cloud else { return }
        cloud.timer?.invalidate()
        cloud.timer = nil
        cloud.observers.forEach(NotificationCenter.default.removeObserver)
        cloud.observers = []
        cloud.monitor.map(NSEvent.removeMonitor)
        cloud.monitor = nil
        cloud.signIn.cancel()
        CloudDialer.shared.closeHost(host.id)
        CloudSleep.set(false, host.id)
    }

    private func cloudTick() {
        guard let cloud else { return }
        refreshCloud()
        // Signed in again elsewhere: the connect window, another mirror.
        if !cloud.asleep, cloud.link.trouble == .signedOut, !cloud.signingIn,
           let kept = CloudTokenStore.load(cloud.environment.base), !kept.isOver() {
            retryCloud()
        }
        if cloud.policy.update(now: Date(), seen: CloudAttention.canSee(cloud.windows()), idle: CloudAttention.idle,
                               busy: cloudBusy, down: cloud.failures > 0) {
            setCloudAsleep(cloud.policy.asleep)
        }
        askCloudQuota()
    }

    /// Often for someone who can see it, seldom otherwise. It keeps no VM on.
    private func askCloudQuota() {
        guard let cloud, connected, !cloud.asleep, !cloud.held, !cloud.askingQuota else { return }
        let running = Set(listModel.profileRows.map(\.id).filter { runState(for: $0) == .running })
        guard cloud.hoursPace.isDue(now: Date(), hasHours: cloud.quota?.hours != nil, running: running,
                                     seen: CloudAttention.canSee(cloud.windows())) else { return }
        guard let token = CloudTokenStore.load(cloud.environment.base)?.token else { return }
        cloud.askingQuota = true
        Task { @MainActor in
            defer { cloud.askingQuota = false }
            // One that failed changes nothing: the last count stays.
            guard let q = try? await BromureCloud.quota(cloud.environment) else { return }
            cloud.take(q, askedBy: token, kept: CloudTokenStore.load(cloud.environment.base)?.token)
            self.warnOfHours()
        }
    }

    private func warnOfHours() {
        guard let cloud, let h = cloud.quota?.hours else { return }
        let base = cloud.environment.base
        let before = CloudHoursWarning.load(base)
        var now = before
        let tell = now.next(h) != nil
        if now != before { now.save(base) }
        guard tell else { return }
        let t = CloudHoursWarning.text(h)
        RepoWatchNotifier.shared.notifyCloudHours(host: host.id, title: host.name + ": " + t.title, body: t.body)
    }

    /// Left asleep or held: nothing is asked of it, so it isn't offered either.
    var cloudAtRest: Bool { cloud.map { $0.asleep || $0.held } ?? false }

    /// Files or a session on their way to or from it: asleep, they'd stop.
    private var cloudCopying: Bool {
        guard let cloud else { return false }
        return !outgoing.isEmpty || Date().timeIntervalSince(cloud.downloaded) < 60
            || UploadQueue.shared.items.contains { i in listModel.profileRows.contains { $0.id == i.profileID } }
            || TeleportCrossing.involves(host.id) { sessionStore.session($0) != nil }
    }

    /// An agent works, or asked the user something, or files are copied.
    private var cloudBusy: Bool {
        cloudCopying || sessionStore.sessions.contains { s in
            switch SessionHome.bucket(for: s, in: listModel) {
            case .working: return true
            // Not one that merely failed or was signed out: it can wait.
            case .needsYou: return s.providerError == nil && s.needsSignIn != true && (s.lastError ?? "").isEmpty
            default: return false
            }
        }
    }

    func wakeCloud() {
        guard let cloud, cloud.asleep else { return }
        cloud.policy.wake(now: Date())
        setCloudAsleep(false)
    }

    private func setCloudAsleep(_ on: Bool) {
        guard let cloud, cloud.asleep != on else { return }
        FatClientLog.log("cloud: \(host.connectLabel) \(on ? "left asleep" : "woken")")
        // The gate first: what stops below may dial again on its way out.
        CloudSleep.set(on, host.id)
        cloud.asleep = on
        if on {
            endStateStream()
            CloudDialer.shared.closeHost(host.id)
        } else { retryCloud() }
    }

    /// Nothing asks until the user does: not the state feed, not a chat, not
    /// a terminal in its own process. The gate is the one of sleep.
    private func holdCloud() {
        guard let cloud, !cloud.held else { return }
        cloud.held = true
        CloudSleep.set(true, host.id)
        endStateStream()
        CloudDialer.shared.closeHost(host.id)
    }

    /// Opened again from the connect window: a hold ends.
    func resumeCloud() {
        if cloud?.asleep == true { wakeCloud() } else if cloud?.held == true { retryCloud() }
    }

    /// Asks again now ("Try Again", signed in, woken).
    func retryCloud() {
        guard let cloud else { return }
        // Signing out forgot it; its terminals look it up.
        _ = CloudServers.open(cloud.environment)
        cloud.held = false
        CloudSleep.set(false, host.id)
        cloud.failures = 0
        cloud.nextAsk = .distantPast
        CloudLink.shared(for: host.id).set { $0 = .init() }
        cloud.start = nil
        cloud.dropQuota(unless: CloudTokenStore.load(cloud.environment.base)?.token)
        refreshCloud()
        pollOnce(force: true)
    }

    /// Whether this poll is to be left out.
    func cloudHoldsPoll(force: Bool) -> Bool {
        guard let cloud else { return false }
        return cloud.asleep || (!force && cloud.nextAsk > Date())
    }

    /// After each poll. True: the cloud server itself answered, which says
    /// nothing against the link.
    func cloudPolled(ok: Bool) -> Bool {
        guard let cloud else { return false }
        // This poll ended without an answer: that is no silence of a server
        // that loads the environment.
        if !ok { CloudLink.shared(for: host.id).set { if $0.answer?.isStarting == true { $0.waiting = false } } }
        refreshCloud()
        guard !cloud.asleep else { return true }
        let said = cloud.link.answer != nil
        cloud.failures = ok || said ? 0 : cloud.failures + 1
        let pause = CloudMirror.pause(cloud.link, failures: cloud.failures)
        cloud.nextAsk = pause == .infinity ? .distantFuture : Date().addingTimeInterval(pause)
        if pause == .infinity { holdCloud() }
        return said
    }

    private func refreshCloud() {
        guard let cloud else { return }
        let now = CloudLink.shared(for: host.id).now
        if cloud.link != now { cloud.link = now }
        if now.trouble == .signedOut || now.trouble == .noEnvironment { cloud.dropQuota(unless: nil) }
        let start = cloud.nextStart(connected: connected)
        if start != cloud.start { cloud.start = start }
    }

    func clearCloudNotice() {
        CloudLink.shared(for: host.id).set { $0.notice = nil }
        refreshCloud()
    }

    func signInToCloudAgain() {
        guard let cloud, !cloud.signingIn else { return }
        cloud.signingIn = true
        cloud.signInError = nil
        Task { @MainActor [weak self] in
            do {
                let me = try await cloud.signIn.run(cloud.environment.base)
                cloud.signingIn = false
                // Someone else's sign-in, or an environment that is gone.
                guard me.envs.contains(cloud.environment.env) else {
                    CloudLink.shared(for: self?.host.id ?? UUID()).set { $0.trouble = .noEnvironment }
                    self?.refreshCloud()
                    return
                }
                self?.retryCloud()
            } catch {
                cloud.signingIn = false
                cloud.signInError = error is CancellationError ? nil : error.localizedDescription
            }
        }
    }
}

// MARK: - What the window says

/// Over the stage: what only the user can mend, and a server that starts
/// before anything was shown.
struct CloudStatusView: View {
    @Bindable var controller: RemoteHostController
    let screen: CloudMirror.Screen
    /// Leaves the mirror for the connect window.
    var onLeave: () -> Void

    var body: some View {
        switch screen {
        case .signedOut:
            page("person.crop.circle.badge.exclamationmark", NSLocalizedString("Signed out", comment: "cloud"),
                 controller.cloud?.signInError
                    ?? String(format: NSLocalizedString("Your sign-in to %@ has ended.", comment: "cloud: server"), server)) {
                if controller.cloud?.signingIn == true {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser…").font(.callout).foregroundStyle(.secondary)
                    Button("Cancel") { controller.cloud?.signIn.cancel() }
                } else {
                    leave
                    Button("Sign In Again…") { controller.signInToCloudAgain() }.keyboardShortcut(.defaultAction)
                }
            }
        case .noEnvironment:
            page("icloud.slash", NSLocalizedString("This environment is gone", comment: "cloud"),
                 String(format: NSLocalizedString("%@ no longer has this environment for you.", comment: "cloud: server"), server)) { leave }
        case .asleep:
            page("moon.zzz", NSLocalizedString("Asleep", comment: "cloud"), Self.asleepText) {
                Button("Wake") { controller.wakeCloud() }.keyboardShortcut(.defaultAction)
            }
        case .answer(.starting):
            if let c = controller.cloud, let start = c.start ?? CloudStart(c.link) { CloudStartingView(start: start, onCancel: onLeave) }
        case .answer(let a):
            page(a.isBusy ? "server.rack" : "icloud.slash", a.text.title, a.text.detail) {
                leave
                if let u = a.manageURL {
                    Button("Manage Plan…") { NSWorkspace.shared.open(u) }
                }
                Button("Try Again") { controller.retryCloud() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    static var asleepText: String {
        NSLocalizedString("Nobody was looking, so Bromure stopped keeping it awake.", comment: "cloud")
    }

    private var server: String { controller.cloud?.environment.serverLabel ?? "" }
    private var leave: some View { Button("Back to Servers", action: onLeave) }

    private func page(_ symbol: String, _ title: String, _ detail: String,
                      @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 30)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            if !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 420).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) { buttons() }.padding(.top, 4)
        }
    }

    /// Counts the estimate down.
    struct StartingText: View {
        let ready: Date?
        var alignment = HorizontalAlignment.center
        var note = ""
        var body: some View {
            TimelineView(.periodic(from: .now, by: 5)) { _ in
                let t = CloudAnswer.starting(ready: ready).text
                VStack(alignment: alignment, spacing: 2) {
                    Text(t.title).font(.system(size: 13, weight: .semibold))
                    Text(t.detail + (note.isEmpty ? "" : " " + note)).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

extension CloudAnswer {
    var isBusy: Bool { if case .busy = self { return true } else { return false } }
    var isStarting: Bool { if case .starting = self { return true } else { return false } }
    /// Where to pay or change plans. Access turned off isn't to be bought.
    var manageURL: URL? {
        if case .refused(let code, _, let q) = self, code != "blocked" { return q?.manageURL } else { return nil }
    }
}
