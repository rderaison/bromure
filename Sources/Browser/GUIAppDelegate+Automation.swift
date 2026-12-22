import Cocoa
import Foundation
import SandboxEngine
import BrowserBridges

extension GUIAppDelegate {
    // MARK: - Automation

    /// Where the settings put the automation server.
    static var automationEndpoint: (address: String, port: UInt16) {
        let defaults = UserDefaults.standard
        return (defaults.string(forKey: "automation.bindAddress") ?? "127.0.0.1",
                AutomationHTTP.port(defaults.integer(forKey: "automation.port")) ?? 9222)
    }

    @MainActor func startAutomationServerIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "automation.enabled") else { return }

        // Stop existing server to avoid bind conflicts on restart
        if automationServer != nil {
            stopAutomationServer()
        }

        let endpoint = Self.automationEndpoint
        let server = AutomationServer(port: endpoint.port, bindAddress: endpoint.address)

        server.onListSessions = { [weak self] in
            guard let self else { return [] }
            return self.sessions.compactMap { session in
                guard !session.closing, session.cdpBridge != nil else { return nil }
                return AutomationSessionInfo(
                    id: session.id.uuidString,
                    profileName: session.profile?.name ?? "Anonymous",
                    profileID: session.profile?.id.uuidString,
                    cdpURL: "ws://\(server.bindAddress):\(server.port)/cdp/\(session.id.uuidString)"
                )
            }
        }

        server.onListProfiles = { [weak self] in
            guard let self else { return [] }
            return self.state.profileManager.allProfiles
                .filter { $0.settings.allowAutomation }
                .map { p in
                    AutomationProfileInfo(
                        id: p.id.uuidString,
                        name: p.name,
                        isPersistent: p.isPersistent,
                        color: p.color?.rawValue
                    )
                }
        }

        server.onCreateSession = { [weak self] profileName, profileID, url, restore in
            guard let self else { return nil }
            return await self.automationCreateSession(profileName: profileName, profileID: profileID, url: url, restore: restore)
        }

        server.onDestroySession = { [weak self] sessionID in
            guard let self else { return false }
            return await self.automationDestroySession(id: sessionID)
        }

        server.onGetCDPConnection = { [weak self] sessionID in
            guard let self else { return nil }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }) else { return nil }
            // Resume BEFORE dequeue: if the VM is suspended the guest cdp-agent
            // can't refill the connection pool, so the dequeue would return nil
            // and we'd never wake anyone up. Always kick the VM awake when
            // the automation API asks for a connection.
            let autoSuspend = session.autoSuspend
            autoSuspend?.resumeForAPIRequest()
            guard let conn = session.cdpBridge?.dequeueConnection() else { return nil }
            return CDPProxyConnection(
                fd: conn.fileDescriptor,
                conn: conn,
                onClientActivity: { [weak autoSuspend] in
                    Task { @MainActor in autoSuspend?.resumeForAPIRequest() }
                }
            )
        }

        server.onGetShellConnection = { [weak self] sessionID in
            guard let self else { return nil }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }) else { return nil }
            let autoSuspend = session.autoSuspend
            autoSuspend?.resumeForAPIRequest()
            guard let conn = session.shellBridge?.dequeueConnection() else { return nil }
            return ShellProxyConnection(
                fd: conn.fileDescriptor,
                conn: conn,
                onClientActivity: { [weak autoSuspend] in
                    Task { @MainActor in autoSuspend?.resumeForAPIRequest() }
                }
            )
        }

        server.onClearTrace = { [weak self] sessionID in
            guard let bridge = self?.sessions.first(where: { $0.id.uuidString == sessionID })?.traceBridge else { return false }
            bridge.clearTrace()
            return true
        }

        server.onGetTrace = { [weak self] sessionID, filters in
            guard let self else { return [] }
            guard let session = self.sessions.first(where: { $0.id.uuidString == sessionID }),
                  let bridge = session.traceBridge else { return [] }

            // Build a TraceFilter from query parameters
            var filter = TraceFilter.all
            if let h = filters["hostname"] { filter.hostnames = [h] }
            if let m = filters["method"] { filter.methods = [m.uppercased()] }
            if let u = filters["url"] { filter.searchText = u }
            if let b = filters["body"] { filter.bodyContent = b }
            if let tf = filters["timeFrom"], let v = Double(tf) {
                let base = bridge.store.queryEvents(filter: .all).first?.timestamp ?? 0
                filter.timeStart = base + v
            }
            if let tt = filters["timeTo"], let v = Double(tt) {
                let base = bridge.store.queryEvents(filter: .all).first?.timestamp ?? 0
                filter.timeEnd = base + v
            }
            if let tab = filters["tabId"], let v = Int(tab) { filter.tabId = v }
            if let s = filters["status"] {
                if s.hasSuffix("xx"), let digit = Int(String(s.first ?? "0")) {
                    filter.statusCategories = [digit]
                }
            }

            let events = bridge.store.queryEvents(filter: filter)
            return events.map { event -> [String: Any] in
                var d: [String: Any] = [
                    "id": event.id,
                    "timestamp": event.timestamp,
                    "method": event.method,
                    "url": event.url,
                ]
                if let h = event.hostname { d["hostname"] = h }
                if let sc = event.statusCode { d["statusCode"] = sc }
                if let dur = event.duration { d["duration"] = dur }
                if let mt = event.mimeType { d["mimeType"] = mt }
                if let rh = event.requestHeaders { d["requestHeaders"] = rh }
                if let rsp = event.responseHeaders { d["responseHeaders"] = rsp }
                if let pd = event.postData { d["postData"] = pd }
                if let rb = event.responseBody { d["responseBody"] = String(rb.prefix(10000)) }
                if let err = event.errorText { d["error"] = err }
                if let du = event.documentUrl { d["documentUrl"] = du }
                if let nt = event.navType { d["navType"] = nt }
                if let ff = event.formFields {
                    d["formFields"] = ff.map { ["name": $0.name, "type": $0.type, "value": $0.value] }
                }
                return d
            }
        }

        server.onWindowCommand = { [weak self] sessionID, action, width, height in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            let window = session.window
            switch action {
            case "fullscreen":
                // toggleFullScreen is silently ignored when the app is in
                // the background or the window isn't key — activate first
                // so the benchmark driver doesn't need Accessibility
                // permissions or AppleScript.
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                // Defer the toggle a beat: activation hasn't finished
                // propagating on this very runloop turn, and AppKit
                // silently ignores toggleFullScreen until it has.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak window] in
                    guard let window,
                          !window.styleMask.contains(.fullScreen) else { return }
                    window.toggleFullScreen(nil)
                }
            case "exit-fullscreen":
                if window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
            case "zoom":
                window.zoom(nil)
            case "resize" where width > 100 && height > 100:
                var frame = window.frame
                frame.size = NSSize(width: width, height: height)
                window.setFrame(frame, display: true)
            default:
                return false
            }
            return true
        }

        server.onScrollInject = { [weak self] sessionID, dx, dy in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            return MainActor.assumeIsolated {
                guard let bridge = session.scrollBridge, bridge.canSend else { return false }
                bridge.sendScroll(dx: dx, dy: dy)
                return true
            }
        }

        server.onSerialExec = { [weak self] sessionID, command in
            guard let self,
                  let session = self.sessions.first(where: {
                      $0.id.uuidString.caseInsensitiveCompare(sessionID) == .orderedSame
                  })
            else { return false }
            return MainActor.assumeIsolated { session.debugSerialExec(command) }
        }

        server.onGetAppState = { [weak self] in
            guard let self else { return [:] }
            let phase: String
            switch self.state.phase {
            case .checking: phase = "checking"
            case .needsSetup: phase = "needsSetup"
            case .initializing(let status, _): phase = "initializing: \(status)"
            case .warmingUp: phase = "warmingUp"
            case .ready: phase = "ready"
            case .error(let msg): phase = "error: \(msg)"
            }
            let sessions = self.sessions.compactMap { s -> [String: Any]? in
                guard !s.closing else { return nil }
                return [
                    "id": s.id.uuidString,
                    "profile": s.profile?.name ?? "Anonymous",
                    "hasCDP": s.cdpBridge != nil,
                    "hasShell": s.shellBridge != nil,
                ]
            }
            return [
                "phase": phase,
                "poolReady": self.state.poolReady,
                "sessionCount": self.state.sessionCount,
                "baseImageExists": self.state.pool?.baseImageExists ?? false,
                "sessions": sessions,
                "profiles": self.state.profileManager.allProfiles.map { ["id": $0.id.uuidString, "name": $0.name] },
                "debugEnabled": true,
            ]
        }

        server.start()
        self.automationServer = server
    }

    @MainActor func stopAutomationServer() {
        automationServer?.stop()
        automationServer = nil
    }

    @MainActor
    private func automationCreateSession(profileName: String?, profileID: String?, url: String?, restore: Bool = false) async -> AutomationSessionInfo? {
        // Find the profile
        let profile: Profile?
        if let profileID, let uuid = UUID(uuidString: profileID) {
            profile = state.profileManager.profile(withID: uuid)
        } else if let profileName {
            profile = state.profileManager.allProfiles.first { $0.name.lowercased() == profileName.lowercased() }
        } else {
            profile = nil
        }

        guard let profile else {
            print("[Automation] Profile not found: \(profileName ?? profileID ?? "nil")")
            return nil
        }

        guard profile.settings.allowAutomation else {
            print("[Automation] Profile '\(profile.name)' does not allow automation")
            return nil
        }

        guard state.pool != nil, state.poolReady else {
            print("[Automation] Pool not ready")
            return nil
        }

        // One VM per persistent (or shared-window) profile: wait for one that
        // is starting, and use it.
        state.profileManager.markUsed(id: profile.id)
        var config = state.buildConfig(for: profile)
        let oneVM = takesOneVM(profile, config)
        while oneVM, launches.contains(profile.id) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if let existing = soleSession(for: profile) {
            if let url, let parsed = URL(string: url) {
                existing.navigateTo(url: parsed)
            }
            if existing.cdpBridge != nil, let server = automationServer {
                return AutomationSessionInfo(
                    id: existing.id.uuidString,
                    profileName: profile.name,
                    profileID: profile.id.uuidString,
                    cdpURL: "ws://\(server.bindAddress):\(server.port)/cdp/\(existing.id.uuidString)"
                )
            }
            return nil
        }

        // Force automation on regardless of profile setting
        config.enableAutomation = true
        if let url { config.homePage = url }

        guard launches.begin(profile.id, exclusive: oneVM, link: nil) else { return nil }
        var error: Error?
        let disk: ProfileDiskAccess
        do { disk = try diskAccess(for: profile) } catch {
            _ = launches.end(profile.id)
            print("[Automation] No disk for '\(profile.name)': \(error)")
            return nil
        }
        guard let warm = await claimVM(config: config, profile: profile, disk: disk,
                                       restoreSession: restore, error: &error) else {
            _ = launches.end(profile.id)
            print("[Automation] Failed to claim VM: \(error.map { "\($0)" } ?? "no VM")")
            return nil
        }
        let session = BrowserSession(
            warmVM: warm, config: config, profile: profile,
            virusTotalAPIKey: profile.settings.virusTotalEnabled ? profile.settings.virusTotalAPIKey : nil,
            blockThreats: profile.settings.blockThreats,
            blockUnscannable: profile.settings.blockUnscannable
        )
        present(session, warm: warm, restoringSession: restore)
        for url in launches.end(profile.id) { session.navigateTo(url: url) }

        guard let server = automationServer else {
            print("[Automation] Session created but no automation server")
            return nil
        }

        // Return immediately — don't block on CDP readiness.
        // The client (Puppeteer, MCP server) retries the CDP connection on its own.
        // The vsock pool fills within a few seconds after Chrome starts.
        let baseURL = "ws://\(server.bindAddress):\(server.port)/cdp/\(session.id.uuidString)"

        // Try to resolve the full WS endpoint if CDP is already ready (instant for warm VMs)
        var fullWSURL = baseURL
        if let cdp = session.cdpBridge, cdp.isReady {
            fullWSURL = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let resolved = Self.resolveBrowserWSEndpoint(cdp: cdp, baseURL: baseURL)
                    cont.resume(returning: resolved)
                }
            }
        }

        return AutomationSessionInfo(
            id: session.id.uuidString,
            profileName: profile.name,
            profileID: profile.id.uuidString,
            cdpURL: fullWSURL
        )
    }

    /// Fetch /json/version from Chromium via a vsock connection and extract
    /// the webSocketDebuggerUrl, rewriting it to go through our proxy.
    /// Runs on a background queue (blocking I/O).
    private static func resolveBrowserWSEndpoint(cdp: CDPBridge, baseURL: String) -> String {
        // Dequeue a vsock connection and send an HTTP request
        guard let conn = DispatchQueue.main.sync(execute: { cdp.dequeueConnection() }) else {
            print("[Automation] No vsock connection for /json/version")
            return baseURL
        }
        let fd = conn.fileDescriptor
        let request = "GET /json/version HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
        guard let reqData = request.data(using: .utf8) else { return baseURL }
        let sendOK = reqData.withUnsafeBytes { buf -> Bool in
            var sent = 0
            while sent < buf.count {
                let w = Darwin.write(fd, buf.baseAddress! + sent, buf.count - sent)
                if w <= 0 { return false }
                sent += w
            }
            return true
        }
        guard sendOK else { return baseURL }

        // Read response (small JSON, well under 4KB)
        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<20 { // up to 20 reads, ~80KB max
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            response.append(contentsOf: buf[0..<n])
            // Check if we got the full response (Connection: close means EOF)
            if n < buf.count { break }
        }
        _ = conn // keep alive until done

        // Parse: skip HTTP headers, find JSON body
        guard let str = String(data: response, encoding: .utf8),
              let bodyStart = str.range(of: "\r\n\r\n") else { return baseURL }
        let jsonStr = String(str[bodyStart.upperBound...])
        guard let jsonData = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let wsURL = json["webSocketDebuggerUrl"] as? String,
              let wsPath = URL(string: wsURL)?.path else { return baseURL }

        // Rewrite: ws://127.0.0.1:9222/devtools/browser/GUID → baseURL/devtools/browser/GUID
        return baseURL + wsPath
    }

    @MainActor
    private func automationDestroySession(id: String) async -> Bool {
        guard let session = sessions.first(where: { $0.id.uuidString == id }) else {
            return false
        }
        await session.teardown()
        return true
    }
}
