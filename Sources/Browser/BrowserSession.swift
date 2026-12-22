import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
import SwiftUI
@preconcurrency import Virtualization

/// A single browser window backed by a VM.
/// This is a plain Swift class (not NSObject) to avoid VZ dispatch source
/// lifetime issues with ObjC ivar destruction.
final class BrowserSession {
    var rendererDisplayName: String {
        guard let graphics = (graphicsOverride ?? warmVM?.graphicsSession) else { return "Software" }
        if !graphics.isRendererRunning { return "GPU unavailable" }
        return usesMetalRenderer ? "Metal" : "Starting GPU"
    }

    let id = UUID()
    var warmVM: VMPool.WarmVM?
    var graphicsOverride: HostGraphicsSession?
    var serviceRoot: BrowserSession?
    var sharedOwner: SharedBrowserVMOwner?
    var sharedWindowID: Int?
    let sessionConfig: VMConfig
    var usesMetalRenderer: Bool {
        guard !closing, let graphics = (graphicsOverride ?? warmVM?.graphicsSession) else { return false }
        return graphics.isRendererRunning && graphics.backendName == "virgl" && graphics.deliveredFrameCount > 0
    }
    let window: NSWindow
    var vmView: VZVirtualMachineView?
    var onClosed: ((BrowserSession) -> Void)?
    var onOpenInProfile: ((URL) -> Void)?
    var closing = false
    var vmCleanupStarted = false
    var teardownTask: Task<Void, Never>?
    var confirmed = false
    var remembersWindowSize = false
    static var windowCount = 0
    var delegateHelper: SessionDelegateHelper?
    var fileTransferBridge: FileTransferBridge?
    var credentialBridge: CredentialBridge?
    var fileDrawerModel: FileDrawerModel?
    var linkSenderBridge: LinkSenderBridge?
    var mtlsReloadBridge: MTLSReloadBridge?
    var filePickerBridge: FilePickerBridge?
    var webcamBridge: WebcamBridge?
    var phishingAnalysisBridge: PhishingAnalysisBridge?
    var vpnBridge: VPNBridge?
    var networkRefreshBridge: NetworkRefreshBridge?
    var cdpBridge: CDPBridge?
    var tabBridge: TabBridge?
    var nativeTabBar: NativeTabBarChrome?
    var nativeChromeKeyMonitor: Any?
    var nativeChromeFlagsMonitor: Any?
    var nativeChromeKeyUpMonitor: Any?
    /// Swallows macOS-generated `isARepeat == true` keyDowns aimed at
    /// the session window so VZ doesn't forward them as discrete USB
    /// HID presses (which would bypass the X server's autorepeat at
    /// the rate we set in xinitrc and cap typing speed at macOS's
    /// KeyRepeat).
    var keyRepeatFilterMonitor: Any?
    var shellBridge: ShellBridge?
    var traceBridge: TraceBridge?
    var cloudTraceUploader: CloudTraceUploader?
    var cloudTraceEnforced: Bool = false
    var keyboardBridge: KeyboardBridge?
    var cjkInputBridge: CJKInputBridge?
    var gestureBridge: GestureBridge?
    var scrollBridge: PrecisionScrollBridge?
    var pointerBridge: GuestPointerBridge?
    var autoSuspend: VMAutoSuspend?
    var traceWindow: NSWindow?
    var traceRecordButton: NSButton?
    private var managedRecordingBanner: NSTitlebarAccessoryViewController?
    var warpButton: NSButton?
    var warpPulseTimer: Timer?
    var effectsPanel: NSWindow?
    var effectsAccessory: NSTitlebarAccessoryViewController?
    var rendererStatusTimer: Timer?
    var rendererStatusLabel: NSTextField?
    var rendererStatusIcon: NSImageView?
    var rendererStatusContainer: NSView?
    var splitView: NSSplitView?
    var drawerHost: NSView?
    var hasFileTransfer = false
    var hasWebcam = false
    /// Whether this session runs in native-tabs mode (host-drawn chrome).
    /// The Bookmarks menu is only meaningful here.
    let isNativeChrome: Bool
    let profile: Profile?
    var webcamEffects: WebcamEffects
    var webcamDeviceID: String?

    /// Last bookmark tree mirrored from the guest, used to paint the menu
    /// instantly on open while a fresh copy is fetched in the background.
    var cachedBookmarkTree: TabBridge.BookmarkTree?

    /// Last session-history lists mirrored from the guest, for instant paint.
    var cachedHistory: TabBridge.HistoryLists?

