import AppKit
import SwiftUI

// MARK: - A cloud environment that starts
//
// What is known of a start: the server's estimate, given anew with each
// answer, then its silence while it loads the environment. The bar shows
// that and nothing made up beyond it: it never goes back, and never arrives
// before the environment does.

/// How far a start is.
struct CloudStart: Equatable {
    enum Stage: Equatable { case server, environment }

    let began: Date
    private(set) var stage: Stage
    private var ready: Date?
    /// Where the bar was at `stamp`, the last change; it moves on from there.
    private var from = 0.0
    private var stamp: Date

    /// The part of the bar that is the server's; the rest is the
    /// environment's, less what only its arrival fills.
    static let serverShare = 0.8
    static let most = 0.97
    /// An answer that takes longer than this is the environment being
    /// loaded: "starting" is said at once.
    static let silence: TimeInterval = 4

    /// Nil when the link doesn't say that anything starts.
    init?(_ link: CloudLink.State, now: Date = Date()) {
        guard let (stage, ready) = Self.read(link, now) else { return nil }
        began = now
        stamp = now
        self.stage = stage
        self.ready = ready
    }

    private static func read(_ link: CloudLink.State, _ now: Date) -> (Stage, Date?)? {
        let silent = link.waitingSince.map { now.timeIntervalSince($0) >= silence } ?? false
        if case .starting(let ready)? = link.answer { return (silent ? .environment : .server, ready) }
        return link.answer == nil && link.waiting ? (.environment, nil) : nil
    }

    mutating func update(_ link: CloudLink.State, now: Date = Date()) {
        guard let (stage, ready) = Self.read(link, now), stage != self.stage || ready != self.ready else { return }
        from = fraction(now)
        if self.stage == .server, stage == .environment { from = max(from, Self.serverShare) }
        stamp = now
        self.stage = stage
        self.ready = ready
    }

    /// 0...1, never less than before.
    func fraction(_ now: Date = Date()) -> Double {
        let t = max(0, now.timeIntervalSince(stamp))
        func near(_ end: Double, _ pace: Double) -> Double { from + max(0, end - from) * (1 - exp(-t / pace)) }
        switch stage {
        case .environment: return near(Self.most, 20)
        case .server:
            // At an even pace to the estimate, which it is then late for.
            guard let ready, ready > stamp else { return near(Self.serverShare, 45) }
            let end = Self.serverShare * 0.95
            return from + max(0, end - from) * min(1, t / ready.timeIntervalSince(stamp))
        }
    }

    var title: String {
        stage == .server ? NSLocalizedString("Starting a server", comment: "cloud: a stage of starting")
                         : NSLocalizedString("Loading your environment", comment: "cloud: a stage of starting")
    }

    func left(_ now: Date = Date()) -> String {
        if now.timeIntervalSince(began) > 240 || (stage == .environment && now.timeIntervalSince(stamp) > 60) {
            return NSLocalizedString("Taking longer than usual.", comment: "cloud: a server is starting")
        }
        return CloudAnswer.estimate(stage == .server ? ready : now.addingTimeInterval(30), now: now)
    }
}

/// The page shown for it.
struct CloudStartingView: View {
    let start: CloudStart
    var onCancel: () -> Void
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 0) {
            CloudStackArt(stage: start.stage, still: still)
                .frame(width: 220, height: 176)
                .accessibilityHidden(true)
            Text(NSLocalizedString("Starting your cloud environment…", comment: "cloud"))
                .font(.system(size: 20, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 18)
            TimelineView(.periodic(from: .now, by: 1)) { c in
                let f = start.fraction(c.date)
                VStack(spacing: 9) {
                    LayerBar(fraction: f, still: still)
                        .frame(height: 6)
                        .accessibilityElement()
                        .accessibilityLabel(start.title)
                        .accessibilityValue(Text(f, format: .percent.precision(.fractionLength(0))))
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(start.title)
                        Spacer(minLength: 0)
                        Text(start.left(c.date)).foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                }
            }
            .frame(width: 340)
            .padding(.top, 22)
            Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction).padding(.top, 26)
        }
        .padding(24)
    }
}

// MARK: - The picture

/// A server, the environment on it, and the cloud over both. What is there
/// is lit, and light passes over what is being made.
private struct CloudStackArt: View {
    let stage: CloudStart.Stage
    let still: Bool

    var body: some View {
        ZStack {
            Ellipse()
                .fill(EllipticalGradient(colors: [Color.accentColor.opacity(0.26), Color.accentColor.opacity(0.09), Color.accentColor.opacity(0)]))
                .frame(width: 250, height: 190)
            slab(lit: stage == .environment, active: stage == .server).offset(y: 48)
            slab(lit: false, active: stage == .environment).offset(y: 12)
            Image(systemName: "cloud.fill")
                .font(.system(size: 50, weight: .medium))
                .foregroundStyle(LinearGradient(colors: [.white, Color(red: 0.80, green: 0.89, blue: 1)], startPoint: .top, endPoint: .bottom))
                .shadow(color: Color.accentColor.opacity(0.55), radius: 12, y: 7)
                .offset(y: -40)
        }
    }

