import SwiftUI
import QuartzCore
#if os(macOS)
import AppKit
typealias OrbBaseView = NSView
#else
import UIKit
typealias OrbBaseView = UIView
#endif

// MARK: - Shared status views
//
// Small SwiftUI views used by both the macOS windows and the shared boards
// (coding kanban, automation run window), extracted from UnifiedSessionWindow
// so the iOS fat client can compile them.

/// unpeel-style staggered "typing" dots shown while the agent is working.
/// Small status dot overlaid on an agent's icon. Orange gently pulses while the
/// agent is working; green means it finished its turn; red means it's waiting
/// on the user. A thin ring keeps it legible over any icon/background.
struct AgentStatusDot: View {
    let status: AgentStatus

    private var color: Color {
        switch status {
        case .working:   return .orange
        case .done:      return .green
        case .needsInput: return .red
        }
    }
    private var help: String {
        switch status {
        case .working:   return NSLocalizedString("Working…", comment: "agent status dot")
        case .done:      return NSLocalizedString("Done", comment: "agent status dot")
        case .needsInput: return NSLocalizedString("Needs your input", comment: "agent status dot")
        }
    }
    /// The bare dot — a filled circle with a thin background-colored ring so it
    /// stays legible over any icon.
    private var dot: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .overlay(Circle().stroke(Color.platformWindowBackground, lineWidth: 1.2))
    }

    var body: some View {
        // Only the working dot animates. Done/needs-input render as a plain,
        // STEADY dot in a separate branch, so switching out of .working
        // destroys the animated view entirely — no lingering pulse on the
        // green/red dot. The pulse runs in Core Animation: a repeatForever
        // re-rendered the whole window on every frame of the display for as
        // long as any agent worked (12 % of a core for 8 of them).
        Group {
            if status == .working {
                dot.hidden().overlay(LayerPulse(color: color, diameter: 6,
                                                ring: Color.platformWindowBackground, ringWidth: 1.2,
                                                opacity: 0.5...1, scale: 0.82...1.12, duration: 0.98))
            } else {
                dot
            }
        }
        .help(help)
    }
}

/// A session's unread mark: the agent said something (it finished, or it's
/// asking) and nobody has looked yet. A small orb whose colours slowly turn,
/// with a soft glow -- read at a glance down a list, never loud. Still under
/// Reduce Motion. Shared by the Mac sidebar, the fat client and iOS.
struct UnreadMark: View {
    var size: CGFloat = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let colors: [Color] = [
        Color(red: 0.30, green: 0.55, blue: 1.00), Color(red: 0.62, green: 0.40, blue: 1.00),
        Color(red: 0.20, green: 0.80, blue: 0.95), Color(red: 0.30, green: 0.55, blue: 1.00),
    ]

    private func orb(_ angle: Double) -> some View {
        Circle()
            .fill(AngularGradient(colors: Self.colors, center: .center, angle: .degrees(angle)))
            .overlay(Circle().fill(RadialGradient(colors: [.white.opacity(0.55), .clear], center: .init(x: 0.32, y: 0.28),
                                                  startRadius: 0, endRadius: size * 0.55)))
            .frame(width: size, height: size)
            .shadow(color: Self.colors[0].opacity(0.55), radius: size * 0.45)
    }

    var body: some View {
        Group {
            if reduceMotion {
                orb(0)
            } else {
                // The turn runs in Core Animation: a TimelineView redrew it 20
                // times a second, and every redraw re-measured the sidebar it
                // sits in (784 measure passes in 2 s for 20 rows, none now).
                orb(0)
                    .hidden()
                    .overlay(TurningOrb(size: size, colors: Self.colors.map(CrossColor.cg)))
            }
        }
        .accessibilityLabel(NSLocalizedString("Unread", comment: "session list: the agent replied and the user hasn't looked"))
        .help(NSLocalizedString("Unread", comment: "session list: the agent replied and the user hasn't looked"))
    }
}


enum CrossColor {
    static func cg(_ c: Color) -> CGColor {
        #if os(macOS)
        NSColor(c).cgColor
        #else
        UIColor(c).cgColor
        #endif
    }
}

/// `UnreadMark`'s orb, turned by Core Animation: one turn every 6 s in the
/// render server, with no SwiftUI update at all while it turns.
private final class TurningOrbLayerView: OrbBaseView {
    private let turn = CAGradientLayer()
    private let shine = CAGradientLayer()
    private let size: CGFloat
    private let colors: [CGColor]