    init(warmVM: VMPool.WarmVM, config: VMConfig, profile: Profile? = nil, virusTotalAPIKey: String? = nil, blockThreats: Bool = false, blockUnscannable: Bool = false, serviceRoot: BrowserSession? = nil, sharedWindowID: Int? = nil, graphicsOverride: HostGraphicsSession? = nil) {
        self.warmVM = warmVM
        self.sessionConfig = config
        self.serviceRoot = serviceRoot
        self.sharedWindowID = sharedWindowID
        self.graphicsOverride = graphicsOverride
        self.profile = profile
        self.isNativeChrome = config.nativeChrome
        self.webcamEffects = config.webcamEffects
        self.webcamDeviceID = config.webcamDeviceID
        BrowserSession.windowCount += 1

        let vmView = PrecisionScrollVMView()
        vmView.virtualMachine = warmVM.vm
        // Native-chrome mode wants the macOS-app feel: ⌘-Tab switches apps,
        // ⌘-Q quits Bromure, ⌘-Space opens Spotlight, etc. Letting VZ
        // capture system keys would funnel those to Chromium instead.
        // Non-native mode keeps the legacy behaviour where the guest sees
        // every key.
        vmView.capturesSystemKeys = !config.nativeChrome
        vmView.automaticallyReconfiguresDisplay = warmVM.graphicsSession == nil
        self.vmView = vmView
        MainActor.assumeIsolated {
        if let graphics = graphicsOverride ?? warmVM.graphicsSession,
           let gpuView = try? HostGPUFrameView(gpuFrame: vmView.bounds) {
            gpuView.autoresizingMask = [.width, .height]
            gpuView.guestDisplayScale = Double(VMConfig.resolvedDisplayScale())
            gpuView.limitsStartupScale = true
            gpuView.hiddenTopRows = config.nativeChromeInset
            gpuView.displaySizeChanged = { [weak graphics] width, height in
                graphics?.resizeDisplay(width: width, height: height)
            }
            vmView.addSubview(gpuView)
            vmView.gpuFrameView = gpuView
            graphics.observeCursor { [weak gpuView] cursor in
                DispatchQueue.main.async { gpuView?.presentCursor(cursor) }
            }
            graphics.observeFrames { [weak gpuView] surface in
                DispatchQueue.main.async {
                    if let surface { try? gpuView?.present(surface) }
                    else { gpuView?.discardFrame() }
                }
            }
        }


        }

        // Both renderer paths use framebuffer pixels. Convert both axes to
        // points once, using the same scale sent to Chromium.
        let displayScale = CGFloat(max(VMConfig.resolvedDisplayScale(), 1))
        let windowWidth = CGFloat(config.displayWidth) / displayScale
        let windowHeight = CGFloat(config.displayHeight) / displayScale

        // Wrap vmView in a drop target that accepts file drags from macOS.
        // The drop target — and the VZ scanout — span the FULL framebuffer,
        // including the native-chrome inset; in that mode the macOS host
        // hides the top inset rows behind a clipping cropper, which keeps
        // Chromium completely unmodified inside the VM.
        let totalDisplayHeight = config.displayHeight + config.nativeChromeInset
        let dropTarget = VMDropTargetView(vmView: vmView, displayWidth: config.displayWidth, displayHeight: totalDisplayHeight)

        // Native-chrome cropper. The dropTarget is sized `visible_pts +
        // inset_pts` tall and pinned to the cropper's bottom; the top
        // `inset_pts` extends above the cropper and is clipped by
        // masksToBounds. As the user resizes the window the cropper's height
        // tracks the window content area while the dropTarget stays
        // `cropper.height + inset_pts`, so VZ keeps reconfiguring the guest
        // display to (W, visible + inset). Chromium's tab strip + omnibox
        // always live in the hidden inset, regardless of resize.
        let cropperOrDropTarget: NSView
        let croppingCropper: NativeChromeCropper?
        if config.nativeChromeInset > 0 {
            let dpr = max(CGFloat(VMConfig.resolvedDisplayScale()), 1)
            let insetPts = CGFloat(config.nativeChromeInset) / dpr

            let cropper = NativeChromeCropper()
            cropper.wantsLayer = true
            cropper.layer?.masksToBounds = true
            cropper.translatesAutoresizingMaskIntoConstraints = false
            dropTarget.translatesAutoresizingMaskIntoConstraints = false
            cropper.addSubview(dropTarget)
            NSLayoutConstraint.activate([
                dropTarget.leadingAnchor.constraint(equalTo: cropper.leadingAnchor),
                dropTarget.trailingAnchor.constraint(equalTo: cropper.trailingAnchor),
                dropTarget.bottomAnchor.constraint(equalTo: cropper.bottomAnchor),
                dropTarget.heightAnchor.constraint(
                    equalTo: cropper.heightAnchor,
                    constant: insetPts
                ),
            ])
            cropperOrDropTarget = cropper
            croppingCropper = cropper
        } else {
            cropperOrDropTarget = dropTarget
            croppingCropper = nil
        }

        // If file transfer is enabled, set up the bridge and show drawer alongside VM
        var contentView: NSView = cropperOrDropTarget
        if config.enableFileTransfer {
            if let serviceRoot {
                self.fileDrawerModel = serviceRoot.fileDrawerModel
            } else if let socketDevices = warmVM.vm.socketDevices as? [VZVirtioSocketDevice],
                      let socketDevice = socketDevices.first {
                let bridge = MainActor.assumeIsolated { FileTransferBridge(socketDevice: socketDevice) }
                let model = MainActor.assumeIsolated { FileDrawerModel(virusTotalAPIKey: virusTotalAPIKey, blockThreats: blockThreats, blockUnscannable: blockUnscannable) }
                MainActor.assumeIsolated { model.attach(bridge: bridge) }
                self.fileTransferBridge = bridge
                self.fileDrawerModel = model
            }
            if let model = self.fileDrawerModel {
                let drawerView = FileDrawerView(model: model)
                let hostView = NSHostingView(rootView: drawerView)
                hostView.setFrameSize(NSSize(width: 280, height: windowHeight))

                let split = NSSplitView()
                split.isVertical = true
                split.dividerStyle = .thin
                split.addSubview(cropperOrDropTarget)
                split.addSubview(hostView)
                split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
                split.setHoldingPriority(.defaultHigh, forSubviewAt: 1)
                self.splitView = split
                self.drawerHost = hostView
                hostView.isHidden = true
                self.hasFileTransfer = true
                contentView = split

            }
        }

        // Wrap content in a border view if profile has a color
        if let profile, let profileColor = profile.color {
            let borderColor = Self.nsColor(for: profileColor)
            let borderWidth: CGFloat = 3

            let borderView = NSView()
            borderView.wantsLayer = true
            borderView.layer?.borderColor = borderColor.cgColor
            borderView.layer?.borderWidth = borderWidth

            borderView.addSubview(contentView)
            contentView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                contentView.topAnchor.constraint(equalTo: borderView.topAnchor, constant: borderWidth),
                contentView.bottomAnchor.constraint(equalTo: borderView.bottomAnchor, constant: -borderWidth),
                contentView.leadingAnchor.constraint(equalTo: borderView.leadingAnchor, constant: borderWidth),
                contentView.trailingAnchor.constraint(equalTo: borderView.trailingAnchor, constant: -borderWidth),
            ])
            contentView = borderView
        }

        let window = NSWindow(
            contentRect: NSRect(
                x: 0, y: 0,
                width: windowWidth,
                height: windowHeight
            ),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        // Session/VM ownership outlives an individual shared window close.
        window.isReleasedWhenClosed = false

        if let profile {
            window.title = String(format: NSLocalizedString("Bromure — %@", comment: ""), profile.name)
        } else {
            window.title = NSLocalizedString("Bromure — Chromium", comment: "")
        }

        window.contentView = contentView
        window.contentMinSize = NSSize(width: 800, height: 600)
        window.animationBehavior = .none
        if profile?.settings.blockScreenCapture == true {
            window.sharingType = .none
        }
        self.window = window
        MainActor.assumeIsolated { installRendererStatus() }

        // Filter macOS-generated key-repeat events targeting this VM
        // window. VZ's USB HID path forwards every keyDown — including
        // `isARepeat` ones — which makes the X server inside the guest
        // see discrete keystrokes instead of a held key, bypassing the
        // server's own `xset r rate`.
        let windowID = ObjectIdentifier(window)
        keyRepeatFilterMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.isARepeat,
                  let evWin = event.window,
                  ObjectIdentifier(evWin) == windowID
            else { return event }
            // Only the VM's HID path needs repeats suppressed (the guest
            // does its own autorepeat). When a native AppKit text control
            // holds focus — the native-tabs address bar's field editor is
            // an NSTextView — the repeat belongs to it: swallowing it would
            // break held-key deletion / arrow navigation in the URL field.
            if evWin.firstResponder is NSText { return event }
            return nil
        }

        // Add a sidebar toggle button in the titlebar for file transfer
        if hasFileTransfer {
            let accessory = NSTitlebarAccessoryViewController()
            let button = NSButton(
                image: NSImage(systemSymbolName: "sidebar.trailing", accessibilityDescription: "Toggle File Drawer")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleFileDrawerAction(_:))
            )
            button.bezelStyle = NSButton.BezelStyle.recessed
            button.toolTip = NSLocalizedString("Toggle File Drawer", comment: "")
            accessory.view = button
            accessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(accessory)
        }

        // Set up link sender bridge (vsock port 5300) for cross-profile URL opening.
        // Reuse the socket device from file transfer, or grab it fresh.
        let linkSocketDevice: VZVirtioSocketDevice? = {
            if let socketDevices = warmVM.vm.socketDevices as? [VZVirtioSocketDevice] {
                return socketDevices.first
            }
            return nil
        }()

        if serviceRoot == nil {
        // Credential bridge — when passkeys or passwords are enabled
        if (config.enablePasskeys || config.enablePasswords), let dev = linkSocketDevice {
            let credBridge = MainActor.assumeIsolated {
                let bridge = CredentialBridge(socketDevice: dev, window: window)
                bridge.windowProvider = { [weak self] in
                    guard let self else { return nil }
                    return self.sharedOwner?.presentationWindow ?? (self.closing ? nil : self.window)
                }
                bridge.enablePasskeys = config.enablePasskeys
                bridge.enablePasswords = config.enablePasswords
                bridge.onKillSession = { [weak self] in
                    guard let self else { return }
                    self.confirmed = true
                    if let owner = self.sharedOwner { Task { await owner.shutdown() } }
                    else { self.window.close() }
                }
                if config.enablePasswords {
                    bridge.onConnectICloudPasswords = { [weak self] in
                        let delegate = NSApp.delegate as? GUIAppDelegate
                        return await delegate?.getOrConnectICloudPasswords(window: self?.sharedOwner?.presentationWindow ?? self?.window)
                    }
                }
                return bridge
            }
            self.credentialBridge = credBridge
        }

        // Phishing analysis bridge — when phishing guard is enabled
        if config.phishingWarning, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { PhishingAnalysisBridge(socketDevice: dev) }
            self.phishingAnalysisBridge = bridge
        }

        // Corporate-guard's `openExternalInPrivate` flow reuses LinkSender
        // infrastructure (vsock port 5300 + host-side bridge) to hand URLs
        // back to the profile picker. Force the bridge on when a managed
        // profile requires it, even if the user's own profile flag is off —
        // this mirrors the guest-side override in VMPool.swift.
        let managedForcesLinkSender: Bool = {
            guard let pid = profile?.id,
                  let mp = ManagedProfileStore.shared.profile(id: pid),
                  case .bool(let b) = mp.settings["openExternalInPrivate"]
            else { return false }
            return b
        }()
        if (config.enableLinkSender || managedForcesLinkSender), let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { LinkSenderBridge(socketDevice: dev) }
            MainActor.assumeIsolated {
                bridge.onOpenInProfile = { [weak self] url in
                    self?.onOpenInProfile?(url)
                }
            }
            self.linkSenderBridge = bridge
        }

        // mTLS-reload bridge (vsock port 5320). Also unconditional — only
        // the guest-side agent knows whether to dial in, and it only
        // starts when config-agent ran install_managed_mtls. The
        // listener sits idle for non-managed sessions.
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { MTLSReloadBridge(socketDevice: dev) }
            self.mtlsReloadBridge = bridge
        }

        // Set up file picker bridge (vsock port 5600) for host-side file upload dialogs.
        // Uses the existing FileTransferBridge (port 5100) to send the actual file data.
        if config.enableFileTransfer, let dev = linkSocketDevice {
            let fpBridge = MainActor.assumeIsolated { FilePickerBridge(socketDevice: dev) }
            MainActor.assumeIsolated {
                fpBridge.onSendFile = { [weak self] url in
                    self?.fileTransferBridge?.sendFile(url: url)
                }
            }
            self.filePickerBridge = fpBridge

            // Wire drag hover: notify guest extension so it can highlight dropzones
            dropTarget.onDragEnter = { [weak self] guestX, guestY in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragEnter(guestX: guestX, guestY: guestY)
                }
            }
            dropTarget.onDragMove = { [weak self] guestX, guestY in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragMove(guestX: guestX, guestY: guestY)
                }
            }
            dropTarget.onDragExit = { [weak self] in
                MainActor.assumeIsolated {
                    self?.filePickerBridge?.sendDragExit()
                }
            }

            // Wire drag-and-drop: send files via port 5100, metadata via port 5600
            dropTarget.onDrop = { [weak self] urls, guestX, guestY in
                MainActor.assumeIsolated {
                    guard let self, let fpBridge = self.filePickerBridge else { return }
                    for url in urls {
                        self.fileTransferBridge?.sendFile(url: url)
                    }
                    fpBridge.sendDrop(files: urls, guestX: guestX, guestY: guestY)
                }
            }
        }

        // Set up webcam bridge (vsock port 5400) for camera sharing.
        if config.enableWebcam, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { WebcamBridge(socketDevice: dev, cameraID: config.webcamDeviceID, quality: config.webcamQuality, effects: config.webcamEffects) }
            self.webcamBridge = bridge
            self.hasWebcam = true

            // Show/hide effects button when guest starts/stops using the camera
            MainActor.assumeIsolated {
                bridge.onStreamingChanged = { [weak self] streaming in
                    MainActor.assumeIsolated {
                        self?.setEffectsButtonVisible(streaming)
                        self?.autoSuspend?.setWebcamStreaming(streaming)
                    }
                }
            }
        }

        // Set up VPN bridge for dynamic VPN control.
        // Only created when a VPN is enabled in the profile — when disabled,
        // no button, no agent interaction, full isolation.
        if config.vpnMode != .none, let dev = linkSocketDevice {
            // VPN toggle button in the titlebar (shared by WARP and WireGuard)
            let vpnButton = NSButton(
                image: NSImage(systemSymbolName: "powerplug", accessibilityDescription: "VPN Status")!,
                target: nil,
                action: #selector(GUIAppDelegate.toggleWarpAction(_:))
            )
            vpnButton.bezelStyle = NSButton.BezelStyle.recessed
            vpnButton.toolTip = "VPN: checking\u{2026}"
            vpnButton.contentTintColor = .secondaryLabelColor
            self.warpButton = vpnButton

            let vpnAccessory = NSTitlebarAccessoryViewController()
            vpnAccessory.view = vpnButton
            vpnAccessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(vpnAccessory)

            MainActor.assumeIsolated {
                let bridge = VPNBridge(socketDevice: dev, mode: config.vpnMode)
                bridge?.onStateChanged = { [weak self] state in
                    self?.updateWarpButton(state: state)
                }
                self.vpnBridge = bridge
            }
        }

        // Set up CDP bridge for automation (Puppeteer/Playwright access).
        if config.enableAutomation || (warmVM.graphicsSession?.outputCapacity ?? 1) > 1, let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { CDPBridge(socketDevice: dev) }
            self.cdpBridge = bridge
        }

        } else {
            self.cdpBridge = serviceRoot?.cdpBridge
        }

        // Native-chrome mode: hide Chromium's tab strip + omnibox (guest runs
        // `chromium --app=URL`) and render tabs + address bar as SwiftUI
        // titlebar accessories driven by tab-agent.py over vsock 5810.
        if config.nativeChrome, let dev = linkSocketDevice {
            MainActor.assumeIsolated {
                let tabModel = NativeTabBarModel()
                let bridge: TabBridge
                if let parent = serviceRoot?.tabBridge, let sharedWindowID {
                    bridge = TabBridge(parent: parent, windowID: sharedWindowID)
                } else {
                    bridge = TabBridge(socketDevice: dev)
                }
                self.tabBridge = bridge

                // Gate guest input until the tab manager is up (see
                // PrecisionScrollVMView.inputReady). An early click — before
                // tab-agent connects and the native tab bar exists — otherwise
                // wedges the focus machinery. Released on the first tab list,
                // with a timeout backstop so a stalled tab-agent can't lock the
                // user out of the VM forever.
                vmView.inputReady = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak vmView] in
                    vmView?.inputReady = true
                }

                bridge.onTabsChanged = { [weak tabModel, weak vmView, weak window] tabs in
                    if !tabs.isEmpty, let vmView, !vmView.inputReady {
                        // First real tab list: the VZ view is live. Ungate input
                        // AND make it first responder. The input gate kept it
                        // from accepting first responder during boot, and nothing
                        // else grabs it, so without this the page never gets
                        // keyboard focus until the user clicks it — and VZ only
                        // delivers proper held-key autorepeat while it's first
                        // responder (hold a key → no repeat until you click in).
                        // Don't steal focus on later updates (the user may be in
                        // the URL bar): one-shot, guarded on !inputReady.
                        vmView.inputReady = true
                        window?.makeFirstResponder(vmView)
                    }
                    tabModel?.setTabs(tabs)
                }
                // Browser-chrome chords the guest grabbed (VM had keyboard
                // focus) and bounced back — run the same host action the key
                // monitor would for the app-focused case.
                bridge.onShortcut = { [weak self] key in
                    self?.performNativeChromeShortcut(key)
                }
                // Warm the bookmark cache as soon as Chromium is up, so the
                // Bookmarks menu is already populated on its first open — a
                // menu-bar menu won't repaint after menuNeedsUpdate returns,
                // so an open-time async fetch would otherwise show empty.
                bridge.onConnected = { [weak self, weak bridge] in
                    guard let self, let bridge else { return }
                    Task { @MainActor in
                        if let tree = await bridge.fetchBookmarks() {
                            self.cachedBookmarkTree = tree
                        }
                        if let lists = await bridge.fetchHistory() {
                            self.cachedHistory = lists
                        }
                    }
                }
                // Any host-initiated tab action (URL submit, ⌘T, click, …)
                // should resume a paused VM so the command isn't stranded
                // in the vsock buffer.
                bridge.onWillSend = { [weak self] in
                    self?.autoSuspend?.resumeForAPIRequest()
                }
                tabModel.onActivate = { [weak bridge, weak tabModel] id in
                    // Mark active locally first so the URL bar's "active tab"
                    // lookup is immediately correct, even if the guest takes
                    // a tick to echo the focus change back.
                    tabModel?.markActiveLocally(id)
                    bridge?.activate(id: id)
                }
                tabModel.onClose    = { [weak bridge] id in bridge?.close(id: id) }
                tabModel.onReload   = { [weak bridge] id in bridge?.reload(id: id) }
                tabModel.onBack     = { [weak bridge] id in bridge?.back(id: id) }
                tabModel.onForward  = { [weak bridge] id in bridge?.forward(id: id) }
                tabModel.fetchHistorySuggestions = { [weak bridge] query in
                    await bridge?.historySuggestions(query: query) ?? []
                }
                tabModel.fetchCertificate = { [weak bridge] origin in
                    guard let bridge else { return [] }
                    return await bridge.fetchCertificate(origin: origin)
                }
                tabModel.onWillFocusAddressField = { [weak vmView] in
                    vmView?.declinesFirstResponder = true
                }
                tabModel.onNewTab = { [weak bridge, weak tabModel, weak window, weak vmView] in
                    // Pre-emptively resign current first responder so
                    // vmView isn't holding focus while the new pill is
                    // being constructed. Telling vmView to decline first
                    // responder keeps it from reclaiming focus once the
                    // outgoing field is torn down; ActiveTabPill then picks
                    // up the flag below via shouldFocusOnAppear and
                    // self-focuses its address field, with forceFocusURLField
                    // as a backstop.
                    vmView?.declinesFirstResponder = true
                    window?.makeFirstResponder(nil)
                    bridge?.newTab(url: "about:blank")
                    tabModel?.pendingFocusOnActiveChange = true
                    Self.forceFocusURLField(window: window, model: tabModel)
                }
                tabModel.onNavigate = { [weak bridge, weak tabModel, weak window, weak vmView] raw in
                    guard let bridge, let tabModel else { return }
                    let url = Self.normalizeNavigation(raw)
                    // Prefer the active tab, then the first tab. Only spawn a
                    // new --app window if there genuinely is no tab to
                    // navigate — e.g. user hit Enter before Chromium had
                    // reported anything.
                    if let id = tabModel.activeTab?.id ?? tabModel.tabs.first?.id {
                        // Optimistically flag the tab as navigating *before*
                        // any guest round-trip. There's a visible delay before
                        // the guest acks the new URL and Chromium repaints;
                        // lighting up the pill's progress fill the instant the
                        // user hits Enter is what masks it. beginNavigating
                        // clears itself when the guest first reports the new
                        // URL (which lands right as rendering starts), or after
                        // a safety timeout.
                        tabModel.beginNavigating(id)
                        bridge.navigate(id: id, url: url)
                    } else {
                        bridge.newTab(url: url)
                    }
                    // Safari hands keyboard focus back to the page on Enter:
                    // the URL bar resigns and the content view becomes first
                    // responder. Clear the decline flag (the focus machinery
                    // parks it true while grabbing the URL bar) so vmView is
                    // eligible again, then make it first responder.
                    vmView?.declinesFirstResponder = false
                    if let window, let vmView { window.makeFirstResponder(vmView) }
                }

                // Profile chip: the window's profile, and a menu that
                // opens other profiles' windows or manages the roster.
                // All actions resolve through the app delegate.
                if let profile {
                    tabModel.profileName = profile.name
                    tabModel.profileID = profile.id
                    tabModel.profileColor = profile.color
                    let delegate = { NSApp.delegate as? GUIAppDelegate }
                    tabModel.profileIsManaged = delegate()?.state.profileManager.isManaged(profile.id) ?? false
                    let pid = profile.id
                    tabModel.onOpenDifferentProfile = { delegate()?.chooseProfileAndOpen() }
                    tabModel.onManageProfiles = { delegate()?.profileEditor.presentPicker() }
                    tabModel.onEditProfile = { delegate()?.profileEditor.presentSettings(forProfileID: pid) }
                    tabModel.onDeleteProfile = { delegate()?.profileEditor.confirmDelete(profileID: pid) }
                }

                let chrome = NativeTabBarChrome(model: tabModel)
                self.nativeTabBar = chrome
                chrome.install(on: window)

                // The cropping NSView fires `onExit` whenever the cursor
                // crosses out of the visible content area into the toolbar.
                // VZ's mouse tracking still fires on dropTarget's hidden top
                // (it extends above the cropper to render Chromium's tab/
                // URL inset), so without this Chromium would keep "seeing"
                // the cursor at the very top of the page and trigger any
                // y=0 hover dropdown. Send a CDP mouseMoved to (-1,-1) so
                // Chromium tears down the hover state.
                croppingCropper?.onExit = { [weak bridge] in bridge?.parkMouse() }

                // ⌘T / ⌘W / ⌘L / ⌘R — since app-mode Chromium no longer has a
                // tab strip or omnibox, we own the keyboard shortcuts.
                // Installed as a local monitor so we only swallow events for
                // this window.
                //
                // Routing, in priority order:
                //   1. ⌃⌘ chords → AppKit (system territory: ⌃⌘F fullscreen).
                //   2. ⌘ + non-printing keys (arrows, delete, return, …) →
                //      pass through; they're line/word editing chords in
                //      guest text fields and in the address bar.
                //   3. Host-handled browser shortcuts (⌘T, ⌘W, ⌘L, …,
                //      ⌘H, ⇧⌘H, ⌥⌘H) → handled here, swallowed.
                //   4. ⌘H → Hide Bromure (macOS), ⌥⌘H → Hide Others,
                //      ⇧⌘H → guest History page (chrome://history). All
                //      three are dispatched host-side in the switch below.
                //   5. In-page editing / zoom chords (⌘C/V/X/A/Z, ⌘=/-/0) →
                //      to the guest, or to the address field's editor when
                //      it has focus.
                //  5b. Bookmark chords ⇧⌘B / ⌘D → to the guest (⌃⇧B/⌃D:
                //      toggle the bookmarks bar / bookmark the tab). ⌥⌘B
                //      falls through to the Bookmark Manager menu item.
                //   6. Anything else ⌘-shaped → offered to the app's main
                //      menu (⌘N, ⌘O, ⌥⌘B, ⌘M, ⌘, and ⌘Q live there — the
                //      VZ view would otherwise claim the chord before
                //      AppKit walks the menu), then swallowed so stray
                //      shortcuts never reach the VM and trigger Chromium
                //      UI in the hidden chrome region.
                //
                // Structure: inspect primitives (chars, modifier flags, window
                // identity) synchronously in the monitor block, then fire
                // side effects on a @MainActor Task. This avoids ever
                // capturing the non-Sendable NSEvent across an actor boundary.
                let windowID = ObjectIdentifier(window)
                self.nativeChromeKeyMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .keyDown
                ) { [weak self, weak window] event in
                    guard event.modifierFlags.contains(.command) else { return event }
                    // When the VZ view holds keyboard focus, AppKit can hand us
                    // the keyDown with a nil (or non-matching) event.window —
                    // the guest has effectively "captured" the keyboard — which
                    // would slip ⌘-chords straight through to Chromium. Fall
                    // back to the key-window identity so we still own the
                    // shortcut for whichever session window is frontmost.
                    let belongsHere: Bool = {
                        if let w = event.window { return ObjectIdentifier(w) == windowID }
                        return NSApp.keyWindow.map { ObjectIdentifier($0) == windowID } ?? false
                    }()
                    guard belongsHere else { return event }
                    guard let key = event.charactersIgnoringModifiers?.lowercased(),
                          !key.isEmpty
                    else { return event }

                    // Snapshot modifiers off `event` (non-Sendable) so the
                    // @MainActor Task can route ⌘H vs ⌥⌘H without capturing
                    // the event itself. Caps Lock / numeric-pad / function
                    // flags aren't chord modifiers — without stripping them
                    // the exact-match comparisons below fail (e.g. every
                    // shortcut goes dead while Caps Lock is on).
                    let modifiers = event.modifierFlags
                        .intersection(.deviceIndependentFlagsMask)
                        .subtracting([.capsLock, .numericPad, .function])

                    // 1. System chords.
                    if modifiers.contains(.control) { return event }

                    // 2. Non-printing keys: NSEvent function-key range
                    // (arrows, Home/End, page up/down, F-keys) plus
                    // delete, return, tab, escape.
                    if let scalar = key.unicodeScalars.first,
                       scalar.value >= 0xF700
                        || key == "\u{7f}" || key == "\r"
                        || key == "\t" || key == "\u{1b}" {
                        return event
                    }

                    // 3. Host-handled shortcuts. Exact-modifier match so
                    // e.g. ⇧⌘T doesn't trigger the ⌘T handler. "h" is
                    // host-handled in three flavours (⌘H Hide Bromure,
                    // ⌥⌘H Hide Others, ⇧⌘H guest History). "{" / "}" are
                    // ⇧⌘[ / ⇧⌘] (prev/next tab) — Shift is baked into the
                    // brace character, so the chord carries .shift.
                    let handled: Bool = {
                        guard Self.nativeChromeShortcutKeys.contains(key) else { return false }
                        switch key {
                        case "h":
                            return modifiers == [.command]
                                || modifiers == [.command, .option]
                                || modifiers == [.command, .shift]
                        case "{", "}":
                            return modifiers == [.command] || modifiers == [.command, .shift]
                        default:
                            return modifiers == [.command]
                        }
                    }()

                    // 5. Editing / zoom chords for the guest (⇧ variants
                    // included: ⇧⌘Z redo, ⇧⌘V paste-without-format,
                    // ⇧⌘= zoom in).
                    if !handled,
                       Self.nativeChromeGuestEditingKeys.contains(key),
                       modifiers == [.command] || modifiers == [.command, .shift] {
                        // When the address field is being edited these
                        // belong to its field editor, not the page — but
                        // the VZ view claims ⌘+letter chords before AppKit
                        // walks the Edit menu, so dispatch the menu
                        // ourselves and swallow on success.
                        if let window, window.firstResponder is NSTextView,
                           NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                            return nil
                        }
                        return event
                    }

                    // 5b. Bookmark chords → straight to the guest, which
                    // sees ⌃⇧B / ⌃D after the Cmd↔Ctrl swap (toggle the
                    // bookmarks bar / bookmark the tab). ⇧⌘B (not plain ⌘B)
                    // so ⌥⌘B still falls through to the Bookmark Manager
                    // menu item below. The Bookmarks menu's click path
                    // injects the same chord; here we just let the real key
                    // ride the VZ view's own ⌘+letter forwarding.
                    if !handled,
                       (modifiers == [.command] && key == "d")
                        || (modifiers == [.command, .shift] && key == "b") {
                        return event
                    }

                    // 6. Unhandled ⌘ chord: main menu gets first refusal,
                    // then it dies here.
                    if !handled {
                        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                        return nil
                    }

                    Task { @MainActor [weak self, modifiers] in
                        guard let self else { return }
                        switch key {
                        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                            // Safari/Chrome convention: ⌘N switches to the
                            // Nth tab; ⌘9 jumps to the LAST tab regardless
                            // of count. Translate to a host-side activate
                            // (which also marks the tab active locally).
                            guard let tabModel = self.nativeTabBar?.model,
                                  let bridge = self.tabBridge else { return }
                            let n = Int(key) ?? 0
                            let tabs = tabModel.tabs
                            guard !tabs.isEmpty else { break }
                            let target = (n == 9) ? tabs.last! : tabs[min(n - 1, tabs.count - 1)]
                            tabModel.markActiveLocally(target.id)
                            bridge.activate(id: target.id)
                        case "h":
                            // ⇧⌘H → guest History page. Plain ⌘H is the macOS
                            // Hide shortcut here, so History moves to ⇧⌘H and
                            // navigates the active tab to chrome://history
                            // (what Ctrl+H does in Chromium).
                            if modifiers == [.command, .shift] {
                                if let bridge = self.tabBridge,
                                   let id = self.nativeTabBar?.model.activeTab?.id
                                            ?? self.nativeTabBar?.model.tabs.first?.id {
                                    bridge.navigate(id: id, url: "chrome://history/")
                                }
                                break
                            }
                            // ⌘H → Hide Bromure, ⌥⌘H → Hide Others. Defer a
                            // runloop tick: a direct call from within keyDown
                            // processing races the hide and loses.
                            let hideOthers = (modifiers == [.command, .option])
                            DispatchQueue.main.async {
                                if hideOthers {
                                    NSApp.hideOtherApplications(nil)
                                } else {
                                    NSApp.hide(nil)
                                }
                            }
                        default:
                            // ⌘T / ⌘W / ⌘L / ⌘R / ⌘[ / ⌘] and ⇧⌘[ / ⇧⌘]
                            // ("{"/"}") — shared with the guest-bounce path so
                            // the focus-grab can't drift.
                            self.performNativeChromeShortcut(key)
                        }
                    }
                    return nil
                }

                // Always forward modifier-state changes (Cmd / Ctrl / Shift /
                // Option presses & releases) to vmView even when something
                // else (typically the address field after a ⌘T) holds the
                // first responder. Otherwise modifier release events get
                // delivered to NSTextField, which doesn't forward them — so
                // the guest's keyboard state gets stuck "Cmd held". A
                // subsequent scroll then carries the stale Cmd state on the
                // guest side and Chromium zooms instead of scrolling.
                self.nativeChromeFlagsMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .flagsChanged
                ) { [weak vmView, weak window] event in
                    guard let vmView, let window,
                          let eventWindow = event.window,
                          ObjectIdentifier(eventWindow) == windowID,
                          window.firstResponder !== vmView
                    else { return event }
                    vmView.flagsChanged(with: event)
                    return event
                }

                // Same idea for regular key RELEASES, but scoped tightly. When
                // a bounced shortcut (⌘T/⌘L/…) moves focus to the address
                // field, the key-up for the chord's letter is delivered to that
                // field, not the VZ view — so the guest never sees the release,
                // the key sticks "down" in its X server, and autorepeats forever
                // (type in a page, ⌘L, then endless "l" pours into the field).
                // Only forward when a native TEXT FIELD holds focus (its field
                // editor is an NSText) — i.e. exactly the field-stole-the-keyup
                // case. Forwarding more broadly (whenever the VZ view merely
                // isn't first responder, e.g. the neutral state right after a
                // fresh load) suppresses the guest's own autorepeat, so a held
                // key stops repeating. A key-up the guest never saw a key-down
                // for is a no-op, so this never injects characters; `return
                // event` lets the field still process its own key-ups.
                self.nativeChromeKeyUpMonitor = NSEvent.addLocalMonitorForEvents(
                    matching: .keyUp
                ) { [weak vmView, weak window] event in
                    guard let vmView, let window,
                          let eventWindow = event.window,
                          ObjectIdentifier(eventWindow) == windowID,
                          window.firstResponder is NSText
                    else { return event }
                    vmView.keyUp(with: event)
                    return event
                }
            }
        }

        if serviceRoot == nil {
        // Network refresh bridge (vsock port 5703) — always attached so the
        // guest agent has something to connect to. Registered with the host
        // NWPathMonitor watcher only in bridged mode, where DHCP renewal on
        // host network changes actually matters (NAT mode is handled by vmnet).
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { NetworkRefreshBridge(socketDevice: dev) }
            self.networkRefreshBridge = bridge
            if warmVM.bootedNetworkMode != "nat" {
                MainActor.assumeIsolated {
                    HostNetworkWatcher.shared.register(bridge)
                }
            }
        }

        // Set up shell bridge for debug command execution (BROMURE_DEBUG_CLAUDE only).
        if config.enableAutomation,
           ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil,
           let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { ShellBridge(socketDevice: dev) }
            self.shellBridge = bridge
        }

        // On a managed profile, any non-disabled traceLevel means cloud
        // trace: the session streams to the org's analytics endpoint, can't
        // be stopped, and never writes to disk. The manifest's traceLevel
        // is the only knob — there's no separate `cloudTrace` block.
        let managed = profile.flatMap { ManagedProfileStore.shared.profile(id: $0.id) }
        let managedTraceLevel = (managed == nil) ? .disabled : (profile?.settings.traceLevel ?? .disabled)
        let enforced = managedTraceLevel != .disabled
        let cloudPolicy: CloudTracePolicy = enforced
            ? CloudTracePolicy(
                enabled: true,
                endpoint: CloudTracePolicy.defaultEndpoint,
                level: managedTraceLevel.cloudLevel,
            )
            : .disabled
        self.cloudTraceEnforced = enforced

        // Set up trace bridge for HTTP trace capture.
        if (config.traceLevel != .disabled || enforced), let dev = linkSocketDevice {
            // Enforced tracing always starts recording; user-tracing respects
            // the per-profile auto-start preference.
            let autoStart = enforced || (profile?.settings.traceAutoStart ?? true)
            let bridge = MainActor.assumeIsolated {
                // Enforced recording is upload-only: keep events in memory so
                // they can flow to the cloud uploader without ever touching
                // disk. No local SQLite file, no WAL, no shm.
                let b = TraceBridge(socketDevice: dev, inMemory: enforced)
                if !autoStart { b.isRecording = false }
                return b
            }
            self.traceBridge = bridge

            // Wire the cloud uploader before anything has a chance to publish.
            // We install a compound onNewEvent handler so the existing trace
            // viewer (which reads from `store` directly) keeps working and
            // the uploader gets the same event stream.
            if enforced,
               let mp = managed,
               let identity = InstallIdentityStore.load(installId: mp.installId) {
                let ctx = CloudTraceUploader.SessionContext(
                    sessionId: UUID().uuidString,
                    profileId: mp.id,
                    installId: mp.installId,
                    orgSlug: mp.orgSlug,
                    userEmail: identity.userEmail,
                )
                if let uploader = CloudTraceUploader(ctx: ctx, policy: cloudPolicy) {
                    self.cloudTraceUploader = uploader
                    MainActor.assumeIsolated {
                        let existing = bridge.onNewEvent
                        bridge.onNewEvent = { event in
                            existing?(event)
                            uploader.ingest(event)
                        }
                    }
                }
            }

            // Record/pause button — uses a composed image with a red dot when recording
            let recording = autoStart
            let recordBtn = NSButton(
                image: Self.traceButtonImage(recording: recording),
                target: nil,
                action: #selector(GUIAppDelegate.toggleTraceRecordingAction(_:))
            )
            recordBtn.bezelStyle = NSButton.BezelStyle.recessed
            recordBtn.contentTintColor = enforced ? .systemRed
                : (recording ? .systemRed : .secondaryLabelColor)
            if enforced {
                recordBtn.isEnabled = false
                recordBtn.toolTip = String(
                    format: NSLocalizedString(
                        "Recording is enforced by your organization (%@).",
                        comment: "Tooltip on disabled trace toggle when cloud trace is policy-enforced",
                    ),
                    managed?.orgSlug ?? "",
                )
            } else {
                recordBtn.toolTip = recording
                    ? NSLocalizedString("Recording \u{2014} click to pause",
                                        comment: "Trace record button tooltip, recording")
                    : NSLocalizedString("Paused \u{2014} click to start recording",
                                        comment: "Trace record button tooltip, paused")
            }
            self.traceRecordButton = recordBtn

            let recordAccessory = NSTitlebarAccessoryViewController()
            recordAccessory.view = recordBtn
            recordAccessory.layoutAttribute = .trailing
            window.addTitlebarAccessoryViewController(recordAccessory)

            // Policy banner (leading titlebar accessory): persistent, visible,
            // explicit about who the data is going to. Only shown when cloud
            // trace is enforced — not for opt-in local tracing.
            if enforced, let mp = managed {
                let banner = Self.makeManagedRecordingBanner(orgSlug: mp.orgSlug)
                let accessory = NSTitlebarAccessoryViewController()
                accessory.view = banner
                accessory.layoutAttribute = .leading
                window.addTitlebarAccessoryViewController(accessory)
                self.managedRecordingBanner = accessory
            }

            // View trace button — opt-in local tracing only. Policy-enforced
            // recording hides the viewer entirely (no graph, no export): the
            // data belongs to the org, not the user, and mustn't surface in
            // the session window.
            if !enforced {
                let viewBtn = NSButton(
                    image: NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Session Recording")!,
                    target: nil,
                    action: #selector(GUIAppDelegate.showTraceAction(_:))
                )
                viewBtn.bezelStyle = NSButton.BezelStyle.recessed
                viewBtn.toolTip = NSLocalizedString("View trace",
                                                    comment: "Trace viewer button tooltip")
                let viewAccessory = NSTitlebarAccessoryViewController()
                viewAccessory.view = viewBtn
                viewAccessory.layoutAttribute = .trailing
                window.addTitlebarAccessoryViewController(viewAccessory)
            }
        }

        // Set up keyboard bridge for dynamic layout matching.
        if config.matchKeyboardLayout, let dev = linkSocketDevice {
            self.keyboardBridge = MainActor.assumeIsolated { KeyboardBridge(socketDevice: dev) }
        }

        }

        // Set up CJK input bridge for native macOS IME composition.
        if let dev = linkSocketDevice, let vmView = self.vmView {
            let bridge = MainActor.assumeIsolated { CJKInputBridge(socketDevice: dev) }
            MainActor.assumeIsolated { bridge.install(in: window, vmView: vmView) }
            self.cjkInputBridge = bridge
        }

        // Pinch-to-zoom: forward trackpad magnify gestures to Chromium as
        // synthetic Ctrl+wheel events (VZ's USB pointing device drops them).
        if let dev = linkSocketDevice {
            let bridge = MainActor.assumeIsolated { GestureBridge(socketDevice: dev) }
            self.gestureBridge = bridge
            MainActor.assumeIsolated {
                dropTarget.onMagnify = { [weak bridge] delta, guestX, guestY in
                    bridge?.sendPinchZoom(magnification: delta, guestX: guestX, guestY: guestY)
                }
            }
        }

        if warmVM.graphicsSession != nil, let dev = linkSocketDevice {
            MainActor.assumeIsolated {
                let bridge = serviceRoot?.pointerBridge ?? GuestPointerBridge(socketDevice: dev)
                self.pointerBridge = bridge
                vmView.pointerBridge = bridge
                self.window.acceptsMouseMovedEvents = true
            }
        }

        // Precision scrolling: stream the trackpad's pixel-precise deltas
        // (momentum included) to the guest's uinput scroll agent as
        // high-resolution wheel events, instead of letting VZ quantize
        // every gesture to whole USB wheel clicks. The view falls back to
        // the USB path until the agent connects — base images without the
        // agent simply never connect and keep today's behaviour.
        // Kill switch: defaults write io.bromure.app vm.precisionScroll -bool NO
        if let dev = linkSocketDevice,
           UserDefaults.standard.object(forKey: "vm.precisionScroll") as? Bool ?? true {
            let bridge = MainActor.assumeIsolated { PrecisionScrollBridge(socketDevice: dev, targetScoped: (warmVM.graphicsSession?.outputCapacity ?? 1) > 1) }
            self.scrollBridge = bridge
            MainActor.assumeIsolated {
                vmView.scrollBridge = bridge
                // Direct transport: one DevTools socket into Chromium,
                // addressed by the active tab's target id.
                if let cdp = self.cdpBridge {
                    let injector = CDPWheelInjector(bridge: cdp)
                    injector.start()
                    bridge.injector = injector
                }
                bridge.activeTargetId = { [weak self] in self?.nativeTabBar?.model.activeTab?.id }
                // CDP wheel events are positioned in the page viewport:
                // the view's framebuffer rows above it hold Chromium's
                // hidden tab strip + omnibox in native-chrome mode.
                vmView.viewportInsetPixels = config.nativeChromeInset
                bridge.defaultPoint = { [weak vmView] in
                    guard let vmView else { return (x: 400, y: 300) }
                    return vmView.guestViewportPoint(
                        NSPoint(x: vmView.bounds.midX,
                                y: vmView.bounds.midY - CGFloat(config.nativeChromeInset) / 2
                                    / max(vmView.window?.backingScaleFactor ?? 2, 1)))
                }
            }
        }

        // Auto-suspend on idle — whether idle actually triggers a suspend is
        // decided by the user's Energy Mode setting, read live each tick so
        // the user can flip modes in Settings without restarting sessions.
        if serviceRoot == nil {
        self.autoSuspend = MainActor.assumeIsolated {
            VMAutoSuspend(
                vm: warmVM.vm,
                window: window,
                networkFilter: warmVM.networkFilter,
                isMicrophoneEnabled: config.enableMicrophone,
                modeProvider: {
                    EnergyMode(storageValue: UserDefaults.standard.string(forKey: "vm.energyMode") ?? "")
                }
            )
        }
        // A paused VM's wall clock stands still too (issue #64): catch the
        // guest up when an idle suspend ends.
        MainActor.assumeIsolated {
            self.autoSuspend?.onStateChanged = { [weak self] suspended in
                guard !suspended else { return }
                MainActor.assumeIsolated { self?.networkRefreshBridge?.syncClock() }
            }
        }

        }

        let helper = SessionDelegateHelper(session: self)
        self.delegateHelper = helper
        if serviceRoot == nil { warmVM.vm.delegate = helper }
        window.delegate = helper
    }

    @MainActor func hasDetachedTab(_ target: String, from source: BrowserSession) -> Bool {
        sharedOwner === source.sharedOwner && warmVM?.vm === source.warmVM?.vm &&
        sharedWindowID != source.sharedWindowID && nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == true &&
        source.nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == false && graphicsPresentedFrameCount > 0
    }

    @MainActor func createSharedWindow() { sharedOwner?.createWindow() }

    @MainActor var graphicsPresentedFrameCount: Int {
        (vmView as? PrecisionScrollVMView)?.gpuFrameView?.presentedFrameCount ?? 0
    }

    /// `restoringSession`: Chromium was started with --restore-last-session,
    /// so it may reopen more than one window.
    @MainActor func startSharedWindows(restoringSession: Bool = false,
                                       onWindowCreated: @escaping (BrowserSession) -> Void) throws {
        guard let warm = warmVM, (warm.graphicsSession?.outputCapacity ?? 1) > 1,
              let socket = warm.vm.socketDevices.first as? VZVirtioSocketDevice else {
            throw NSError(domain: "BromureSharedWindows", code: 9)
        }
        let owner = SharedBrowserVMOwner(root: self, warm: warm, socket: socket)
        owner.restoringSession = restoringSession
        owner.onWindowCreated = onWindowCreated
        owner.begin()
    }

    private static func nsColor(for color: ProfileColor) -> NSColor {
        switch color {
        case .blue: return .systemBlue
        case .red: return .systemRed
        case .green: return .systemGreen
        case .orange: return .systemOrange
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .teal: return .systemTeal
        case .gray: return .systemGray
        }
    }

    /// Push a freshly-issued managed-profile mTLS bundle into the guest
    /// over the MTLSReloadBridge. No-op if the session has no bridge
    /// (pre-managed-profile code paths) or the guest agent hasn't
    /// dialed in yet.
    @MainActor func pushMTLSUpdate(certPem: String, keyPem: String, caPem: String) {
        mtlsReloadBridge?.push(certPem: certPem, keyPem: keyPem, caPem: caPem)
    }

    /// Navigate to a URL in the session's running browser.
    /// Launches the browser again with the URL — it finds the running
    /// instance via its singleton lock and opens the URL there in a new tab.
    /// The binary and --user-data-dir must match the running instance,
    /// otherwise the launch finds no lock and starts a separate browser.
    @MainActor func navigateTo(url: URL) {
        let urlString = url.absoluteString
        print("[URL] navigateTo: opening \(urlString)")

        // Take the binary and --user-data-dir xinitrc launched the browser
        // with from chrome-env (BROWSER_BIN, EXTRA_FLAGS): a Chrome or Brave
        // session runs google-chrome-stable / brave-browser, on a
        // non-default data dir even when the profile isn't persistent. Only
        // the data dir is passed on; the other flags would reach the running
        // browser with the URL.
        let innerCmd = ". /tmp/bromure/chrome-env; D=; for F in $EXTRA_FLAGS; do "
            + "case $F in --user-data-dir=*) D=$F;; esac; done; "
            + "DISPLAY=:0 ${BROWSER_BIN:-chromium-browser} $D " + shellEscape(urlString)
        let cmd = "su chrome -c \(shellEscape(innerCmd)) &"
        // The shell reads nothing while the VM is idle-suspended.
        (serviceRoot ?? self).autoSuspend?.resumeForAPIRequest()
        serialWrite(cmd)
    }
}