    @ViewBuilder private func slab(lit: Bool, active: Bool) -> some View {
        ZStack {
            Slab(lit: lit || (active && still))
            if active, !still { LayerSweep(content: Slab(lit: true)) }
        }
        .frame(width: 150, height: 92)
    }
}

/// A rounded plate seen from above at an angle.
private struct Slab: View {
    let lit: Bool
    @Environment(\.colorScheme) private var scheme
    private static let depth = 11

    var body: some View {
        ZStack {
            ForEach((1...Self.depth).reversed(), id: \.self) { i in
                plate.foregroundStyle(lit ? Color(red: 0.13, green: 0.30, blue: 0.78) : unlit(0.66, 0.24)).offset(y: CGFloat(i))
            }
            plate.foregroundStyle(lit
                ? LinearGradient(colors: [Color(red: 0.45, green: 0.80, blue: 1), Color(red: 0.25, green: 0.47, blue: 0.98)], startPoint: .topLeading, endPoint: .bottomTrailing)
                : LinearGradient(colors: [unlit(0.90, 0.42), unlit(0.80, 0.33)], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .offset(y: -CGFloat(Self.depth) / 2)
    }

    /// A cool grey, as bright as that in light and in dark.
    private func unlit(_ light: Double, _ dark: Double) -> Color {
        let v = scheme == .dark ? dark : light
        return Color(red: v * 0.95, green: v * 0.98, blue: v * 1.06)
    }

    private var plate: some View {
        RoundedRectangle(cornerRadius: 17, style: .continuous)
            .frame(width: 96, height: 96)
            .rotationEffect(.degrees(45))
            .scaleEffect(x: 1, y: 0.56)
            .frame(width: 150, height: 80)
    }
}

// MARK: - The bar, in Core Animation

/// A bar that fills, light passing along it. Between two values it is moved
/// by the render server, so that a value a second is a steady move.
struct LayerBar: NSViewRepresentable {
    var fraction: Double
    var still: Bool
    func makeNSView(context: Context) -> BarLayerView { BarLayerView() }
    func updateNSView(_ v: BarLayerView, context: Context) { v.set(fraction, still: still) }
}

final class BarLayerView: NSView {
    private let fill = CALayer(), paint = CAGradientLayer(), glint = CAGradientLayer()
    private var fraction = 0.0
    private var still = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        fill.masksToBounds = true
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        for g in [paint, glint] {
            g.startPoint = CGPoint(x: 0, y: 0.5)
            g.endPoint = CGPoint(x: 1, y: 0.5)
        }
        paint.colors = [CGColor(red: 0.25, green: 0.47, blue: 0.98, alpha: 1), CGColor(red: 0.40, green: 0.80, blue: 1, alpha: 1)]
        glint.colors = [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0.55), CGColor(gray: 1, alpha: 0)]
        fill.addSublayer(paint)
        fill.addSublayer(glint)
        layer?.addSublayer(fill)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(_ f: Double, still: Bool) {
        let moved = f != fraction
        fraction = min(1, max(0, f))
        if still != self.still { self.still = still; shine() }
        if moved { place(over: still || window == nil ? 0 : 1) }
    }

    private func place(over seconds: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(seconds == 0)
        CATransaction.setAnimationDuration(seconds)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        // Round at the start too: never narrower than high.
        fill.bounds = CGRect(x: 0, y: 0, width: max(bounds.height, bounds.width * fraction), height: bounds.height)
        CATransaction.commit()
    }

    /// Runs only in a window: a layer taken out of one loses its animations.
    private func shine() {
        glint.removeAnimation(forKey: "shine")
        glint.isHidden = still
        guard window != nil, !still, bounds.width > 0 else { return }
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = -glint.bounds.width
        a.toValue = bounds.width + glint.bounds.width
        a.duration = 2.2
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        glint.add(a, forKey: "shine")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let r = bounds.height / 2
        layer?.cornerRadius = r
        fill.cornerRadius = r
        fill.position = CGPoint(x: 0, y: bounds.midY)
        paint.frame = bounds
        glint.bounds = CGRect(x: 0, y: 0, width: 90, height: bounds.height)
        glint.position = CGPoint(x: -90, y: bounds.midY)
        CATransaction.commit()
        place(over: 0)
        shine()
    }

    override func updateLayer() { layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor }
    override var wantsUpdateLayer: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); needsLayout = true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