    init(size: CGFloat, colors: [CGColor]) {
        self.size = size
        self.colors = colors
        super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
        #if os(macOS)
        wantsLayer = true
        guard let base = layer else { return }
        #else
        let base = layer
        #endif
        turn.type = .conic
        turn.colors = colors
        turn.startPoint = CGPoint(x: 0.5, y: 0.5)
        turn.endPoint = CGPoint(x: 0.5, y: 0)
        turn.cornerRadius = size / 2
        turn.masksToBounds = true
        shine.type = .radial
        shine.colors = [CGColor(gray: 1, alpha: 0.55), CGColor(gray: 1, alpha: 0)]
        shine.startPoint = CGPoint(x: 0.32, y: 0.30)
        shine.endPoint = CGPoint(x: 0.32 + 0.55, y: 0.30 + 0.55)
        shine.cornerRadius = size / 2
        shine.masksToBounds = true
        base.shadowColor = colors.first
        base.shadowOpacity = 0.55
        base.shadowRadius = size * 0.45
        base.shadowOffset = .zero
        base.addSublayer(turn)
        base.addSublayer(shine)
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = 2 * Double.pi
        spin.duration = 6
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        turn.add(spin, forKey: "turn")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(macOS)
    override func layout() { super.layout(); place() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    #endif

    private func place() {
        let r = CGRect(x: 0, y: 0, width: size, height: size)
        turn.bounds = r
        turn.position = CGPoint(x: bounds.midX, y: bounds.midY)
        shine.frame = CGRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
    }
}

#if os(macOS)
private struct TurningOrb: NSViewRepresentable {
    let size: CGFloat
    let colors: [CGColor]
    func makeNSView(context: Context) -> TurningOrbLayerView { TurningOrbLayerView(size: size, colors: colors) }
    func updateNSView(_ v: TurningOrbLayerView, context: Context) {}
}
#else
private struct TurningOrb: UIViewRepresentable {
    let size: CGFloat
    let colors: [CGColor]
    func makeUIView(context: Context) -> TurningOrbLayerView { TurningOrbLayerView(size: size, colors: colors) }
    func updateUIView(_ v: TurningOrbLayerView, context: Context) {}
}
#endif

// MARK: - A dot that breathes, in Core Animation

/// A round dot going back and forth between two opacities (and sizes) for as
/// long as it's on screen, animated by the render server: SwiftUI evaluates
/// nothing while it runs, and nothing at all runs in a hidden window. What a
/// `repeatForever` animation costs instead is a render of its whole window,
/// every frame.
struct LayerPulse: View {
    var color: Color
    var diameter: CGFloat
    /// A stroke centred on the dot's edge.
    var ring: Color?
    var ringWidth: CGFloat = 0
    var opacity: ClosedRange<Double>
    var scale: ClosedRange<Double> = 1...1
    /// A glow in the dot's colour, this wide at the brightest.
    var glow: CGFloat = 0
    /// How far to the right it goes and comes back from.
    var travel: CGFloat = 0
    /// One way, in seconds.
    var duration: Double
    // Read so that the layer's colours are resolved again on a change.
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        PulseHost(look: self, scheme: scheme).allowsHitTesting(false)
    }
}

final class PulseLayerView: OrbBaseView {
    static let animationKey = "pulse"
    let dot = CALayer()
    private var look: LayerPulse

    init(_ look: LayerPulse) {
        self.look = look
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(dot)
        #else
        isUserInteractionEnabled = false
        layer.addSublayer(dot)
        #endif
        apply(look)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ look: LayerPulse) {
        if look.travel != self.look.travel { dot.removeAnimation(forKey: Self.animationKey) }
        self.look = look
        #if os(macOS)
        effectiveAppearance.performAsCurrentDrawingAppearance { paint() }
        #else
        traitCollection.performAsCurrent { paint() }
        #endif
        pulse()
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = look.diameter + look.ringWidth
        dot.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        dot.cornerRadius = side / 2
        dot.backgroundColor = CrossColor.cg(look.color)
        dot.borderWidth = look.ringWidth
        dot.borderColor = look.ring.map(CrossColor.cg)
        dot.shadowColor = CrossColor.cg(look.color)
        dot.shadowOffset = .zero
        dot.shadowOpacity = look.glow > 0 ? 0.6 : 0
        dot.shadowRadius = look.glow
        CATransaction.commit()
    }

    /// Runs only in a window: a layer taken out of one loses its animations.
    private func pulse() {
        guard window != nil else { dot.removeAnimation(forKey: Self.animationKey); return }
        guard dot.animation(forKey: Self.animationKey) == nil else { return }
        func move(_ key: String, _ from: Double, _ to: Double) -> CABasicAnimation {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.toValue = to
            return a
        }
        let all = CAAnimationGroup()
        all.animations = [move("opacity", look.opacity.lowerBound, look.opacity.upperBound)]
        if look.scale.lowerBound < look.scale.upperBound {
            all.animations?.append(move("transform.scale", look.scale.lowerBound, look.scale.upperBound))
        }
        if look.glow > 0 { all.animations?.append(move("shadowRadius", 0, look.glow)) }
        if look.travel > 0 { all.animations?.append(move("transform.translation.x", 0, look.travel)) }
        all.duration = look.duration
        all.autoreverses = true
        all.repeatCount = .infinity
        all.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        all.isRemovedOnCompletion = false
        // A slow breath: no need for the window server to redraw it at the
        // display's full rate.
        all.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 24)
        dot.add(all, forKey: Self.animationKey)
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    #if os(macOS)
    override func layout() { super.layout(); place() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); pulse() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); apply(look) }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    override func didMoveToWindow() { super.didMoveToWindow(); pulse() }
    #endif
}

