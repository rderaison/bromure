import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges
@preconcurrency import Virtualization

/// Owns the browser and VM independently of any one visible window.
@MainActor
final class SharedBrowserVMOwner {
    private let root: BrowserSession
    private let warm: VMPool.WarmVM
    private let controller: SharedWindowControllerBridge
    private var outputs: [Int: String] = [:]
    private var windows: [Int: BrowserSession] = [:]
    private var closingWindows: Set<Int> = []
    private var sizes: [Int: (width: Int, height: Int)] = [:]
    private var rectangles: [Int: CGRect] = [:]
    private let operationQueue = SharedWindowOperationQueue()
    private var prepared = false
    private var supportsTerminalShutdown = false
    private var supportsTabDetach = false
    var restoringSession = false
    private var focusedID: Int?
    private var resizeTask: Task<Void, Never>?
    private var reconciliationTask: Task<Void, Never>?
    private var reportedUnboundWindows: Set<Int> = []
    private var terminated = false
    var onWindowCreated: ((BrowserSession) -> Void)?
    var presentationSession: BrowserSession? {
        let visible = windows.filter { !closingWindows.contains($0.key) && !$0.value.closing }.map(\.value)
        return visible.first(where: { $0.window.isKeyWindow }) ?? visible.first
    }
    var presentationWindow: NSWindow? { presentationSession?.window }

    func hasOtherOpenWindow(than session: BrowserSession) -> Bool {
        windows.contains { index, other in
            other !== session && !closingWindows.contains(index) && !other.closing
        }
    }

    init(root: BrowserSession, warm: VMPool.WarmVM, socket: VZVirtioSocketDevice) {
        self.root = root; self.warm = warm
        controller = SharedWindowControllerBridge(socketDevice: socket, virtualMachine: warm.vm)
        windows[0] = root
        sizes[0] = (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
        root.sharedOwner = self
        operationQueue.resumeVM = { [weak root] in root?.autoSuspend?.resumeForAPIRequest() }
        operationQueue.isVMSuspended = { [weak root] in root?.autoSuspend?.isVMSuspended ?? false }
        root.autoSuspend?.windowsProvider = { [weak self] in
            guard let self else { return [] }
            return self.windows.filter { !self.closingWindows.contains($0.key) && !$0.value.closing }.map { $0.value.window }
        }
    }

    func begin() {
        enqueue { [self] in
            do { try await prepare() } catch { report(error) }
        }
    }

    private func enqueue(coalescingMotion id: Int? = nil, _ operation: @escaping () async -> Void) {
        operationQueue.enqueue(coalescingMotion: id, operation)
    }

    private func requireOK(_ reply: [String: Any]) throws {
        guard reply["ok"] as? Bool == true else {
            print("[Shared windows] guest refused: \(reply)")
            throw NSError(domain: "BromureSharedWindows", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(describing: reply["error"] ?? "Guest rejected shared-window operation")])
        }
    }