/// Thin NSObject bridge for NSWindowDelegate and VZVirtualMachineDelegate.
/// Prevents VZ dispatch source lifecycle from affecting BrowserSession dealloc.
final class SessionDelegateHelper: NSObject, VZVirtualMachineDelegate, NSWindowDelegate {
    weak var session: BrowserSession?

    init(session: BrowserSession) {
        self.session = session
    }

    // MARK: - VZVirtualMachineDelegate

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        handleVMStopped()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        handleVMStopped()
    }

    private func handleVMStopped() {
        Task { @MainActor [weak session] in
            guard let session else { return }
            if let owner = session.sharedOwner { await owner.shutdown(); return }
            session.beginTeardown()
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        guard let session, session.remembersWindowSize,
              !session.window.styleMask.contains(.fullScreen),
              let size = session.window.contentView?.bounds.size, size.width >= 800, size.height >= 600 else { return }
        UserDefaults.standard.set(size.width, forKey: "browser.lastWindowWidth")
        UserDefaults.standard.set(size.height, forKey: "browser.lastWindowHeight")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let session else { return }
        MainActor.assumeIsolated { session.sharedOwner?.windowFocused(session) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let session else { return true }
        if session.closing || session.confirmed { return true }
        if session.sharedOwner?.hasOtherOpenWindow(than: session) == true {
            guard session.promptSaveTraceIfNeeded() else { return false }
            session.confirmed = true
            return true
        }
        // Skip the prompt when the user previously checked "Remember my decision"
        // on the Close button. Cancel intentionally can't be remembered — that
        // would make the window unclosable.
        if let pid = session.profile?.id, ProfilePrefs.skipCloseConfirm(for: pid) {
            if session.promptSaveTraceIfNeeded() {
                session.confirmed = true
                return true
            }
            return false
        }
        let alert = NSAlert()
        alert.messageText = NSLocalizedString(session.hasSharedWindowOwner ? "Close this window?" : "Close this browser?", comment: "")
        if session.hasSharedWindowOwner {
            alert.informativeText = NSLocalizedString(session.profile?.isPersistent == true
                ? "Other windows for this profile stay open. Your saved browsing data is kept."
                : "Other windows for this profile stay open. Temporary browsing data is erased when its last window closes.", comment: "")
        } else {
            alert.informativeText = NSLocalizedString("All browsing data in this window will be permanently lost. This cannot be undone.", comment: "")
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: NSLocalizedString("Close", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = NSLocalizedString("Remember my decision", comment: "")
        alert.beginSheetModal(for: sender) { [weak session, weak alert] response in
            guard response == .alertFirstButtonReturn, let session else { return }
            if alert?.suppressionButton?.state == .on, let pid = session.profile?.id {
                ProfilePrefs.setSkipCloseConfirm(true, for: pid)
            }
            // If trace has data, offer to save before closing
            if session.promptSaveTraceIfNeeded() {
                session.confirmed = true
                session.window.close()
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let session, !session.closing else { return }
        MainActor.assumeIsolated {
            if let owner = session.sharedOwner { owner.close(session) } else { session.beginTeardown() }
        }
    }
}
