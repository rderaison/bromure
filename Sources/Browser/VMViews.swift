import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
@preconcurrency import Virtualization

// MARK: - Drag-and-drop onto VM view

/// Wraps VZVirtualMachineView to accept file drags from macOS Finder.
/// Normal mouse/keyboard events pass through to VZVirtualMachineView because
/// AppKit's drag system walks up the view hierarchy when the child doesn't
/// register for dragged types.
final class VMDropTargetView: NSView {
    private let displayWidth: Int
    private let displayHeight: Int
    var onDrop: (([URL], Int, Int) -> Void)?
    var onDragEnter: ((Int, Int) -> Void)?
    var onDragMove: ((Int, Int) -> Void)?
    var onDragExit: (() -> Void)?
    /// Fires on each trackpad pinch tick. `magnification` is the per-event
    /// delta (positive = pinch-out = zoom in), coords are guest display-space.
    var onMagnify: ((Double, Int, Int) -> Void)?

    /// Throttle draggingUpdated to avoid flooding the vsock channel.
    private var lastMoveTime: CFAbsoluteTime = 0
    private static let moveThrottleInterval: CFAbsoluteTime = 0.05 // 50ms

    init(vmView: NSView, displayWidth: Int, displayHeight: Int) {
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])

        vmView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vmView)
        NSLayoutConstraint.activate([
            vmView.topAnchor.constraint(equalTo: topAnchor),
            vmView.bottomAnchor.constraint(equalTo: bottomAnchor),
            vmView.leadingAnchor.constraint(equalTo: leadingAnchor),
            vmView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        // Pinch-to-zoom: VZ's USB pointing device has no gesture channel, so
        // catch pinches here and forward each tick via GestureBridge. The
        // recognizer lives on the parent (rather than the VZ view) because
        // gesture recognizers on an NSView receive events from any subview.
        let magnify = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnify(_:)))
        addGestureRecognizer(magnify)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func guestCoordinates(for point: NSPoint) -> (Int, Int) {
        let guestX = Int(point.x * CGFloat(displayWidth) / bounds.width)
        let guestY = Int((bounds.height - point.y) * CGFloat(displayHeight) / bounds.height)
        return (guestX, guestY)
    }

    private func guestCoordinates(from sender: NSDraggingInfo) -> (Int, Int) {
        guestCoordinates(for: convert(sender.draggingLocation, from: nil))
    }

    @objc private func handleMagnify(_ recognizer: NSMagnificationGestureRecognizer) {
        switch recognizer.state {
        case .began:
            recognizer.magnification = 0
        case .changed:
            let delta = Double(recognizer.magnification)
            // Reset so the next .changed reads as a pure delta, not cumulative.
            recognizer.magnification = 0
            // Threshold above the recognizer's noise floor. NSMagnificationGesture
            // can emit micro-changes alongside legitimate two-finger scroll on
            // some trackpads, which then ship as Ctrl+wheel to Chromium and
            // visibly zoom the page during a normal scroll. A real pinch
            // moves at least a percent or two per .changed tick.
            guard abs(delta) > 0.005 else { return }
            let (gx, gy) = guestCoordinates(for: recognizer.location(in: self))
            onMagnify?(delta, gx, gy)
        default:
            break
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let (x, y) = guestCoordinates(from: sender)
        onDragEnter?(x, y)
        lastMoveTime = CFAbsoluteTimeGetCurrent()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastMoveTime >= Self.moveThrottleInterval {
            let (x, y) = guestCoordinates(from: sender)
            onDragMove?(x, y)
            lastMoveTime = now
        }
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragExit?()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty else { return false }

        let (guestX, guestY) = guestCoordinates(from: sender)
        onDrop?(urls, guestX, guestY)
        return true
    }
}

// MARK: - Helpers

/// Subclass of `NSView` that hosts the masked dropTarget for native-chrome
/// mode and reports when the cursor leaves the visible content area. The
/// `inVisibleRect` tracking option means the area rebinds on every resize,
/// so live-resizing the window doesn't leave a stale bounds.
final class NativeChromeCropper: NSView {
    var onExit: (() -> Void)?

    override func updateTrackingAreas() {
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        super.updateTrackingAreas()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onExit?()
    }
}