    func prepare() async throws {
        guard !prepared else { return }
        let capacity = warm.graphicsSession?.outputCapacity ?? 1
        guard capacity > 1 else { throw NSError(domain: "BromureSharedWindows", code: 3) }
        var listing: [String: Any] = [:]
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        repeat {
            do { listing = try await controller.request("list", fields: ["expectedScanouts": capacity, "rootPixelLimit": 67108864]) }
            catch {
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(250))
                continue
            }
            if listing["ok"] as? Bool == true, let rows = listing["windows"] as? [[String: Any]], !rows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(250))
        } while ProcessInfo.processInfo.systemUptime < deadline
        // A restored session (--restore-last-session) can reopen several
        // windows, one after another. Wait until the count holds for a
        // second (at most five) so every one of them gets a Mac window.
        if restoringSession, listing["ok"] as? Bool == true {
            let settle = ProcessInfo.processInfo.systemUptime + 5
            var count = (listing["windows"] as? [[String: Any]])?.count ?? 0
            var stableSince = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime < settle,
                  ProcessInfo.processInfo.systemUptime - stableSince < 1 {
                try await Task.sleep(for: .milliseconds(250))
                guard let next = try? await controller.request("list", fields: ["expectedScanouts": capacity, "rootPixelLimit": 67108864]),
                      next["ok"] as? Bool == true, let rows = next["windows"] as? [[String: Any]], !rows.isEmpty else { continue }
                listing = next
                if rows.count != count { count = rows.count; stableSince = ProcessInfo.processInfo.systemUptime }
            }
        }
        try requireOK(listing)
        supportsTerminalShutdown = listing["shutdownProtocolVersion"] as? Int == 1
        supportsTabDetach = listing["tabDetachProtocolVersion"] as? Int == 1
        guard listing["rootPixelLimit"] as? Int == 67108864 else { throw NSError(domain: "BromureSharedWindows", code: 10) }
        guard let connectors = listing["outputs"] as? [[String: Any]], connectors.count == capacity,
              let rows = listing["windows"] as? [[String: Any]], !rows.isEmpty,
              let primary = rows[0]["windowId"] as? Int else { throw NSError(domain: "BromureSharedWindows", code: 4) }
        for row in connectors {
            guard let index = row["scanout"] as? Int, let name = row["output"] as? String,
                  (0..<capacity).contains(index), outputs[index] == nil else { throw NSError(domain: "BromureSharedWindows", code: 5) }
            outputs[index] = name
        }
        root.sharedWindowID = primary
        try await whileSharedDesktopResizes {
            let topology = try await publishTopology()
            try requireOK(try await controller.request("attachPrimary", fields: ["windowId": primary, "scanout": 0, "topology": topology]))
        }
        root.tabBridge?.scope(to: primary)
        root.tabBridge?.commandGate = { [weak self] id, action in self?.forward(id: id, needsFocus: true, action: action) }
        installInput(root, index: 0)
        prepared = true
        startWindowReconciliation()
    }

    private func startWindowReconciliation() {
        guard reconciliationTask == nil else { return }
        reconciliationTask = Task { @MainActor [weak self] in
            var checks = 0
            while let self, !Task.isCancelled, !self.terminated {
                // Background: skipped while the VM is idle-suspended, so the
                // poll never wakes it (the next tick after a resume catches up).
                self.operationQueue.enqueue(background: true) { [self] in
                    guard !self.terminated else { return }
                    do { try await self.reconcileGuestWindows() } catch { self.report(error, presentAlert: false) }
                }
                checks += 1
                try? await Task.sleep(for: checks < 30 ? .seconds(1) : .seconds(10))
            }
        }
    }

    private func reconcileGuestWindows() async throws {
        let listing = try await controller.request("list")
        try requireOK(listing)
        guard let rows = listing["windows"] as? [[String: Any]] else {
            throw NSError(domain: "BromureSharedWindows", code: 4)
        }
        let attached = Set(windows.values.compactMap(\.sharedWindowID))
        for row in rows.sorted(by: { ($0["windowId"] as? Int ?? 0) < ($1["windowId"] as? Int ?? 0) }) {
            guard let id = row["windowId"] as? Int, !attached.contains(id) else { continue }
            guard !terminated else { return }
            do {
                try await adoptRestoredWindow(id, boundScanout: row["scanout"] as? Int)
                reportedUnboundWindows.remove(id)
            } catch {
                if reportedUnboundWindows.insert(id).inserted {
                    report(NSError(domain: "BromureSharedWindows", code: 13,
                                   userInfo: [NSLocalizedDescriptionKey: "Chromium window \(id) could not be displayed: \(error.localizedDescription). Its tabs remain open in the guest. Free a browser window or retry after the display recovers."]))
                }
            }
        }
        reportedUnboundWindows.formIntersection(Set(rows.compactMap { $0["windowId"] as? Int }))
    }

    private func adoptRestoredWindow(_ id: Int, boundScanout: Int?) async throws {
        guard let index = boundScanout ?? (0..<outputs.count).first(where: { windows[$0] == nil }),
              windows[index] == nil, outputs[index] != nil else {
            throw NSError(domain: "BromureSharedWindows", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "No free display output"])
        }
        sizes[index] = sizes[0] ?? (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
        do {
            if boundScanout == nil {
                try await whileSharedDesktopResizes {
                    let topology = try await publishTopology()
                    do {
                        try requireOK(try await controller.request("attachPrimary", fields: ["windowId": id, "scanout": index, "topology": topology]))
                    } catch {
                        // A timed-out reply may follow a successful attachment. Observe
                        // the binding before a later poll attempts the mutation again.
                        let listing = try await controller.request("list")
                        try requireOK(listing)
                        guard let rows = listing["windows"] as? [[String: Any]],
                              rows.contains(where: { $0["windowId"] as? Int == id && $0["scanout"] as? Int == index }) else { throw error }
                    }
                }
            }
            try showChild(windowID: id, index: index)
        } catch {
            sizes[index] = nil
            throw error
        }
    }

    /// Opens the Mac window for guest window `id`, already bound to `index`.
    @discardableResult
    private func showChild(windowID id: Int, index: Int) throws -> BrowserSession {
        guard #available(macOS 27.0, *), let gpu = warm.graphicsSession as? MacOS27GPUSession,
              let graphics = gpu.outputSession(index: index, onResize: { [weak self] w, h in self?.resize(index: index, width: w, height: h) }) else {
            throw NSError(domain: "BromureSharedWindows", code: 8)
        }
        let child = BrowserSession(warmVM: warm, config: root.sessionConfig, profile: root.profile,
                                   serviceRoot: root, sharedWindowID: id, graphicsOverride: graphics)
        child.sharedOwner = self
        child.onClosed = root.onClosed
        child.onOpenInProfile = root.onOpenInProfile
        windows[index] = child
        installInput(child, index: index)
        onWindowCreated?(child)
        child.show()
        return child
    }

    private func whileSharedDesktopResizes<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let frames = windows.filter { !closingWindows.contains($0.key) }.values.compactMap {
            ($0.vmView as? PrecisionScrollVMView)?.gpuFrameView
        }
        let tokens = frames.map { ($0, $0.beginSharedDesktopResize()) }
        defer { for (frame, token) in tokens { frame.endSharedDesktopResize(token) } }
        return try await operation()
    }

    private func publishTopology() async throws -> [[String: Any]] {
        guard #available(macOS 27.0, *), let gpu = warm.graphicsSession as? MacOS27GPUSession else {
            throw NSError(domain: "BromureSharedWindows", code: 6)
        }
        var geometry: [MacOS27GPUSession.OutputGeometry] = []
        var topology: [[String: Any]] = []
        var x = 0, y = 0, rowHeight = 0
        var nextRectangles: [Int: CGRect] = [:]
        for index in 0..<gpu.outputCapacity {
            let active = sizes[index] != nil && !closingWindows.contains(index)
            let size = sizes[index] ?? (width: 128, height: 128)
            let scale = max(VMConfig.resolvedDisplayScale(), 1)
            let width = max(64, size.width / 8 * 8), height = max(64, size.height / scale * scale)
            if active && x + width > 8192 { y += rowHeight; x = 0; rowHeight = 0 }
            let px = active ? x : 0, py = active ? y : 0
            geometry.append(.init(index: index, x: px, y: py, width: width, height: height, enabled: active))
            var row: [String: Any] = ["scanout": index, "output": outputs[index]!, "x": px, "y": py,
                                      "width": width, "height": height, "enabled": active]
            if active, let id = windows[index]?.sharedWindowID { row["windowId"] = id }
            topology.append(row)
            if active {
                nextRectangles[index] = CGRect(x: px, y: py, width: width, height: height)
                x += width; rowHeight = max(rowHeight, height)
            }
        }
        try await gpu.publishOutputs(geometry)
        rectangles = nextRectangles
        return topology
    }

    private func detachReply(target: String, sourceID: Int, index: Int,
                             topology: [[String: Any]]) async throws -> [String: Any] {
        do {
            let reply = try await controller.request("detach", fields: ["windowId": sourceID, "targetId": target,
                                                                        "scanout": index, "topology": topology])
            if reply["ok"] as? Bool == true { return reply }
            print("[Liquid tabs] guest detach refused: \(String(describing: reply["error"] ?? "Unknown refusal"))")
        } catch {
            print("[Liquid tabs] detach transport failed: \(error)")
            // A broken connection may follow an executed move. Never replay it.
        }
        let observed = try await controller.request("list")
        try requireOK(observed)
        guard let rows = observed["windows"] as? [[String: Any]],
              rows.contains(where: { $0["windowId"] as? Int == sourceID }),
              let destination = rows.first(where: {
                  $0["windowId"] as? Int != sourceID && ($0["targetIds"] as? [String])?.contains(target) == true
              }), let id = destination["windowId"] as? Int else {
            // Ownership observation confirms the tab did not move. Return the
            // unused output to the original topology before reporting failure.
            sizes[index] = nil
            let restored = try await publishTopology()
            if let sourceIndex = windows.first(where: { $0.value.sharedWindowID == sourceID })?.key {
                try requireOK(try await controller.request("resize", fields: ["windowId": sourceID,
                                                                             "scanout": sourceIndex, "topology": restored]))
            }
            throw NSError(domain: "BromureSharedWindows", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "Chromium could not move this tab into a new window"])
        }
        if destination["scanout"] as? Int == index {
            return ["ok": true, "windowId": id, "targetId": target]
        }
        guard destination["scanout"] == nil else {
            throw NSError(domain: "BromureSharedWindows", code: 13)
        }
        let attached = try await controller.request("attachPrimary", fields: ["windowId": id,
                                                                             "scanout": index, "topology": topology])
        try requireOK(attached)
        return ["ok": true, "windowId": id, "targetId": target]
    }

    /// - Parameter addressDraft: an address being typed in the detached
    ///   tab, restored in its new window (finding: "Dragging an editing tab
    ///   into a new window loses the address draft"). The source keeps its
    ///   own copy, so a failed detach loses nothing.
    func createWindow(url: String = "about:blank", detaching target: String? = nil,
                      from source: BrowserSession? = nil, at point: NSPoint? = nil,
                      addressDraft: String? = nil) {
        enqueue { [self] in
            guard !terminated else { return }
            do {
                try await prepare()
                guard !terminated, let index = (0..<outputs.count).first(where: { windows[$0] == nil }) else {
                    throw NSError(domain: "BromureSharedWindows", code: 7, userInfo: [NSLocalizedDescriptionKey: "No free display output"])
                }
                if let target {
                    guard supportsTabDetach, let source, !source.closing,
                          source.nativeTabBar?.model.tabs.contains(where: { $0.id == target }) == true,
                          (source.nativeTabBar?.model.tabs.count ?? 0) > 1,
                          source.sharedWindowID != nil else {
                        throw NSError(domain: "BromureSharedWindows", code: 11,
                                      userInfo: [NSLocalizedDescriptionKey: "This tab cannot be detached from its source window"])
                    }
                }
                let sourceIndex = source.flatMap { source in windows.first(where: { $0.value === source })?.key } ?? 0
                sizes[index] = sizes[sourceIndex] ?? (root.sessionConfig.displayWidth, root.sessionConfig.displayHeight + root.sessionConfig.nativeChromeInset)
                let reply = try await whileSharedDesktopResizes {
                    let topology = try await publishTopology()
                    if let target, let sourceID = source?.sharedWindowID {
                        return try await detachReply(target: target, sourceID: sourceID, index: index, topology: topology)
                    }
                    return try await controller.request("create", fields: ["scanout": index, "url": url, "topology": topology])
                }
                try requireOK(reply)
                guard let id = reply["windowId"] as? Int else { throw NSError(domain: "BromureSharedWindows", code: 8) }
                let child = try showChild(windowID: id, index: index)
                if let target, let addressDraft {
                    child.nativeTabBar?.model.adoptAddressDraft(addressDraft, for: target)
                }
                if let point {
                    let origin = NSPoint(x: point.x - min(140, child.window.frame.width / 2),
                                         y: point.y - child.window.frame.height + 24)
                    let candidate = NSRect(origin: origin, size: child.window.frame.size)
                    let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? child.window.screen
                    child.window.setFrame(child.window.constrainFrameRect(candidate, to: screen), display: true)
                }
            } catch { report(error) }
        }
    }

    private func installInput(_ session: BrowserSession, index: Int) {
        guard let view = session.vmView as? PrecisionScrollVMView else { return }
        if supportsTabDetach, #available(macOS 27.0, *), let chrome = session.nativeTabBar {
            chrome.model.onDetach = { [weak self, weak session] target, point in
                guard let self, let session else { return }
                // Captured before the detach changes the source's tabs.
                let draft = session.nativeTabBar?.model.addressDraft(for: target)
                self.createWindow(detaching: target, from: session, at: point, addressDraft: draft)
            }
            chrome.model.dragPreview = { [weak view] in view?.gpuFrameView?.tabDragPreview() }
            chrome.enableLiquidTabs()
        }
        view.gpuFrameView?.displayHeightAlignment = max(VMConfig.resolvedDisplayScale(), 1)
        view.gpuFrameView?.displaySizeChanged = { [weak self] width, height in self?.resize(index: index, width: width, height: height) }
        if let frame = view.gpuFrameView {
            let scale = max(VMConfig.resolvedDisplayScale(), 1)
            resize(index: index, width: Int(frame.bounds.width * frame.guestDisplayScale) / 8 * 8,
                   height: Int(frame.bounds.height * frame.guestDisplayScale) / scale * scale)
        }
        let target: () -> String? = { [weak session] in session?.nativeTabBar?.model.activeTab?.id }
        let gate: (@escaping () -> Void) -> Void = { [weak self, weak session] action in
            guard let self, let id = session?.sharedWindowID else { return }
            self.forward(id: id, needsFocus: true, action: action)
        }
        session.cjkInputBridge?.targetProvider = target
        session.cjkInputBridge?.deliveryGate = gate
        session.gestureBridge?.targetProvider = target
        session.gestureBridge?.deliveryGate = gate
        view.pointerCoordinateTransform = { [weak self] x, y in
            guard let self, let rect = self.rectangles[index] else { return (x: 0, y: 0) }
            let rootWidth = self.rectangles.values.map(\.maxX).max() ?? 1
            let rootHeight = self.rectangles.values.map(\.maxY).max() ?? 1
            return (x: (rect.minX + x * rect.width) / rootWidth, y: (rect.minY + y * rect.height) / rootHeight)
        }
        view.inputForwarder = { [weak self, weak session] needsFocus, action in
            guard let self, let session, let id = session.sharedWindowID else { return }
            self.forward(id: id, needsFocus: needsFocus, action: action)
        }
    }

    func windowFocused(_ session: BrowserSession) {
        focusedID = nil
        guard let id = session.sharedWindowID else { return }
        forward(id: id, needsFocus: true, action: {})
    }

    private func forward(id: Int, needsFocus: Bool, action: @escaping () -> Void) {
        enqueue(coalescingMotion: needsFocus ? nil : id) { [self] in
            guard !terminated, windows.contains(where: { !closingWindows.contains($0.key) && $0.value.sharedWindowID == id && !$0.value.closing }) else { return }
            if needsFocus && focusedID != id {
                focusedID = nil
                let outcome: SharedWindowFocusOutcome
                do {
                    let reply = try await controller.request("focus", fields: ["windowId": id])
                    outcome = SharedWindowFocusOutcome(reply: reply)
                    if outcome != .confirmed { print("[shared-window] focus \(outcome): \(reply["error"] ?? "")") }
                } catch {
                    outcome = .notActivated
                    report(error, presentAlert: false)
                }
                switch outcome {
                case .confirmed:
                    focusedID = id
                case .activatedUnconfirmed:
                    // The guest activated the window but couldn't confirm
                    // focus (a page's JS dialog blocks the probe). Deliver,
                    // and don't retry per event: each retry would stall the
                    // queue and fail the same way. windowFocused re-arms it.
                    focusedID = id
                case .notActivated:
                    // Guest focus is still on the previous window: drop the
                    // input rather than type into the wrong page, and leave
                    // focusedID unset so the next input retries activation.
                    // Logged, never alerted — an alert per event would loop.
                    return
                }
            }
            action()
        }
    }

    func resize(index: Int, width: Int, height: Int) {
        guard windows[index] != nil, !closingWindows.contains(index), !terminated else { return }
        // A newly shown window reports 0x0 before its first layout. Sent on,
        // that becomes a 64x64 output Chromium can't shrink a window to.
        guard width > 0, height > 0 else { return }
        if UserDefaults.standard.bool(forKey: "vm.traceGPUFrames") {
            print("[Shared windows] resize output \(index) to \(width)x\(height)")
        }
        sizes[index] = (width, height)
        resizeTask?.cancel()
        resizeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self else { return }
            self.enqueue {
                do {
                    guard !self.terminated,
                          let pair = self.windows.sorted(by: { $0.key < $1.key }).first(where: { !self.closingWindows.contains($0.key) }),
                          let id = pair.value.sharedWindowID else { return }
                    try await self.whileSharedDesktopResizes {
                        let topology = try await self.publishTopology()
                        try self.requireOK(try await self.controller.request("resize", fields: ["scanout": pair.key, "windowId": id, "topology": topology]))
                    }
                } catch { self.report(error) }
            }
        }
    }

    func close(_ session: BrowserSession) {
        guard let index = windows.first(where: { $0.value === session })?.key else { return }
        closingWindows.insert(index)
        if windows.keys.allSatisfy({ closingWindows.contains($0) }) { root.markVMResourcesClosing() }
        enqueue { [self] in
            guard let index = windows.first(where: { $0.value === session })?.key else { return }
            if windows.keys.allSatisfy({ closingWindows.contains($0) }) {
                await end()
                return
            }
            do {
                if let id = session.sharedWindowID {
                    sizes[index] = nil
                    try await whileSharedDesktopResizes {
                        let topology = try await publishTopology()
                        do {
                            try requireOK(try await controller.request("close", fields: ["windowId": id, "topology": topology]))
                        } catch {
                            // A lost reply can follow a completed target close. Observe
                            // actual state before completing the topology; never replay close.
                            let listing = try await controller.request("list")
                            try requireOK(listing)
                            guard let rows = listing["windows"] as? [[String: Any]],
                                  !rows.contains(where: { $0["windowId"] as? Int == id }),
                                  let survivor = windows.first(where: { $0.key != index && !$0.value.closing }),
                                  let survivorID = survivor.value.sharedWindowID else { throw error }
                            try requireOK(try await controller.request("resize", fields: [
                                "scanout": survivor.key, "windowId": survivorID, "topology": topology]))
                        }
                    }
                }
                windows[index] = nil; closingWindows.remove(index); focusedID = nil
                session.closeSharedView()
                session.sharedOwner = nil
            } catch { report(error, presentAlert: false) }
        }
    }

    func shutdown() async {
        root.markVMResourcesClosing()
        await withCheckedContinuation { continuation in
            enqueue { [self] in
                if !terminated { await end() }
                continuation.resume()
            }
        }
    }

    /// The last window is gone, or the app is done with them all: stop the
    /// browser and let the root session take the VM down. Includes windows
    /// whose own close failed in the guest.
    private func end() async {
        root.markVMResourcesClosing()
        terminated = true; resizeTask?.cancel(); reconciliationTask?.cancel()
        await stopBrowser()
        for session in windows.values { session.closeSharedView(); session.sharedOwner = nil }
        windows.removeAll(); closingWindows.removeAll(); sizes.removeAll(); focusedID = nil
        root.sharedOwner = nil
        await root.teardown()
    }

    private func stopBrowser() async {
        guard prepared, warm.vm.state == .running else { return }
        if !supportsTerminalShutdown {
            // Compatibility with the earlier private controller: close each
            // known window once, without replaying a lost mutation response.
            for id in windows.values.compactMap(\.sharedWindowID) {
                do { _ = try await controller.request("close", fields: ["windowId": id]) }
                catch { print("[shared-window] Legacy browser close ended: \(error)"); break }
            }
            return
        }
        do {
            let reply: [String: Any]
            do { reply = try await controller.request("shutdown") }
            catch {
                // Reconcile a lost response by observing the terminal state.
                // Never issue Browser.close again after an uncertain outcome.
                reply = try await controller.request("list")
            }
            try requireOK(reply)
            guard reply["terminal"] as? Bool == true,
                  reply["shutdownRequested"] as? Bool == true,
                  reply["exited"] as? Bool == true,
                  let browser = reply["browser"] as? [String: Any] else {
                throw NSError(domain: "BromureSharedWindows", code: 11,
                              userInfo: [NSLocalizedDescriptionKey: "Chromium exit was not observed"])
            }
            print("BROMURE_SHARED_BROWSER_EXIT \(browser)")
        } catch { print("[shared-window] Browser shutdown could not be verified: \(error)") }
    }

    private func report(_ error: Error, presentAlert: Bool = true) {
        print("[shared-window] \(error)")
        guard presentAlert else { return }
        let alert = NSAlert(); alert.messageText = "Shared browser window"; alert.informativeText = error.localizedDescription
        if let window = windows.values.first(where: { !$0.closing })?.window { alert.beginSheetModal(for: window) }
    }
}
