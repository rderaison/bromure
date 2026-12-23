import Foundation

/// The browser MCP's instructions and tool list, as each kind of machine is
/// told them. A workspace's come from `BrowserMCPServer`; a Bromure Sidecar
/// answers `initialize` and `tools/list` itself, so its agents have the tools
/// whether or not a Bromure window is connected (BrowserCallHub). The Windows
/// Sidecar embeds a copy (sidecar/internal/browser/catalog_*), which
/// BrowserMCPCatalogTests holds to this one and rewrites when run with
/// BROMURE_WRITE_CATALOG=1.
enum BrowserMCPCatalog {
    enum Place {
        /// A Bromure VM: the browser reaches it at its LAN address.
        case workspace
        /// A Mac or PC running a Sidecar: its localhost is carried to the
        /// browser, port by port (MachineLoopbackProxy).
        case machine
    }

    private static func whereItRuns(_ place: Place) -> String {
        switch place {
        case .workspace: return """
    It runs in a separate, disposable VM on the same LAN as this workspace.

    CRITICAL — reaching a server you run in THIS workspace: the browser runs in \
    a DIFFERENT VM, so 127.0.0.1 / localhost inside the browser point at the \
    browser's own VM, NOT this workspace. To open a dev server (e.g. one you \
    started on port 3000) in the browser, navigate to this workspace's LAN IP — \
    find it with `hostname -I` (the private address it prints, e.g. 172.x.x.x or \
    192.168.x.x) — e.g. http://<that-ip>:3000. NEVER use http://localhost:PORT or \
    http://127.0.0.1:PORT with browser_navigate; it will not reach your server.

    That LAN IP is a private address of Bromure's VM network: only the browser \
    VM and the user's Mac can reach it, NOT other machines on the user's \
    network. Don't tell the user to open it "from another machine on the same \
    network"; point them at the browser pane instead.
    """
        case .machine: return """
    It runs in a disposable VM in the user's Bromure window, which may be on \
    another computer than this one.

    Reaching a server you run on THIS computer: open it as usual, at \
    http://localhost:PORT. Each local port is opened to the browser when you \
    navigate to it, and only then. When the page itself calls other local ports \
    (an API on 8000, a websocket on 24678), list them in the `ports` argument \
    of browser_navigate, or those calls fail.

    It can't read this computer's files: to look at an HTML file, serve its \
    folder on localhost first. file:// won't find it.
    """
        }
    }

    /// The `ports` argument, where local ports are opened one by one.
    private static func withPorts(_ props: [String: [String: Any]], _ place: Place) -> [String: [String: Any]] {
        guard place == .machine else { return props }
        var p = props
        p["ports"] = ["type": "array", "items": ["type": "integer"],
                      "description": "Other local ports the page calls, e.g. its API's (the URL's own port is opened anyway)"]
        return p
    }

    /// Surfaced to the agent at initialize. The CRITICAL point is where
    /// localhost leads: the browser is never on the agent's own machine.
    static func instructions(_ place: Place) -> String { """
    Your web browser: a real Chromium the user watches in the pane beside this \
    chat. Use it first whenever a task needs a browser — looking at or testing a \
    web app, taking a screenshot of a page, clicking through a flow, a page that \
    needs JavaScript or a sign-in. Don't install or launch Playwright, Puppeteer, \
    Selenium or Chrome for that, unless the user asks or the project's own tests \
    use them. (A web search or a plain page to read needs no browser.)

    \(whereItRuns(place))

    The browser may still be booting on your first call; the tools wait for \
    it, so you don't need to retry right after browser_navigate.

    Interacting: browser_click / browser_fill (fast) or browser_type (real \
    keystrokes) / browser_press_key drive the page by CSS selector; \
    browser_wait_for blocks until an element appears. Inspecting: \
    browser_screenshot, browser_get_text, browser_get_html, browser_get_links, \
    browser_evaluate. Debugging (verify your app the way you'd verify it by \
    hand): browser_console shows console output + uncaught errors, and \
    browser_network / browser_network_summary show the request log — call \
    browser_clear_network for a clean baseline before an action, then re-read.
    """ }

