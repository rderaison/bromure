import ACWindows
import Foundation
import Glibc

/// One of the guest's browser tabs, as tab-agent reports it.
struct GuestTab: Equatable {
    let id: String
    var title: String
    var url: String
    var active: Bool
    var favicon: Data?
    var usingCamera = false
    var usingMicrophone = false
    /// Whether Back and Forward lead anywhere (nil: the image doesn't say).
    var canGoBack: Bool?
    var canGoForward: Bool?
}

/// Native tabs: the host side of the guest's tab-agent.py (macOS's
/// TabBridge). The guest dials host port 5810 and speaks newline-delimited
/// JSON: it reports tabs (upsert, remove, favicon) and the browser shortcuts
/// Openbox grabs (shortcut); the host sends commands (activate, close, new,
/// navigate, reload, back, forward, ...). Everything from the guest is
/// untrusted page-controlled text: titles and URLs are bounded and cleaned
/// before the window draws them.
final class TabLink: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var fd: Int32 = -1
    private(set) var tabs: [GuestTab] = []
    /// Called (on the link's thread) when the tabs changed, and for a shortcut.
    var onChange: (() -> Void)?
    var onShortcut: ((String) -> Void)?
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) { self.log = log }

    func start(runDir: String) throws {
        let l = try GuestPortListener.listen(path: runDir + "/v.sock_5810")
        listenFD = l
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(l, nil, nil)
                if c < 0 { return }
                lock.withLock {
                    if fd >= 0 { Glibc.close(fd) }
                    fd = c
                    tabs = []
                }
                log("tabs: the guest's tab agent connected")
                read(c)
                lock.withLock { if fd == c { fd = -1 } }
                Glibc.close(c)
            }
        }
        t.name = "tab-link"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { if fd >= 0 { Glibc.close(fd); fd = -1 } }
    }

    var snapshot: [GuestTab] { lock.withLock { tabs } }
    var activeTab: GuestTab? { lock.withLock { tabs.first(where: \.active) } }

    // MARK: Commands

    func activate(_ id: String) { send(["cmd": "activate", "id": id]) }
    func close(_ id: String) { send(["cmd": "close", "id": id]) }
    func closeActive() { send(["cmd": "close_active"]) }
    func newTab(url: String = "about:blank") { send(["cmd": "new", "url": url]) }
    /// Chromium's own Ctrl+D (bookmark this page), allowlisted in the guest.
    func bookmarkPage() { send(["cmd": "key_chord", "chord": "ctrl+d"]) }

    /// Every bookmarked URL (the star in the address field).
    func bookmarkedURLs() -> Set<String> {
        var out = Set<String>()
        func walk(_ b: [Bookmark]) {
            for n in b {
                switch n {
                case .url(_, let u): out.insert(u)
                case .folder(_, let c): walk(c)
                }
            }
        }
        walk(bookmarks())
        return out
    }
    func navigate(_ id: String, url: String) { send(["cmd": "navigate", "id": id, "url": url]) }
    func reload(_ id: String) { send(["cmd": "reload", "id": id]) }
    func back(_ id: String) { send(["cmd": "back", "id": id]) }
    func forward(_ id: String) { send(["cmd": "forward", "id": id]) }
    func parkMouse() { send(["cmd": "mouse_park"]) }

    // MARK: Requests (a reply event with the same request_id)

    private var waiting: [String: DispatchSemaphore] = [:]
    private var replies: [String: [String: Any]] = [:]

    /// Sends `cmd` and waits for its reply (off the window's thread), or nil.
    func request(_ cmd: [String: Any], timeout: Double) -> [String: Any]? {
        let id = Foundation.UUID().uuidString
        var c = cmd
        c["request_id"] = id
        let sem = DispatchSemaphore(value: 0)
        lock.withLock { waiting[id] = sem }
        send(c)
        let got = sem.wait(timeout: .now() + timeout) == .success
        return lock.withLock { () -> [String: Any]? in
            waiting[id] = nil
            defer { replies[id] = nil }
            return got ? replies[id] : nil
        }
    }

    /// The tab as a PDF (Page.printToPDF), if the profile allows printing.
    func printPDF(_ id: String) -> Data? {
        guard let r = request(["cmd": "print", "id": id], timeout: 30), let b64 = r["data"] as? String, !b64.isEmpty else { return nil }
        return Data(base64Encoded: b64)
    }

    /// The site's certificate chain (DER, leaf first).
    func certificates(origin: String) -> [Data] {
        let reply = request(["cmd": "get_certificate", "origin": origin], timeout: 10)
        let certs = reply?["certs"] as? [String] ?? []
        log("tabs: \(origin)'s certificate: \(reply == nil ? "no reply" : "\(certs.count) in the chain")")
        return certs.prefix(10).compactMap { Data(base64Encoded: $0) }
    }

    /// Recently visited and recently closed pages (title, URL).
    func history() -> (visited: [(String, String)], closed: [(String, String)]) {
        let r = request(["cmd": "get_history"], timeout: 5) ?? [:]
        func list(_ k: String) -> [(String, String)] {
            (r[k] as? [[String: Any]] ?? []).prefix(25).compactMap {
                guard let u = $0["url"] as? String else { return nil }
                return (Self.clean($0["title"] as? String ?? u, max: 80), Self.clean(u, max: 4096))
            }
        }
        return (list("recently_visited"), list("recently_closed"))
    }

    /// A bookmark: a link, or a folder of them.
    indirect enum Bookmark {
        case url(String, String)
        case folder(String, [Bookmark])
    }

    /// The bookmarks bar's and other bookmarks' trees.
    func bookmarks() -> [Bookmark] {
        guard let tree = request(["cmd": "get_bookmarks"], timeout: 5)?["tree"] as? [String: Any] else { return [] }
        func parse(_ nodes: [[String: Any]], depth: Int) -> [Bookmark] {
            nodes.prefix(200).compactMap { n in
                let name = Self.clean(n["name"] as? String ?? "", max: 80)
                if n["type"] as? String == "url", let u = n["url"] as? String { return .url(name.isEmpty ? u : name, Self.clean(u, max: 4096)) }
                if n["type"] as? String == "folder", depth < 6 { return .folder(name, parse(n["children"] as? [[String: Any]] ?? [], depth: depth + 1)) }
                return nil
            }
        }
        let bar = parse(tree["bookmark_bar"] as? [[String: Any]] ?? [], depth: 0)
        let other = parse(tree["other"] as? [[String: Any]] ?? [], depth: 0)
        return other.isEmpty ? bar : bar + [.folder("Other favorites", other)]
    }

    private func send(_ obj: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: obj) else { return }
        line.append(0x0a)
        lock.withLock {
            guard fd >= 0 else { return }
            line.withUnsafeBytes { p in
                var off = 0
                while off < p.count {
                    let w = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                    if w <= 0 { return }
                    off += w
                }
            }
        }
    }

    // MARK: Events

    private func read(_ s: Int32) {
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Glibc.read(s, &buf, buf.count)
            if n <= 0 { return }
            pending.append(contentsOf: buf[0..<n])
            while let nl = pending.firstIndex(of: 0x0a) {
                let line = pending.subdata(in: pending.startIndex ..< nl)
                pending = pending.subdata(in: nl + 1 ..< pending.endIndex)
                handle(line)
            }
            if pending.count > 96 << 20 { return }  // a line this long isn't the agent's (a PDF can be large)
        }
    }

    private func handle(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let event = obj["event"] as? String else { return }
        switch event {
        case "upsert":
            guard let id = obj["id"] as? String, Self.safeID(id) else { return }
            let title = Self.clean(obj["title"] as? String ?? "", max: 300)
            let url = Self.clean(obj["url"] as? String ?? "", max: 4096)
            let active = obj["active"] as? Bool ?? false
            lock.withLock {
                if active { for i in tabs.indices { tabs[i].active = false } }
                if let i = tabs.firstIndex(where: { $0.id == id }) {
                    tabs[i].title = title
                    tabs[i].url = url
                    tabs[i].active = active
                    tabs[i].usingCamera = obj["using_camera"] as? Bool ?? false
                    tabs[i].usingMicrophone = obj["using_microphone"] as? Bool ?? false
                    if let b = obj["can_go_back"] as? Bool { tabs[i].canGoBack = b }
                    if let f = obj["can_go_forward"] as? Bool { tabs[i].canGoForward = f }
                } else {
                    var t = GuestTab(id: id, title: title, url: url, active: active, favicon: nil)
                    t.canGoBack = obj["can_go_back"] as? Bool
                    t.canGoForward = obj["can_go_forward"] as? Bool
                    tabs.append(t)
                }
            }
            onChange?()
        case "remove":
            guard let id = obj["id"] as? String else { return }
            lock.withLock { tabs.removeAll { $0.id == id } }
            onChange?()
        case "favicon":
            guard let id = obj["id"] as? String, let b64 = obj["data"] as? String, b64.count < 200_000,
                  let data = Data(base64Encoded: b64) else { return }
            lock.withLock { if let i = tabs.firstIndex(where: { $0.id == id }) { tabs[i].favicon = data } }
            onChange?()
        case "shortcut":
            if let key = obj["key"] as? String, key.count <= 32 { onShortcut?(key) }
        case "pdf", "certificate", "bookmarks", "history":
            guard let rid = obj["request_id"] as? String else { return }
            lock.withLock {
                guard let sem = waiting[rid] else { return }
                replies[rid] = obj
                sem.signal()
            }
        default:
            break
        }
    }

    static func safeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    /// Page-controlled text for display: no control or bidi-override
    /// characters, bounded.
    static func clean(_ s: String, max: Int) -> String {
        let forbidden: Set<Unicode.Scalar> = ["\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
                                              "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{200E}", "\u{200F}"]
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars where !forbidden.contains(u) {
            out.append(u.properties.generalCategory == .control ? " " : u)
        }
        return String(String(out).prefix(max))
    }
}