#if os(macOS)
private struct PulseHost: NSViewRepresentable {
    let look: LayerPulse
    let scheme: ColorScheme
    func makeNSView(context: Context) -> PulseLayerView { PulseLayerView(look) }
    func updateNSView(_ v: PulseLayerView, context: Context) { v.apply(look) }
}
#else
private struct PulseHost: UIViewRepresentable {
    let look: LayerPulse
    let scheme: ColorScheme
    func makeUIView(context: Context) -> PulseLayerView { PulseLayerView(look) }
    func updateUIView(_ v: PulseLayerView, context: Context) { v.apply(look) }
}
#endif

// MARK: - A ring that turns, and light passing, in Core Animation

/// Three tenths of a circle, turning: drawn once, turned by the render server.
struct LayerSpinner: View {
    var color: Color
    var lineWidth: CGFloat
    /// One turn, in seconds.
    var period: Double

    var body: some View { SpinnerHost(look: self).allowsHitTesting(false) }
}

final class SpinnerLayerView: OrbBaseView {
    static let animationKey = "turn"
    let arc = CAShapeLayer()
    private let period: Double

    init(_ look: LayerSpinner) {
        period = look.period
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(arc)
        #else
        isUserInteractionEnabled = false
        layer.addSublayer(arc)
        #endif
        arc.fillColor = nil
        arc.lineCap = .round
        arc.strokeEnd = 0.3
        apply(look)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ look: LayerSpinner) {
        arc.strokeColor = CrossColor.cg(look.color)
        arc.lineWidth = look.lineWidth
    }

    private func turn() {
        guard window != nil else { arc.removeAnimation(forKey: Self.animationKey); return }
        guard arc.animation(forKey: Self.animationKey) == nil else { return }
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        #if os(macOS)
        a.toValue = -2 * Double.pi   // clockwise: y goes up here
        #else
        a.toValue = 2 * Double.pi
        #endif
        a.duration = period
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        arc.add(a, forKey: Self.animationKey)
    }

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let side = min(bounds.width, bounds.height)
        arc.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arc.path = CGPath(ellipseIn: arc.bounds, transform: nil)
        #if os(macOS)
        arc.contentsScale = window?.backingScaleFactor ?? 2
        #else
        arc.contentsScale = traitCollection.displayScale
        #endif
        CATransaction.commit()
    }

    #if os(macOS)
    override func layout() { super.layout(); place() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); place(); turn() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    override func didMoveToWindow() { super.didMoveToWindow(); place(); turn() }
    #endif
}

#if os(macOS)
private struct SpinnerHost: NSViewRepresentable {
    let look: LayerSpinner
    func makeNSView(context: Context) -> SpinnerLayerView { SpinnerLayerView(look) }
    func updateNSView(_ v: SpinnerLayerView, context: Context) { v.apply(look) }
}

/// `content` seen only where a band of light passes, left to right, over and
/// over. For an overlay on the same content, dimmed: the view is drawn once
/// and only its mask moves, in the render server.
struct LayerSweep<Content: View>: NSViewRepresentable {
    let content: Content
    func makeNSView(context: Context) -> SweepLayerView<Content> { SweepLayerView(content) }
    func updateNSView(_ v: SweepLayerView<Content>, context: Context) { v.host.rootView = content }
}

final class SweepLayerView<Content: View>: NSView {
    let host: NSHostingView<Content>
    let band = CAGradientLayer()

    init(_ content: Content) {
        host = NSHostingView(rootView: content)
        super.init(frame: .zero)
        wantsLayer = true
        host.sizingOptions = []   // the dimmed content underneath gives the size
        addSubview(host)
        band.colors = [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0)]
        band.startPoint = CGPoint(x: -0.55, y: 0.5)
        band.endPoint = CGPoint(x: -0.05, y: 0.5)
        layer?.mask = band
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        host.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.frame = bounds
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { band.removeAnimation(forKey: "sweep"); return }
        guard band.animation(forKey: "sweep") == nil else { return }
        func move(_ key: String, _ from: CGFloat, _ to: CGFloat) -> CABasicAnimation {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = NSValue(point: NSPoint(x: from, y: 0.5))
            a.toValue = NSValue(point: NSPoint(x: to, y: 0.5))
            return a
        }
        let all = CAAnimationGroup()
        all.animations = [move("startPoint", -0.55, 1.05), move("endPoint", -0.05, 1.55)]
        all.duration = 1.8
        all.repeatCount = .infinity
        all.isRemovedOnCompletion = false
        all.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
        band.add(all, forKey: "sweep")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#else
private struct SpinnerHost: UIViewRepresentable {
    let look: LayerSpinner
    func makeUIView(context: Context) -> SpinnerLayerView { SpinnerLayerView(look) }
    func updateUIView(_ v: SpinnerLayerView, context: Context) { v.apply(look) }
}
#endif
