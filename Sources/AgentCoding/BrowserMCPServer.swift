import BrowserBridges
import Foundation
import SandboxEngine

// The browser MCP server exposed to the in-VM coding agents: navigate, tabs,
// screenshot, evaluate JS, read page text — so Claude/Codex/Grok can drive and
// inspect the workspace's embedded browser. Transport-agnostic: `handle(line:)`
// takes one JSON-RPC request line and returns the response line (nil for
// notifications). The transport (a guest stdio shim ↔ vsock ↔ this handler)
// and the ~/.claude.json config injection are wired separately.
//
// Tools are backed by the workspace's WorkspaceBrowserController — navigate/
// tabs via TabBridge, screenshot/eval/text via BrowserCDP. A tool call on a
// not-yet-open browser opens it (ensureBrowser) and waits briefly for the
// guest agents to connect.

@MainActor
final class BrowserMCPServer {
    /// Resolves the workspace's browser controller (nil until opened).
    private let browser: () -> WorkspaceBrowserController?
    /// Opens the browser pane + boots the VM (agent-initiated open).
    private let ensureBrowser: () -> Void

    /// This server drives a browser the workspace VM can't reach over its LAN
    /// — a fat client's own browser, answering through the SSH relay. The
    /// guest shim's direct VM↔VM CDP path names an address on the CLIENT's
    /// vmnet, which the server's workspace VM has no route to (Errno 111 /
    /// unreachable), so `bromure/cdpEndpoint` answers `cdpViaHostCode` and the
    /// shim sends its CDP tools through this channel instead.
    private let cdpViaHost: Bool
    static let cdpViaHostCode = -32010

    /// The workspace's browser is turned off (`Profile.browserDisabled`),
    /// read on every request so a change applies at once: no tools are
    /// listed, every call and the CDP endpoint are refused, and nothing
    /// boots a browser.
    private let disabled: () -> Bool
    var isDisabled: Bool { disabled() }
    nonisolated static let disabledMessage = "The web browser is turned off for this workspace (Settings › Browser)."

    init(browser: @escaping () -> WorkspaceBrowserController?,
         ensureBrowser: @escaping () -> Void,
         cdpViaHost: Bool = false,
         disabled: @escaping () -> Bool = { false }) {
        self.browser = browser
        self.ensureBrowser = ensureBrowser
        self.cdpViaHost = cdpViaHost
        self.disabled = disabled
    }

    // MARK: - JSON-RPC line handling