    static func tools(_ place: Place) -> [[String: Any]] { [
        tool("browser_navigate",
             "Open a URL (or search terms) in your web browser, in the active "
             + "tab. Use this first whenever you need a browser, rather than "
             + "installing or launching Playwright, Puppeteer or Chrome. "
             + (place == .machine
                ? "To open a server running on THIS computer, use http://localhost:PORT."
                : "To open a "
                  + "server running in THIS workspace, use the workspace's LAN IP "
                  + "(the private address from `hostname -I`, e.g. 172.x.x.x), NOT "
                  + "localhost/127.0.0.1 — the browser is a separate VM."),
             withPorts(["url": prop("string", "URL or search query", required: true)], place)),
        tool("browser_new_tab", "Open a new tab, optionally at a URL.",
             withPorts(["url": prop("string", "URL to open (optional)")], place)),
        tool("browser_list_tabs", "List the open tabs (id, title, url, active).", [:]),
        tool("browser_activate_tab", "Switch to a tab by id.",
             ["id": prop("string", "Tab id", required: true)]),
        tool("browser_close_tab", "Close a tab by id.",
             ["id": prop("string", "Tab id", required: true)]),
        tool("browser_back", "Go back in the active tab's history.", [:]),
        tool("browser_forward", "Go forward in the active tab's history.", [:]),
        tool("browser_reload", "Reload the active tab.", [:]),
        tool("browser_screenshot", "Capture a PNG screenshot of the active page.",
             ["fullPage": prop("boolean", "Capture the whole scrollable page (default false)")]),
        tool("browser_evaluate", "Evaluate a JavaScript expression in the active page and return its value.",
             ["expression": prop("string", "JavaScript expression", required: true)]),
        tool("browser_get_text", "Return the active page's visible text (document.body.innerText).", [:]),
        tool("browser_get_html", "Return the outerHTML of a CSS selector (default the whole page). Truncated at 100k chars.",
             ["selector": prop("string", "CSS selector (default 'html')")]),
        tool("browser_get_links", "Return all links (text + href) under a CSS selector (default 'body') as JSON.",
             ["selector": prop("string", "CSS selector scope (default 'body')")]),
        tool("browser_click", "Click the first element matching a CSS selector.",
             ["selector": prop("string", "CSS selector", required: true)]),
        tool("browser_fill", "Set an input/textarea/contenteditable's value and fire input+change (fast form fill).",
             ["selector": prop("string", "CSS selector", required: true),
              "value": prop("string", "Value to set")]),
        tool("browser_type", "Type real key events into an element (drives keydown handlers). Optionally clear first / press Enter after.",
             ["selector": prop("string", "CSS selector", required: true),
              "text": prop("string", "Text to type"),
              "clear": prop("boolean", "Clear the field first (default false)"),
              "submit": prop("boolean", "Press Enter after typing (default false)")]),
        tool("browser_press_key", "Press a single named key in the active page (Enter, Tab, Escape, ArrowDown, PageDown, …).",
             ["key": prop("string", "Key name", required: true)]),
        tool("browser_wait_for", "Wait until a CSS selector appears (or time out).",
             ["selector": prop("string", "CSS selector", required: true),
              "timeout": prop("integer", "Timeout in ms (default 10000)")]),
        tool("browser_network",
             "List recorded network requests (method, status, host, duration, url). "
             + "Great for debugging failed requests. Filterable; newest last.",
             ["hostname": prop("string", "Only requests to this host"),
              "method": prop("string", "Only this HTTP method (GET/POST/…)"),
              "status": prop("string", "Status class: '2xx','4xx','5xx' (matches on the first digit)"),
              "urlPattern": prop("string", "Substring the URL/host must contain"),
              "limit": prop("integer", "Max rows (default 100, newest)"),
              "format": prop("string", "'summary' (default, one line each) or 'full' (JSON with headers/bodies)")]),
        tool("browser_network_summary",
             "Aggregate view of recorded requests: counts by host, method, and status class.", [:]),
        tool("browser_clear_network",
             "Clear the recorded network log — call before an action to get a clean baseline.", [:]),
        tool("browser_console",
             "Read the page's captured console output + uncaught errors/rejections. "
             + "Essential for debugging why a page misbehaves.",
             ["level": prop("string", "Filter: 'error','warn','log','info','debug' or 'all' (default)"),
              "clear": prop("boolean", "Clear the buffer after reading (default false)")]),
        tool("browser_pick_element",
             "Arm an interactive element picker and return the CSS selector of the "
             + "element the user clicks. CALLING THIS TOOL activates the picker "
             + "itself — the page immediately highlights elements on hover and shows "
             + "a 'click an element' banner, then blocks up to 60s for the click. Do "
             + "NOT tell the user to open, enable, or press any picker button, and do "
             + "NOT ask them to copy or paste a selector back — this one call does all "
             + "of that. When the user points at something on the page you can't "
             + "unambiguously target with a selector, just call this and, in the same "
             + "turn, ask them to click it.", [:]),
    ] }

    private static func tool(_ name: String, _ desc: String,
                             _ props: [String: [String: Any]]) -> [String: Any] {
        let required = props.compactMap { (k, v) -> String? in v["_required"] as? Bool == true ? k : nil }
        let cleanProps = props.mapValues { v -> [String: Any] in
            var p = v; p.removeValue(forKey: "_required"); return p
        }
        var schema: [String: Any] = ["type": "object", "properties": cleanProps]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": desc, "inputSchema": schema]
    }
    private static func prop(_ type: String, _ desc: String, required: Bool = false) -> [String: Any] {
        var p: [String: Any] = ["type": type, "description": desc]
        if required { p["_required"] = true }
        return p
    }
}
