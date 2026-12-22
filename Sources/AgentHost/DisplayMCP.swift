import Crypto
import Foundation
#if !AGENT_HOST
@testable import bromure_ac   // compiled into the tests (Tests/AgentCodingTests/Sidecar)
#endif

/// `bromure-sidecar __mcp-display`: the stdio MCP server that lets an agent on
/// this Mac show the user a picture, a video, a chart or a mod in the chat, or
/// hand them a file. The same tools a workspace has (bromure-display-mcp.py;
/// a Mac has no Python to count on). Nothing is sent from here: the chat draws
/// the call from the agent's transcript and reads the file over the machine's
/// own file route. This only checks the call, so a bad one fails to the agent
/// instead of showing the user a broken card.
enum DisplayMCP {
    static let maxImage = 25 << 20
    static let maxVideo = 500 << 20
    static let maxSpec = 2 << 20
    static let maxSend = 16 << 30
    static let guestHome = "/home/ubuntu"

    typealias Reply = (text: String, isError: Bool)

    static func run() -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        while let line = readLine() {
            guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let reply = answer(msg),
                  let out = try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes])
            else { continue }
            // `write(_:)` raises on a closed pipe, and Swift can't catch it.
            do { try FileHandle.standardOutput.write(contentsOf: out + Data([0x0A])) } catch { return 0 }
        }
        return 0
    }

    /// The reply to one JSON-RPC message; nil for a notification.
    static func answer(_ msg: [String: Any], home: String = NSHomeDirectory()) -> [String: Any]? {
        guard let id = msg["id"] else { return nil }
        func result(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
        switch msg["method"] as? String ?? "" {
        case "initialize":
            return result(["protocolVersion": "2025-03-26",
                           "serverInfo": ["name": "bromure-display", "version": "1"],
                           "capabilities": ["tools": ["listChanged": false]],
                           "instructions": DisplayMCPCatalog.instructions])
        case "ping":
            return result([:])
        case "tools/list":
            let tools = (try? JSONSerialization.jsonObject(with: Data(DisplayMCPCatalog.toolsJSON.utf8))) ?? [Any]()
            return result(["tools": tools])
        case "tools/call":
            let p = msg["params"] as? [String: Any] ?? [:]
            let r = call(p["name"] as? String ?? "", p["arguments"] as? [String: Any] ?? [:], home: home)
            var out: [String: Any] = ["content": [["type": "text", "text": r.text]]]
            if r.isError { out["isError"] = true }
            return result(out)
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]
        }
    }

    static func call(_ name: String, _ args: [String: Any], home: String) -> Reply {
        do {
            switch name {
            case "show_media":
                let (path, kind, size) = try media(args, home: home)
                keep(path, home: home)
                return ("Shown to the user in the chat: the \(kind) \(path) (\(max(1, size / 1024)) KB). They can pop it out into a window.", false)
            case "send_file":
                let (path, size) = try sendable(args, home: home)
                keep(path, home: home)
                return ("Offered to the user in the chat as a download: \((path as NSString).lastPathComponent) (\(human(size))). They save it on their own computer from there.", false)
            case "show_chart":
                try chart(args)
                return ("Shown to the user in the chat as an interactive chart. They can pop it out into a window.", false)
            case "show_mod":
                for path in try mod(args, home: home) { keep(path, home: home) }
                return ("Panel published. Use the same id to update the pinned version.", false)
            default:
                return ("Unknown tool: \(name)", true)
            }
        } catch {
            return ((error as? Refusal)?.message ?? error.localizedDescription, true)
        }
    }

    // MARK: Checks

    struct Refusal: Error { let message: String }

    /// The file on this Mac: a client names the home /home/ubuntu.
    static func real(_ path: String, home: String) -> String {
        path == guestHome || path.hasPrefix(guestHome + "/") ? home + path.dropFirst(guestHome.count) : path
    }

    /// A regular file's path as given, and its size.
    private static func file(_ args: [String: Any], home: String) throws -> (path: String, size: Int) {
        guard let path = args["path"] as? String, !path.isEmpty else { throw Refusal(message: "`path` is required.") }
        guard path.hasPrefix("/") else {
            throw Refusal(message: "`path` must be absolute (e.g. \(URL(fileURLWithPath: path).path)).")
        }
        var st = stat()
        guard !path.contains("\0"), stat(real(path, home: home), &st) == 0 else {
            throw Refusal(message: "No such file: \(path)")
        }
        if st.st_mode & S_IFMT == S_IFDIR {
            throw Refusal(message: "That's a folder: archive it first (e.g. tar czf /tmp/x.tgz -C \(path) .) and send the archive.")
        }
        guard st.st_mode & S_IFMT == S_IFREG else { throw Refusal(message: "Not a regular file: \(path)") }
        guard access(real(path, home: home), R_OK) == 0 else { throw Refusal(message: "Can't read \(path).") }
        return (path, Int(st.st_size))
    }

    static func media(_ args: [String: Any], home: String) throws -> (path: String, kind: String, size: Int) {
        let (path, size) = try file(args, home: home)
        switch DisplayMediaKind(path: path) {
        case .image?:
            guard size <= maxImage else { throw Refusal(message: "The image is \(size >> 20) MB; the limit is 25 MB.") }
            return (path, "image", size)
        case .video?:
            guard size <= maxVideo else { throw Refusal(message: "The video is \(size >> 20) MB; the limit is 500 MB.") }
            return (path, "video", size)
        case nil:
            func list(_ s: Set<String>) -> String { s.sorted().map { "." + $0 }.joined(separator: ", ") }
            let ext = (path as NSString).pathExtension
            throw Refusal(message: "Not a supported image or video (\(ext.isEmpty ? "no extension" : "." + ext)). "
                + "Images: \(list(DisplayMediaKind.imageExt)). Videos: \(list(DisplayMediaKind.videoExt)).")
        }
    }

    static func sendable(_ args: [String: Any], home: String) throws -> (path: String, size: Int) {
        let f = try file(args, home: home)
        guard f.size <= maxSend else { throw Refusal(message: "The file is \(f.size >> 30) GB; the limit is 16 GB.") }
        return f
    }

    static func chart(_ args: [String: Any]) throws {
        var spec = args["spec"]
        if let s = spec as? String {
            guard let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) else {
                throw Refusal(message: "`spec` isn't valid JSON.")
            }
            spec = o
        }
        guard let obj = spec as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: obj) else {
            throw Refusal(message: "`spec` must be a Vega-Lite specification (a JSON object).")
        }
        guard data.count <= maxSpec else {
            throw Refusal(message: "The spec is over 2 MB; aggregate or sample the data first.")
        }
        guard ["mark", "layer", "concat", "hconcat", "vconcat", "facet", "repeat", "spec"].contains(where: { obj[$0] != nil }) else {
            throw Refusal(message: "That doesn't look like a Vega-Lite spec (no mark, layer, concat, facet or repeat).")
        }
        func loadsURL(_ node: Any) -> Bool {
            if let d = node as? [String: Any] {
                return (d["data"] as? [String: Any])?["url"] != nil || d.values.contains(where: loadsURL)
            }
            return (node as? [Any])?.contains(where: loadsURL) ?? false
        }
        guard !loadsURL(obj) else {
            throw Refusal(message: "Put the data inline (data.values): the chart renders offline and can't load URLs.")
        }
    }

    /// The panel's files, once the chat's own reader (`AgentMod.parse`) takes
    /// it: what it would drop is refused here.
    static func mod(_ args: [String: Any], home: String) throws -> Set<String> {
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.withoutEscapingSlashes]),
              data.count <= 65536 else { throw Refusal(message: "The panel is over 64 KiB.") }
        guard AgentMod.parse("show_mod", String(decoding: data, as: UTF8.self)) != nil else {
            throw Refusal(message: "Invalid panel. Give at least one row, note, chart, media item, file or widget, and check "
                + "field types and size limits. Charts: unique labels, unique series names, one number per label in every series; "
                + "a donut takes one series, with no negative value and at least one above zero; sankey takes links and gantt takes "
                + "tasks only, with valid dates, known names and no cycles. Widgets: unique ids, parents that are boxes, options for "
                + "select and tabs, one value per cell. Paths: absolute, without \"..\".")
        }
        var paths = Set<String>()
        for m in args["media"] as? [[String: Any]] ?? [] { paths.insert(try media(m, home: home).path) }
        for f in args["files"] as? [[String: Any]] ?? [] { paths.insert(try sendable(f, home: home).path) }
        return paths
    }

    static func human(_ n: Int) -> String {
        if n < 1024 { return "\(n) bytes" }
        var v = Double(n) / 1024
        for unit in ["KB", "MB"] {
            if v < 1024 { return String(format: "%.1f %@", v, unit) }
            v /= 1024
        }
        return String(format: "%.1f GB", v)
    }

    // MARK: The kept copy

    static let keepBudget = 2 << 30
    static let keepMaxFile = 512 << 20

    /// Where the chat looks once the original is gone (a screenshot in /tmp):
    /// DisplayKeep.path, under this Mac's home.
    static func keptURL(_ path: String, home: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let ext = (path as NSString).pathExtension.lowercased()
        return URL(fileURLWithPath: home).appendingPathComponent(".bromure/display")
            .appendingPathComponent(String(digest.prefix(32)) + (ext.isEmpty ? "" : "." + ext))
    }

    /// Best effort: the card still reads the original. Only this user may read
    /// the copies, whatever the original allowed. The oldest go past `budget`.
    static func keep(_ path: String, home: String, budget: Int = keepBudget) {
        let fm = FileManager.default
        let src = URL(fileURLWithPath: real(path, home: home)).resolvingSymlinksInPath()
        let dst = keptURL(path, home: home), dir = dst.deletingLastPathComponent()
        guard let size = try? fm.attributesOfItem(atPath: src.path)[.size] as? Int, size <= keepMaxFile,
              src != dst.resolvingSymlinksInPath() else { return }
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.copyItem(at: src, to: tmp)   // a clone on APFS: no space taken
            try fm.setAttributes([.posixPermissions: 0o600, .modificationDate: Date()], ofItemAtPath: tmp.path)
            guard rename(tmp.path, dst.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? fm.removeItem(at: tmp)
            return
        }
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let kept = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? [])
            .compactMap { u -> (url: URL, at: Date, size: Int)? in
                guard u.pathExtension != "tmp", let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true else { return nil }
                return (u, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
            }
            .sorted { $0.at > $1.at }
        var total = 0
        for f in kept {
            total += f.size
            if total > budget, f.url.lastPathComponent != dst.lastPathComponent { try? fm.removeItem(at: f.url) }
        }
    }
}