/// VZVirtualMachineView that diverts precise trackpad scrolling to the
/// guest's scroll-agent (a uinput high-resolution wheel device) instead
/// of VZ's USB wheel path, which quantizes every gesture into whole
/// clicks — the single most VM-feeling artefact of the stock input
/// stack. Momentum events carry `hasPreciseScrollingDeltas` too, so the
/// whole native deceleration curve flows through. Falls back to the VZ
/// path transparently while the bridge isn't connected (old base image,
/// kill switch) and for devices without precise deltas (physical mouse
/// wheels), whose clicky deltas the USB path already represents fine.
final class PrecisionScrollVMView: VZVirtualMachineView {
    weak var scrollBridge: PrecisionScrollBridge?
    weak var pointerBridge: GuestPointerBridge?
    weak var gpuFrameView: HostGPUFrameView?
    /// A shared VM maps output-local coordinates into its full X root.
    var pointerCoordinateTransform: ((Double, Double) -> (x: Double, y: Double))?
    /// The owner serializes focus acknowledgment before forwarding input.
    var inputForwarder: ((Bool, @escaping () -> Void) -> Void)?
    private var pointerButtons = 0
    private var pointerTracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        pointerBridge != nil || super.acceptsFirstMouse(for: event)
    }



    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        guard pointerBridge != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerTracking = area
    }

    private func sendPointer(_ event: NSEvent, button: Int = 0, down: Bool? = nil) -> Bool {
        guard let bridge = pointerBridge else { return false }
        guard inputReady else { return true }
        if let down {
            if down { pointerButtons |= button } else { pointerButtons &= ~button }
        }
        let p = convert(event.locationInWindow, from: nil)
        let normalized = gpuFrameView?.normalizedGuestPoint(convert(p, to: gpuFrameView))
            ?? (x: Double(p.x / max(bounds.width, 1)), y: Double(1 - p.y / max(bounds.height, 1)))
        if down != nil, UserDefaults.standard.bool(forKey: "vm.traceGPUFrames") {
            print("[GPU pointer] window=\(window?.windowNumber ?? -1) bridge=\(ObjectIdentifier(bridge)) buttons=\(pointerButtons) t=\(ProcessInfo.processInfo.systemUptime) point=\(p) bounds=\(bounds) normalized=\(normalized) active=\(String(describing: gpuFrameView?.activeScanoutSize)) retained=\(gpuFrameView?.isHoldingResizeFrame ?? false) crop=\(gpuFrameView?.hiddenTopRows ?? 0)")
        }
        let buttons = pointerButtons
        let send = { [weak self] in
            guard let self else { return }
            let rootPoint = self.pointerCoordinateTransform?(normalized.x, normalized.y) ?? normalized
            bridge.send(x: rootPoint.x, y: rootPoint.y, buttons: buttons, immediately: down != nil)
        }
        if let inputForwarder { inputForwarder(down != nil || buttons != 0, send) } else { send() }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardKeyDown(event) } }
        else { super.keyDown(with: event) }
    }

    override func keyUp(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardKeyUp(event) } }
        else { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputReady else { return }
        if let inputForwarder { inputForwarder(true) { [weak self] in self?.forwardFlagsChanged(event) } }
        else { super.flagsChanged(with: event) }
    }

    private func forwardFlagsChanged(_ event: NSEvent) { super.flagsChanged(with: event) }
    private func forwardKeyDown(_ event: NSEvent) { super.keyDown(with: event) }
    private func forwardKeyUp(_ event: NSEvent) { super.keyUp(with: event) }

    override func mouseMoved(with event: NSEvent) { if !sendPointer(event) { super.mouseMoved(with: event) } }
    override func mouseDragged(with event: NSEvent) { if !sendPointer(event) { super.mouseDragged(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { if !sendPointer(event) { super.rightMouseDragged(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { if !sendPointer(event) { super.otherMouseDragged(with: event) } }
    override func mouseUp(with event: NSEvent) { if !sendPointer(event, button: 1, down: false) { super.mouseUp(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !sendPointer(event, button: 2, down: false) { super.rightMouseUp(with: event) } }
    override func otherMouseUp(with event: NSEvent) { if !sendPointer(event, button: 4, down: false) { super.otherMouseUp(with: event) } }


    /// When true, the view declines first-responder status so the
    /// native-tabs address bar can win the focus race after ⌘T / ⌘L. The
    /// VZ view is otherwise sticky: it reclaims first responder the moment
    /// AppKit re-walks the key-view loop (e.g. when the outgoing tab's
    /// field is torn down), which strands the user's keystrokes in the
    /// guest's hidden Chromium omnibox instead of the macOS URL field.
    /// Refusing the role outright is more reliable than repeatedly
    /// re-grabbing the field out from under it. Cleared as soon as the
    /// user clicks back into the page (mouseDown), which is the natural
    /// signal that they want to interact with the guest again.
    var declinesFirstResponder = false

    /// Gates ALL pointer/keyboard input to the guest until the native-tabs
    /// manager (tab-agent + TabBridge) is up. Defaults true (legacy / non-
    /// native-chrome sessions are never gated); the native-chrome path sets
    /// it false at session start and flips it true once the first tab list
    /// arrives. Without this, an early click lands in the guest before the
    /// tab bar exists — focus/first-responder machinery then has nothing to
    /// hand off to and the session wedges.
    var inputReady = true

    override var acceptsFirstResponder: Bool {
        if declinesFirstResponder || !inputReady { return false }
        return pointerBridge != nil || super.acceptsFirstResponder
    }

    override func resignFirstResponder() -> Bool {
        // The base view refuses to resign while the guest holds keyboard
        // focus (e.g. the user is typing in a page). That veto is exactly
        // what blocks ⌘T from moving focus to the native URL field: when
        // the VZ view is the current first responder, `makeFirstResponder`
        // can't take it away. While we've asked it to decline, run the
        // base cleanup but force the resignation through so the address
        // field can take over. acceptsFirstResponder (false meanwhile)
        // then keeps it from immediately reclaiming the role.
        let base = super.resignFirstResponder()
        return declinesFirstResponder ? true : base
    }

    override func mouseDown(with event: NSEvent) {
        // Swallow clicks until the tab manager is up — a click that reaches
        // the guest before the native tab bar exists wedges focus handling.
        guard inputReady else { return }
        declinesFirstResponder = false
        window?.makeFirstResponder(self)
        if !sendPointer(event, button: 1, down: true) { super.mouseDown(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard inputReady else { return }
        if !sendPointer(event, button: 2, down: true) { super.rightMouseDown(with: event) }
    }

    override func otherMouseDown(with event: NSEvent) {
        guard inputReady else { return }
        if !sendPointer(event, button: 4, down: true) { super.otherMouseDown(with: event) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // VZ claims command chords before AppKit walks its menus. Give
        // app actions first refusal in both native-tabs and legacy mode,
        // while preserving in-page editing/zoom/find in the guest.
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods.contains(.command), !mods.contains(.control),
           !BrowserSession.nativeChromeGuestEditingKeys.contains(key) {
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
            // A disabled Print action must never open Chromium's hidden dialog.
            if mods == [.command], key == "p" { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Framebuffer rows above the page viewport (native-chrome inset, in
    /// guest device pixels). CDP wheel events are addressed in viewport
    /// coordinates, so the cursor's y is shifted up by this much.
    var viewportInsetPixels = 0

    /// A point in this view's coordinates → guest device pixels relative
    /// to the page viewport's top-left. With
    /// `automaticallyReconfiguresDisplay` the guest framebuffer is exactly
    /// this view at the window's backing scale.
    func guestViewportPoint(_ p: NSPoint) -> (x: Double, y: Double) {
        let scale = Double(max(window?.backingScaleFactor ?? 2, 1))
        let x = Double(p.x) * scale
        let y = Double(bounds.height - p.y) * scale - Double(viewportInsetPixels)
        return (x: max(0, x), y: max(0, y))
    }

    override func scrollWheel(with event: NSEvent) {
        if let bridge = scrollBridge, bridge.canSend,
           event.hasPreciseScrollingDeltas {
            let p = guestViewportPoint(convert(event.locationInWindow, from: nil))
            let mods = event.modifierFlags
            bridge.sendScroll(
                dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                x: p.x, y: p.y,
                shift: mods.contains(.shift), ctrl: mods.contains(.control), alt: mods.contains(.option))
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Depth-first search for the first `NSTextField` under `view`. Used to find
/// the native address bar from a ⌘L handler without the caller needing to
/// know where the tab-bar accessory got embedded.
func findFirstField(_ view: NSView) -> NSTextField? {
    if let field = view as? NSTextField { return field }
    for sub in view.subviews {
        if let f = findFirstField(sub) { return f }
    }
    return nil
}
