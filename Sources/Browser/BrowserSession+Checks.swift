import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges

extension BrowserSession {
    /// Diagnostic: the text in this window's address field.
    @MainActor var addressFieldText: String? { nativeTabBar?.model.pendingAddress }

    /// Diagnostic: drives the tab bar's real tear-off tracking with
    /// synthetic events (press the tab, drag it out of the bar, then
    /// release or press Escape).
    /// - Parameter draft: an unsubmitted address left in the tab before the
    ///   drag; the detached window must still show it.
    @MainActor func checkLiquidTabDrag(title: String, cancel: Bool = false,
                                       draft: String? = nil) async throws -> String {
        print("[Liquid check] enabled=\(nativeTabBar?.model.liquidTabsEnabled ?? false) tabs=\(nativeTabBar?.model.tabs.map { $0.title } ?? [])")
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while nativeTabBar?.model.liquidTabsEnabled != true ||
              nativeTabBar?.model.tabs.contains(where: { $0.title == title }) != true {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureLiquidTabs", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Liquid tab fixture did not become ready"])
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let model = nativeTabBar?.model,
              let tab = model.tabs.first(where: { $0.title == title }) else {
            throw NSError(domain: "BromureLiquidTabs", code: 2)
        }
        let target = tab.id
        if let draft {
            if tab.active {
                model.editingAddress = true
                model.pendingAddress = draft
            } else if let previous = model.activeTab?.id {
                // Typed while it was selected, then another tab selected:
                // the draft is stashed for it.
                model.markActiveLocally(target)
                model.pendingAddress = draft
                model.markActiveLocally(previous)
            }
            guard model.addressDraft(for: target) == draft else {
                throw NSError(domain: "BromureLiquidTabs", code: 6,
                              userInfo: [NSLocalizedDescriptionKey: "Draft fixture not set"])
            }
        }
        // An inactive tab is pressed on its pill's drag handle, the active
        // one on its address field (where the pill's tear-off starts).
        func find(_ view: NSView) -> NSView? {
            if let handle = view as? TabDragHandleView, handle.tabID == target { return handle }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        let pressed: NSView? = tab.active ? model.addressField : window.contentView?.superview.flatMap(find)
        guard let view = pressed, view.window === window else {
            throw NSError(domain: "BromureLiquidTabs", code: 3)
        }
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let end = NSPoint(x: start.x + 20, y: start.y - 180)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // The tracking loop reads the queued events, as with a real mouse.
        window.postEvent(event(.leftMouseDragged, end), atStart: false)
        if cancel {
            window.postEvent(NSEvent.keyEvent(with: .keyDown, location: end, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                              isARepeat: false, keyCode: 53)!, atStart: false)
        }
        window.postEvent(event(.leftMouseUp, end), atStart: false)
        view.mouseDown(with: event(.leftMouseDown, start))
        return target
    }