    /// Handle one request line; returns the response line, or nil for a
    /// notification (no id).
    func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return respond(id: id, result: [
                "protocolVersion": "2025-03-26",
                "serverInfo": ["name": "bromure-browser", "version": "1.0.0"],
                "capabilities": ["tools": ["listChanged": false]],
                "instructions": Self.serverInstructions,
            ])
        case "notifications/initialized", "notifications/cancelled":
            return nil
        case "ping":
            return respond(id: id, result: [:])
        case "tools/list":
            return respond(id: id, result: ["tools": disabled() ? [] : Self.toolDefinitions])
        case "tools/call" where disabled():
            return respond(id: id, result: errorResult(Self.disabledMessage))
        case "bromure/cdpEndpoint" where disabled():
            return respondError(id: id, code: -32000, message: Self.disabledMessage)
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            let result = await callTool(name: name, args: args)
            return respond(id: id, result: result)
        case "bromure/cdpEndpoint" where cdpViaHost:
            return respondError(id: id, code: Self.cdpViaHostCode, message: "cdp-via-host")
        case "bromure/cdpEndpoint":
            // Internal: the workspace VM's MCP shim asks where to reach this
            // browser VM's CDP over the vmnet LAN (VM↔VM TCP), so the host
            // stays out of the CDP data path. Boots the browser if needed,
            // then waits for its DHCP lease before returning the endpoint.
            do {
                let b = try await readyBrowser()
                for _ in 0..<100 {   // ~10s for the lease to land
                    if let ep = b.cdpLANEndpoint() {
                        return respond(id: id, result: [
                            "ip": ep.ip, "port": ep.port, "secret": ep.secret])
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                return respondError(id: id, code: -32000,
                                    message: "CDP LAN endpoint not available")
            } catch {
                return respondError(id: id, code: -32000,
                                    message: "browser not ready: \(error.localizedDescription)")
            }
        default:
            guard id != nil else { return nil }
            return respondError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Dispatch

    private func callTool(name: String, args: [String: Any]) async -> [String: Any] {
        do {
            let b = try await readyBrowser()
            // Register the console-capture hook before anything navigates, so
            // page-load errors are buffered from the start (idempotent, cheap).
            await b.ensureConsoleHook()
            // A Sidecar's tools only (BrowserMCPCatalog): ports the page calls.
            if let ports = args["ports"] as? [Any] { b.openLocalPorts(ports.compactMap { $0 as? Int }) }
            switch name {
            case "browser_navigate":
                let url = try requireArg(args, "url")
                b.navigate(url)
                return textResult("Navigating to \(url)")
            case "browser_new_tab":
                let before = b.tabs().first { $0.active }?.id
                b.newTab((args["url"] as? String) ?? "")
                // Until it's the tab on screen: the next tool reads that one.
                for _ in 0..<60 where b.tabs().first(where: { $0.active })?.id == before {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return textResult("Opened a new tab")
            case "browser_list_tabs":
                let tabs = b.tabs().map { t -> [String: Any] in
                    ["id": t.id, "title": t.title, "url": t.url, "active": t.active]
                }
                return textResult(Self.jsonString(tabs))
            case "browser_activate_tab":
                b.activateTab(try requireArg(args, "id")); return textResult("ok")
            case "browser_close_tab":
                let id = try requireArg(args, "id")
                b.closeTab(id)
                for _ in 0..<60 where b.tabs().contains(where: { $0.id == id }) {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return textResult("ok")
            case "browser_back": b.back(); return textResult("ok")
            case "browser_forward": b.forward(); return textResult("ok")
            case "browser_reload": b.reload(); return textResult("ok")
            case "browser_screenshot":
                let full = (args["fullPage"] as? Bool) ?? false
                let png = try await b.screenshot(fullPage: full)
                return imageResult(png)
            case "browser_evaluate":
                let js = try requireArg(args, "expression")
                let value = try await b.evaluate(js)
                return textResult(Self.jsonString(value ?? NSNull()))
            case "browser_get_text":
                return textResult(try await b.pageText())
            case "browser_get_html":
                let sel = (args["selector"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "html"
                return textResult(try await b.html(selector: sel))
            case "browser_get_links":
                let sel = (args["selector"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "body"
                return textResult(try await b.links(selector: sel))
            case "browser_click":
                let sel = try requireArg(args, "selector")
                let ok = try await b.click(selector: sel)
                return ok ? textResult("Clicked: \(sel)")
                          : errorResult("No element matched selector: \(sel)")
            case "browser_fill":
                let sel = try requireArg(args, "selector")
                let value = args["value"] as? String ?? ""
                let ok = try await b.fill(selector: sel, value: value)
                return ok ? textResult("Filled: \(sel)")
                          : errorResult("No element matched selector: \(sel)")
            case "browser_type":
                let sel = try requireArg(args, "selector")
                let text = args["text"] as? String ?? ""
                let clear = (args["clear"] as? Bool) ?? false
                let submit = (args["submit"] as? Bool) ?? (args["pressEnter"] as? Bool) ?? false
                try await b.type(selector: sel, text: text, clear: clear, submit: submit)
                return textResult("Typed into \(sel)")
            case "browser_press_key":
                let key = try requireArg(args, "key")
                try await b.pressKey(key)
                return textResult("Pressed \(key)")
            case "browser_wait_for":
                let sel = try requireArg(args, "selector")
                let timeout = (args["timeout"] as? Int) ?? 10000
                try await b.waitFor(selector: sel, timeoutMs: timeout)
                return textResult("Found: \(sel)")
            case "browser_network":
                return networkResult(b, args)
            case "browser_network_summary":
                return networkSummary(b)
            case "browser_clear_network":
                b.clearNetwork(); return textResult("Network log cleared")
            case "browser_pick_element":
                guard let picked = try await b.pickElement() else {
                    return textResult("Element pick cancelled or timed out (no element clicked).")
                }
                let sel = picked["selector"] as? String ?? ""
                let tag = picked["tag"] as? String ?? ""
                let txt = picked["text"] as? String ?? ""
                return textResult("Picked <\(tag)>"
                    + (txt.isEmpty ? "" : " \"\(txt)\"")
                    + "\nselector: \(sel)")
            case "browser_console":
                let clear = (args["clear"] as? Bool) ?? false
                let level = (args["level"] as? String)?.lowercased()
                var logs = try await b.consoleLogs(clear: clear)
                if let level, level != "all" { logs = logs.filter { ($0["level"] as? String) == level } }
                if logs.isEmpty { return textResult("No console output captured.") }
                let lines = logs.map { e -> String in
                    let lvl = (e["level"] as? String ?? "log").uppercased()
                    return "[\(lvl)] \(e["text"] as? String ?? "")"
                }
                return textResult(lines.joined(separator: "\n"))
            default:
                return errorResult("Unknown tool: \(name)")
            }
        } catch {
            return errorResult(error.localizedDescription)
        }
    }

    // MARK: - Network trace helpers

    private func networkResult(_ b: WorkspaceBrowserController, _ args: [String: Any]) -> [String: Any] {
        var f = TraceFilter()
        if let h = args["hostname"] as? String, !h.isEmpty { f.hostnames = [h] }
        if let m = args["method"] as? String, !m.isEmpty { f.methods = [m.uppercased()] }
        if let s = args["status"] as? String, let d = Int(s.prefix(1)), (1...5).contains(d) {
            f.statusCategories = [d]   // 2 → 2xx, 4 → 4xx, …
        }
        if let u = args["urlPattern"] as? String, !u.isEmpty { f.searchText = u }
        let events = b.networkEvents(filter: f)
        let limit = (args["limit"] as? Int) ?? 100
        let limited = Array(events.suffix(limit))
        if (args["format"] as? String) == "full" {
            if let data = try? JSONEncoder().encode(limited),
               let s = String(data: data, encoding: .utf8) { return textResult(s) }
        }
        let lines = limited.map { e -> String in
            let status = e.statusCode.map(String.init) ?? (e.errorText != nil ? "ERR" : "-")
            let host = e.hostname ?? URLComponents(string: e.url)?.host ?? ""
            let dur = e.duration.map { String(format: "%.0fms", $0) } ?? "-"
            return "\(e.method) \(status) \(host) \(dur) \(e.url)"
        }
        let header = "\(events.count) requests total, showing last \(limited.count):\n"
        return textResult(events.isEmpty ? "No network requests recorded yet." : header + lines.joined(separator: "\n"))
    }

    private func networkSummary(_ b: WorkspaceBrowserController) -> [String: Any] {
        let events = b.networkEvents(filter: .all)
        if events.isEmpty { return textResult("No network requests recorded yet.") }
        var hosts: [String: Int] = [:], methods: [String: Int] = [:], statuses: [String: Int] = [:]
        for e in events {
            hosts[e.hostname ?? URLComponents(string: e.url)?.host ?? "(unknown)", default: 0] += 1
            methods[e.method, default: 0] += 1
            if let code = e.statusCode, code > 0 { statuses["\(code / 100)xx", default: 0] += 1 }
            else { statuses["error", default: 0] += 1 }
        }
        var out = "=== Network summary ===\n\(events.count) requests, \(hosts.count) hostnames\n\nMethods:\n"
        for (m, c) in methods.sorted(by: { $0.value > $1.value }) { out += "  \(m): \(c)\n" }
        out += "\nStatus:\n"
        for (s, c) in statuses.sorted(by: { $0.key < $1.key }) { out += "  \(s): \(c)\n" }
        out += "\nTop hosts:\n"
        for (h, c) in hosts.sorted(by: { $0.value > $1.value }).prefix(15) { out += "  \(c) — \(h)\n" }
        return textResult(out)
    }

    /// The controller, opening the browser and waiting for it to come up if
    /// needed. The browser VM isn't pre-warmed, so the first call cold-boots it
    /// (VM + Chromium + guest agents) — allow a generous 90s so the agent's
    /// first navigate doesn't spuriously time out and retry. Throws if it never
    /// comes up.
    private func readyBrowser() async throws -> WorkspaceBrowserController {
        // Turned off meanwhile (a call that was already waiting): no browser.
        if disabled() { throw MCPBrowserError.disabled }
        if browser()?.isReady == true { return browser()! }
        ensureBrowser()
        for _ in 0..<900 {   // ~90s @ 100ms
            if disabled() { throw MCPBrowserError.disabled }
            if let b = browser(), b.isReady { return b }
            // It waits for someone (an install to accept, a Retry): said at
            // once. The agent waited out the 90 s and learned nothing.
            if let why = browser()?.startProblem { throw MCPBrowserError.wontStart(why) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        throw MCPBrowserError.notReady
    }

    // MARK: - Tool schema (BrowserMCPCatalog)

    static let serverInstructions = BrowserMCPCatalog.instructions(.workspace)
    static let toolDefinitions = BrowserMCPCatalog.tools(.workspace)

    // MARK: - JSON-RPC / result helpers

    private func respond(id: Any?, result: [String: Any]) -> String {
        var msg: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id { msg["id"] = id }
        return Self.line(msg)
    }
    private func respondError(id: Any?, code: Int, message: String) -> String {
        var msg: [String: Any] = ["jsonrpc": "2.0", "error": ["code": code, "message": message]]
        if let id { msg["id"] = id }
        return Self.line(msg)
    }
    private static func line(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    private func textResult(_ s: String) -> [String: Any] {
        ["content": [["type": "text", "text": s]]]
    }
    private func imageResult(_ png: Data) -> [String: Any] {
        ["content": [["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]]]
    }
    private func errorResult(_ msg: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(msg)"]], "isError": true]
    }
    /// A page's value as JSON text. An evaluate can return a bare number,
    /// bool or null: writing one without `.fragmentsAllowed` raises an
    /// Objective-C exception that `try?` can't catch (5.2.3 crash).
    nonisolated static func jsonString(_ v: Any) -> String {
        if let s = v as? String { return s }
        guard JSONSerialization.isValidJSONObject([v]),
              let data = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]),
              let s = String(data: data, encoding: .utf8) else { return "\(v)" }
        return s
    }
    private func requireArg(_ args: [String: Any], _ key: String) throws -> String {
        if let v = args[key] as? String, !v.isEmpty { return v }
        throw MCPBrowserError.missingParam(key)
    }
}

enum MCPBrowserError: LocalizedError {
    case missingParam(String)
    case notReady
    case wontStart(String)
    case disabled
    var errorDescription: String? {
        switch self {
        case .disabled: return BrowserMCPServer.disabledMessage
        case .missingParam(let p): return "Missing required parameter: \(p)"
        case .wontStart(let why): return why
        case .notReady: return "The browser didn't come up in time."
        }
    }
}
