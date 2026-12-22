import Foundation

/// The folders of the machine that runs the VMs, for a client that picks one
/// to share with a workspace: that machine's disk isn't the client's, so its
/// own open panel shows the wrong files. Folder names only, never files or
/// their contents.
enum HostFolders {
    /// `GET /host-folders?path=<folder>`; no path is the home folder.
    static let route = "/host-folders"
    /// The most folders one answer lists.
    static let limit = 2000

    static func isRoute(_ path: String) -> Bool { path == route || path.hasPrefix(route + "?") }

    static func requestPath(_ folder: String?) -> String {
        guard let folder else { return route }
        var plain = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7F}"))
        plain.insert(charactersIn: "/-._~")
        return route + "?path=" + (folder.addingPercentEncoding(withAllowedCharacters: plain) ?? "")
    }

    /// The answer to `requestPath`. `confined`: nothing outside `home` is
    /// listed or named, whatever is asked: "..", or a link that leads out.
    /// `excluding`: folders never listed, opened or named, as if outside
    /// the home (a Linux server's own state, data and runtime folders),
    /// whatever links lead to them.
    static func answer(_ requestPath: String, home: String, confined: Bool, excluding: [String] = [],
                       limit: Int = limit) -> (status: Int, body: [String: Any]) {
        var asked: String?
        if let query = requestPath.split(separator: "?", maxSplits: 1).dropFirst().first {
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.first == "path" else { continue }
                guard let v = String(kv.count == 2 ? kv[1] : "").removingPercentEncoding else {
                    return refusal(400, "invalid", "The folder's path can't be read.")
                }
                asked = v
            }
        }
        // Unreadable (a home ProtectHome hides): said, and nothing else tried.
        guard let root = resolved(home) else { return refusal(403, "unreadable", "The home folder can't be read.") }
        let fenced = excluding.compactMap(resolved)
        func shut(_ p: String) -> Bool { fenced.contains { contains($0, p) } }
        var path = asked.flatMap { $0.isEmpty ? nil : $0 } ?? root
        if path == "~" { path = root } else if path.hasPrefix("~/") { path = root + path.dropFirst() }
        guard isAbsolute(path), !path.contains("\0") else {
            return refusal(400, "invalid", "The folder's path must be a full one.")
        }
        let real = resolved(path)
        // The same answer whether or not it exists: what's outside isn't told.
        let at = real ?? (path as NSString).standardizingPath
        guard !confined || contains(root, at), !shut(at) else {
            return refusal(403, "outside", "Only folders in the home folder can be shared from here.")
        }
        var isDir: ObjCBool = false
        guard let real, FileManager.default.fileExists(atPath: real, isDirectory: &isDir), isDir.boolValue else {
            return refusal(404, "missing", "There's no such folder.")
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: real) else {
            return refusal(403, "unreadable", "This folder can't be read.")
        }
        let base = real.hasSuffix("/") ? real : real + "/"
        var folders: [[String: Any]] = []
        var truncated = false
        for name in names.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: base + name, isDirectory: &dir), dir.boolValue else { continue }
            if confined || !fenced.isEmpty {
                guard let r = resolved(base + name), !confined || contains(root, r), !shut(r) else { continue }
            }
            if folders.count == limit { truncated = true; break }
            folders.append(["name": name, "path": base + name])
        }
        var body: [String: Any] = ["path": real, "home": root, "confined": confined,
                                   "folders": folders, "truncated": truncated]
        let parent = (real as NSString).deletingLastPathComponent
        if parent != real, !parent.isEmpty, !confined || contains(root, parent) { body["parent"] = parent }
        return (200, body)
    }

    private static func refusal(_ status: Int, _ code: String, _ text: String) -> (status: Int, body: [String: Any]) {
        (status, ["error": text, "code": code])
    }

    static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    private static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        return (path as NSString).isAbsolutePath
        #else
        return path.hasPrefix("/")
        #endif
    }

    /// `path` with every link followed; nil when it isn't there.
    private static func resolved(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
        #endif
    }
}

/// One answer of `GET /host-folders`, as a client reads it.
struct HostFolderListing: Equatable, Sendable {
    struct Folder: Identifiable, Equatable, Sendable {
        var name: String
        var path: String
        var id: String { path }
        var isHidden: Bool { name.hasPrefix(".") }
    }
    var path: String
    var home: String
    var parent: String?
    var confined: Bool
    var folders: [Folder]
    var truncated: Bool

    init?(_ d: [String: Any]) {
        guard let path = d["path"] as? String, let list = d["folders"] as? [[String: Any]] else { return nil }
        self.path = path
        home = d["home"] as? String ?? path
        parent = d["parent"] as? String
        confined = d["confined"] as? Bool ?? false
        truncated = d["truncated"] as? Bool ?? false
        folders = list.compactMap { f in
            guard let name = f["name"] as? String, let path = f["path"] as? String else { return nil }
            return Folder(name: name, path: path)
        }
    }
}

enum HostFolderError: Error, Equatable {
    /// An older Bromure there: no such route.
    case unsupported
    case outside, missing, unreadable
    case noAnswer
    case other(String)

    init(status: Int, body: [String: Any]) {
        switch body["code"] as? String {
        case "outside": self = .outside
        case "missing": self = .missing
        case "unreadable": self = .unreadable
        default: self = status == 404 ? .unsupported : .other(body["error"] as? String ?? "HTTP \(status)")
        }
    }
}