    /// Diagnostic: real clicks (dispatched through the window, so hit
    /// testing is exercised) on the current tab's address field. One click
    /// must leave it unedited; a second click must start editing.
    @MainActor func checkLiquidClicks(title: String) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while nativeTabBar?.model.liquidTabsEnabled != true ||
              (nativeTabBar?.model.tabs.count ?? 0) < 2 || nativeTabBar?.model.activeTab == nil ||
              nativeTabBar?.model.tabs.contains(where: { $0.title == title }) != true ||
              nativeTabBar?.model.addressField?.window == nil {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw NSError(domain: "BromureLiquidTabs", code: 4, userInfo: [NSLocalizedDescriptionKey:
                    "Click fixture not ready: active=\(nativeTabBar?.model.activeTab?.title ?? "nil")"])
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let model = nativeTabBar?.model, let field = model.addressField, let fieldWindow = field.window else {
            throw NSError(domain: "BromureLiquidTabs", code: 5)
        }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
        func click() async throws {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fieldWindow.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            // Through the app's event queue, like a real click (the run loop
            // dispatches it and sets NSApp.currentEvent).
            NSApp.postEvent(event(.leftMouseDown), atStart: false)
            NSApp.postEvent(event(.leftMouseUp), atStart: false)
            try await Task.sleep(for: .milliseconds(400))
        }
        let hit = fieldWindow.contentView?.superview?.hitTest(fieldWindow.contentView!.superview!.convert(point, from: nil))
        print("[Liquid click] field=\(type(of: field)) hit=\(hit.map { String(describing: type(of: $0)) } ?? "nil") editingBefore=\(field.currentEditor() != nil) armed=\(model.armedTabID ?? "nil")")
        try await click()
        let afterOne = field.currentEditor() != nil
        print("[Liquid click] after one click: editing=\(afterOne) armed=\(model.armedTabID ?? "nil")")
        try await Task.sleep(for: .milliseconds(600))
        // The page view holds the keyboard, as after clicking in the page:
        // the editing click must still take focus away from it.
        window.makeFirstResponder(vmView)
        try await click()
        let editor = model.addressField?.currentEditor() as? NSTextView
        let afterTwo = editor != nil && fieldWindow.firstResponder === editor
        let selectedAll = editor.map { $0.selectedRange().length == ($0.string as NSString).length } ?? false
        print("[Liquid click] after second click: editing=\(afterTwo) selectedAll=\(selectedAll)")
        // Leaving the field ends editing (the same model change a submitted
        // address makes): the tab is no longer armed, so the next single
        // click selects again instead of editing.
        _ = fieldWindow.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(300))
        print("[Liquid click] after leaving: editing=\(model.editingAddress) armed=\(model.armedTabID ?? "nil") editor=\(model.addressField?.currentEditor() != nil)")
        let disarmed = model.armedTabID == nil && !model.editingAddress
        try await Task.sleep(for: .milliseconds(600))
        try await click()
        let afterThree = model.addressField?.currentEditor() != nil
        print("[Liquid click] after leaving and one more click: disarmed=\(disarmed) editing=\(afterThree)")
        print(!afterOne && afterTwo && selectedAll && disarmed && !afterThree ? "BROMURE_LIQUID_CLICK_PASS"
              : "BROMURE_LIQUID_CLICK_FAIL one=\(afterOne) two=\(afterTwo) selectedAll=\(selectedAll) disarmed=\(disarmed) three=\(afterThree)")
        // Leave the field so the detach check starts from a clean state.
        window.makeFirstResponder(vmView)
        model.armedTabID = nil
    }

    @MainActor func checkNativeHistoryCompletion(_ prefix: String) async throws -> String {
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .seconds(2)) // Capture the field after window activation updates its active pill.
        guard let model = nativeTabBar?.model,
              let fetch = model.fetchHistorySuggestions else { throw NSError(domain: "HistoryCompletion", code: 1) }
        let deadline = ProcessInfo.processInfo.systemUptime + 15
        while await fetch(prefix).isEmpty {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw NSError(domain: "HistoryCompletion", code: 2) }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard let field = model.addressField, field.window === window else { throw NSError(domain: "HistoryCompletion", code: 5) }
        window.makeKeyAndOrderFront(nil)
        guard window.makeFirstResponder(field) else { throw NSError(domain: "HistoryCompletion", code: 6) }
        field.selectText(nil)
        guard let editor = field.currentEditor() as? NSTextView else { throw NSError(domain: "HistoryCompletion", code: 3) }
        editor.insertText(prefix, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await Task.sleep(for: .seconds(2))
        let selected = editor.selectedRange()
        print("BROMURE_HISTORY_FIELD_RESULT editing=\(model.editingAddress) text=\(editor.string) selection=\(selected)")
        guard model.addressField === field, field.window === window, field.currentEditor() === editor,
              model.editingAddress, editor.string.hasPrefix(prefix), selected.location == (prefix as NSString).length, selected.length > 0,
              selected.location + selected.length == (editor.string as NSString).length else {
            throw NSError(domain: "HistoryCompletion", code: 4)
        }
        return editor.string
    }

    // MARK: - Vsock Diagnostics

    /// Returns the current vsock service status for this session.
    @MainActor func vsockDiagnostic() -> SessionDiagnostic {
        let name = profile?.name ?? "Ephemeral"
        var services: [VsockServiceStatus] = []

        // Config agent (port 5000) — transient during claim, not tracked here.

        services.append(VsockServiceStatus(
            id: "\(id)-filetransfer",
            name: "File Transfer",
            port: 5100,
            state: fileTransferBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-credentials",
            name: "Credentials",
            port: 5201,
            state: credentialBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-linksender",
            name: "Link Sender",
            port: 5300,
            state: linkSenderBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-webcam",
            name: "Webcam",
            port: 5400,
            state: webcamBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-keyboard",
            name: "Keyboard Layout",
            port: 5006,
            state: keyboardBridge != nil ? .connected : .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-cjkinput",
            name: "CJK Input",
            port: 5007,
            state: cjkInputBridge.map { $0.isCJKActive ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-cdp",
            name: "CDP Automation",
            port: 5200,
            state: cdpBridge.map { $0.isReady ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-filepicker",
            name: "File Picker",
            port: 5600,
            state: filePickerBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        let vpns: [(id: String, name: String, mode: VPNMode)] = [
            ("warp", "WARP VPN", .cloudflareWarp), ("wireguard", "WireGuard VPN", .wireGuard),
            ("ikev2", "IKEv2 VPN", .ikev2), ("openvpn", "OpenVPN", .openVPN),
        ]
        for vpn in vpns {
            let bridge = profile?.settings.vpnMode == vpn.mode ? vpnBridge : nil
            services.append(VsockServiceStatus(
                id: "\(id)-\(vpn.id)",
                name: vpn.name,
                port: VPNBridge.port(for: vpn.mode) ?? 0,
                state: bridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
            ))
        }

        services.append(VsockServiceStatus(
            id: "\(id)-shell",
            name: "Shell",
            port: 5800,
            state: shellBridge.map { $0.isReady ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-tabbar",
            name: "Native Tab Bar",
            port: TabBridge.vsockPort,
            state: tabBridge.map { $0.tabs.isEmpty ? .listening : .connected } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-trace",
            name: "HTTP Trace",
            port: 5900,
            state: traceBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-netrefresh",
            name: "Network Refresh",
            port: 5703,
            state: networkRefreshBridge.map { $0.isAgentConnected ? .connected : .listening } ?? .disabled
        ))

        services.append(VsockServiceStatus(
            id: "\(id)-phishing",
            name: "Phishing Analysis",
            port: 5950,
            state: phishingAnalysisBridge.map { $0.isConnected ? .connected : .listening } ?? .disabled
        ))

        return SessionDiagnostic(id: id, name: name, services: services)
    }
}
