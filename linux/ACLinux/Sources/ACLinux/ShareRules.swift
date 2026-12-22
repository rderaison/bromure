import Foundation

/// What a Linux server lets a workspace share from the host, decided in one
/// place for every way a folder gets in (a save of any kind, through
/// ProfileStore.shareGuard, and each start):
///
/// 1. Bromure's own folders (Daemon.hostFoldersExcluded: its state, data,
///    runtime, image and secrets folders), anything in them, and any link
///    that leads there: never.
/// 2. A new folder outside the user's passwd home and outside the folders
///    the server's admin listed (ShareRoots): refused at save. One the
///    workspace already shares (or what it was made from: a duplicate's
///    source, the preferences template) is kept, and still starts.
/// 3. A folder that holds one of Bromure's own: refused as 1 (the whole home
///    of a single-user server, ~/.local, /, /var/lib).
///
/// Judged where the folder really is: every link followed, one component at
/// a time (a dangling one by its target), a part that doesn't exist yet
/// taken as written; and Bromure's own folders also found where the same
/// filesystem is mounted again (a bind mount: /opt/bromure/state is
/// /var/lib/bromure-ac on a shared server). What can't be told is refused.
/// Read-only or not makes no difference.
enum ShareRules {
    /// A folder refused, said in one plain sentence.
    struct Refusal: Error, LocalizedError, CustomStringConvertible, Equatable {
        let folder: String
        let reason: String
        // @port-skip linux-only: ShareRules
        var errorDescription: String? { reason }
        // @port-skip linux-only: ShareRules
        var description: String { reason }
    }

    /// `path` with no link left in it: each component looked at in turn
    /// (lstat), a link replaced by its target (a dangling one too) and
    /// looked at again, ".." taken against what's resolved so far (which
    /// holds no link), a component that doesn't exist kept as written. nil
    /// for a path that isn't a full one, a loop of links, or a component
    /// that can't be looked at (EACCES): what can't be told isn't judged.
    // @port-skip linux-only: ShareRules
    static func resolved(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var todo = Array(path.split(separator: "/").map(String.init).reversed())
        var parts: [String] = []
        var hops = 0
        while let c = todo.popLast() {
            if c == "." { continue }
            if c == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            let here = "/" + (parts + [c]).joined(separator: "/")
            var st = stat()
            guard lstat(here, &st) == 0 else {
                guard errno == ENOENT || errno == ENOTDIR else { return nil }
                parts.append(c)
                continue
            }
            guard st.st_mode & S_IFMT == S_IFLNK else { parts.append(c); continue }
            hops += 1
            guard hops <= 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: here),
                  !target.isEmpty, !target.contains("\0") else { return nil }
            if target.hasPrefix("/") { parts = [] }
            todo.append(contentsOf: target.split(separator: "/").map(String.init).reversed())
        }
        return "/" + parts.joined(separator: "/")
    }

    /// `inner` is `outer` or under it (both resolved).
    // @port-skip linux-only: ShareRules
    static func within(_ outer: String, _ inner: String) -> Bool {
        inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/")
    }

    /// One line of /proc/self/mountinfo: which filesystem (major:minor),
    /// the folder of it mounted (root), and where (point).
    struct Mount: Equatable {
        let device: String, root: String, point: String
    }

    /// The mounts as /proc/self/mountinfo lists them (its \ooo escapes
    /// undone); nil when it can't be read.
    // @port-skip linux-only: ShareRules
    static func mounts(_ text: String? = try? String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8)) -> [Mount]? {
        guard let text, !text.isEmpty else { return nil }
        func unescape(_ s: Substring) -> String {
            var out = [UInt8](), b = Array(s.utf8), i = 0
            while i < b.count {
                if b[i] == 92, i + 3 < b.count, let v = UInt8(String(decoding: b[i + 1...i + 3], as: UTF8.self), radix: 8) {
                    out.append(v); i += 4
                } else { out.append(b[i]); i += 1 }
            }
            return String(decoding: out, as: UTF8.self)
        }
        let found = text.split(separator: "\n").compactMap { line -> Mount? in
            let f = line.split(separator: " ")
            guard f.count >= 5 else { return nil }
            return Mount(device: String(f[2]), root: unescape(f[3]), point: unescape(f[4]))
        }
        return found.isEmpty ? nil : found
    }

    /// Every path `folder` (resolved) can also be reached by: where its
    /// filesystem is mounted again with it in view, and where a part of it
    /// is mounted on its own. `folder` itself first.
    // @port-skip linux-only: ShareRules
    static func aliases(of folder: String, in mounts: [Mount]) -> [String] {
        // The mount it's under: the deepest mount point holding it (the
        // last one listed wins: mounted over).
        guard let m = mounts.enumerated().filter({ within($0.element.point, folder) })
            .max(by: { ($0.element.point.count, $0.offset) < ($1.element.point.count, $1.offset) })?.element else { return [folder] }
        func join(_ a: String, _ rest: Substring) -> String { a == "/" ? (rest.isEmpty ? "/" : String(rest)) : a + rest }
        let inFS = join(m.root, folder.dropFirst(m.point == "/" ? 0 : m.point.count))
        var out = [folder]
        for o in mounts where o.device == m.device {
            // Mounted with it in view: it is there too.
            if within(o.root, inFS) {
                let alias = join(o.point, inFS.dropFirst(o.root == "/" ? 0 : o.root.count))
                if !out.contains(alias) { out.append(alias) }
            // A part of it mounted on its own: that mount point is inside it.
            } else if within(inFS, o.root), !out.contains(o.point) {
                out.append(o.point)
            }
        }
        return out
    }

    /// A folder's identity: the same directory reached by two paths (a bind
    /// mount) has the same.
    struct FileID: Hashable { let dev: UInt64, ino: UInt64 }

    // @port-skip linux-only: ShareRules
    static func fileID(_ path: String) -> FileID? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileID(dev: UInt64(st.st_dev), ino: UInt64(st.st_ino))
    }

    /// The verdict on one folder: the path to hand virtiofsd (link-free as
    /// judged, so a link swapped in afterwards isn't followed somewhere
    /// else), or why not. `home` nil: none can be opened (every new share
    /// is outside). `alreadyShared`: what the workspace shares now (at
    /// start: all of it). `mounts` nil: they can't be read, so nothing can
    /// be shared.
    // @port-skip linux-only: ShareRules
    static func judge(_ path: String, home: String?, excluded: [String], alreadyShared: [String], roots: [String] = [],
                      mounts: [Mount]? = mounts(), id: (String) -> FileID? = fileID) -> Result<String, Refusal> {
        func no(_ why: String) -> Result<String, Refusal> { .failure(Refusal(folder: path, reason: why)) }
        guard path.hasPrefix("/") else { return no("“\(path)” can't be shared: a shared folder needs its full path.") }
        guard let at = resolved(path) else {
            // A home the daemon can't open (ProtectHome hides /home) is
            // usually why: said so, for a folder that isn't kept.
            if home == nil, roots.isEmpty, !alreadyShared.contains(where: { $0 == path || Profile.folderKey($0) == Profile.folderKey(path) }) {
                return no("“\(path)” can't be shared: only folders in your home folder can be added, and this server can't open yours.")
            }
            return no("“\(path)” can't be shared: this server can't look at every folder on its way to tell where it leads.")
        }
        guard let mounts else {
            return no("“\(path)” can't be shared: this server can't read where its folders are mounted, so it can't tell its own data apart.")
        }
        func inside(_ own: String) -> Result<String, Refusal> {
            no("“\(path)” can't be shared: it is inside Bromure's own data (\(own)), which no workspace may see.")
        }
        let owns = excluded.compactMap(resolved)
        for own in owns {
            for alias in aliases(of: own, in: mounts) {
                if within(alias, at) { return inside(own) }
                if within(at, alias) {
                    return no("“\(path)” can't be shared: it holds Bromure's own data (\(own)), which no workspace may see; share a folder inside it instead.")
                }
            }
        }
        // The same folder by a path no mount line tells: it or a parent is
        // one of Bromure's own, by identity.
        var ids: [FileID: String] = [:]
        for own in owns { if let i = id(own) { ids[i] = own } }
        var p = at
        while true {
            if let i = id(p), let own = ids[i] { return inside(own) }
            if p == "/" { break }
            p = (p as NSString).deletingLastPathComponent
            if p.isEmpty { p = "/" }
        }
        if let root = home.flatMap(resolved), within(root, at) { return .success(at) }
        // One the server's admin listed (ShareRoots: already resolved).
        if roots.contains(where: { within($0, at) }) { return .success(at) }
        let kept = alreadyShared.contains { $0 == path || Profile.folderKey($0) == Profile.folderKey(path) || resolved($0) == at }
        if kept { return .success(at) }
        if !roots.isEmpty {
            let listed = roots.joined(separator: ", ")
            guard let home else {
                return no("“\(path)” can't be shared: only folders in the ones this server's admin listed (\(listed)) can be added; this server can't open your home folder.")
            }
            return no("“\(path)” can't be shared: only folders in your home folder (\(home)) or in the ones this server's admin listed (\(listed)) can be added.")
        }
        guard let home else {
            return no("“\(path)” can't be shared: only folders in your home folder can be added, and this server can't open yours.")
        }
        return no("“\(path)” can't be shared: only folders in your home folder (\(home)) can be added.")
    }

    /// Every folder of `paths` judged: their paths for virtiofsd, in order,
    /// or the first refusal.
    // @port-skip linux-only: ShareRules
    static func check(_ paths: [String], home: String?, excluded: [String], alreadyShared: [String],
                      roots: [String] = []) throws -> [String] {
        let now = mounts()
        return try paths.map { try judge($0, home: home, excluded: excluded, alreadyShared: alreadyShared, roots: roots, mounts: now).get() }
    }

    /// The save-side rule (ProfileStore.shareGuard): `profile`'s folders,
    /// unless they are exactly the ones already shared (a write that leaves
    /// them alone: a token refresh, the last-used time, a rename; its start
    /// still judges them).
    // @port-skip linux-only: ShareRules
    static func checkSave(_ profile: Profile, alreadyShared: [String], home: String?, excluded: [String],
                          roots: [String] = []) throws {
        guard profile.folderPaths != alreadyShared else { return }
        _ = try check(profile.folderPaths, home: home, excluded: excluded, alreadyShared: alreadyShared, roots: roots)
    }
}

extension Daemon {
    /// Every save of a workspace or the preferences template in this
    /// daemon's store (under its state dir) goes through ShareRules (set by
    /// `start`; a test sets it itself).
    // @port-skip linux-only: ShareRules at save
    static func installShareGuard(_ config: DaemonConfig) {
        let state = ShareRules.resolved(config.stateDir) ?? config.stateDir
        ProfileStore.shareGuard = { store, profile, already in
            guard let root = ShareRules.resolved(store.rootDir.path), ShareRules.within(state, root) else { return }
            let excluded = Daemon.hostFoldersExcluded(config)
            try ShareRules.checkSave(profile, alreadyShared: already, home: Daemon.shareHome(),
                                     excluded: excluded, roots: ShareRoots.current(excluded: excluded))
        }
    }

    /// `rec`'s host folders as virtiofsd gets them, judged now: a
    /// workspace's by ShareRules (all of them already shared: rules 1 and
    /// 3), a managed machine's only from the daemon's own state (the disk
    /// repair's share of a machine's folder).
    // @port-skip linux-only: ShareRules at start
    func judgedShareFolders(_ rec: VMRecord) throws -> [String] {
        let folders = shareFolders(rec)
        if rec.folders != nil {
            let state = ShareRules.resolved(config.stateDir) ?? config.stateDir
            return try folders.map { f in
                guard let at = ShareRules.resolved(f), ShareRules.within(state, at) else {
                    throw ShareRules.Refusal(folder: f, reason: "“\(f)” can't be shared: a managed machine shares only Bromure's own folders.")
                }
                return at
            }
        }
        return try ShareRules.check(folders, home: Daemon.shareHome(),
                                    excluded: Daemon.hostFoldersExcluded(config), alreadyShared: folders)
    }

    /// The home folder new shares may come from: hostFoldersHome when this
    /// daemon can open it; nil (none) when there's none, it's gone, or it
    /// can't be opened (an --existing account's /home under ProtectHome).
    // @port-skip linux-only: ShareRules
    static func shareHome() -> String? {
        let home = hostFoldersHome()
        guard !home.isEmpty, let dir = opendir(home) else { return nil }
        closedir(dir)
        return home
    }

    /// The folders of `folders` on a mount this daemon can't write (where
    /// it is, after links): a multi-user daemon's ProtectSystem=strict makes
    /// everything but its own state and runtime folders read-only, so a
    /// workspace reads such a share but can't write to it.
    // @port-skip linux-only: ShareRules notice at save
    static func readOnlyHere(_ folders: [String]) -> [String] {
        folders.filter { f in
            var p = ShareRules.resolved(f) ?? f
            var sv = statvfs()
            // A folder not made yet: the mount it would be on.
            while statvfs(p, &sv) != 0 {
                guard errno == ENOENT, p != "/" else { return false }
                p = (p as NSString).deletingLastPathComponent
                if p.isEmpty { p = "/" }
            }
            return sv.f_flag & UInt(ST_RDONLY) != 0
        }
    }

    /// What a save tells about the folders it accepted (`notices` beside
    /// the saved workspace; also logged): those read-only here, but not
    /// one the workspace shares read-only anyway.
    // @port-skip linux-only: ShareRules notice at save
    static func shareNotices(_ saved: [String: Any]) -> [String] {
        let folders = saved["folderPaths"] as? [String] ?? []
        let marked = Set((saved["readOnlyFolderPaths"] as? [String] ?? []).map(Profile.folderKey))
        let notes = readOnlyHere(folders.filter { !Profile.isReadOnly($0, keys: marked) }).map {
            "“\($0)” is read-only on this server: the workspace can read it but not write to it."
        }
        for n in notes { FileHandle.standardError.write(Data(("bromure-ac daemon: \(saved["name"] as? String ?? "?"): " + n + "\n").utf8)) }
        return notes
    }

    /// A VM taken back running (a daemon restarted or upgraded) whose
    /// shares these rules refuse: said by name. It keeps them, mounted,
    /// until it's restarted, and its next start is refused; it isn't
    /// stopped for it. nil when its shares are fine.
    // @port-skip linux-only: ShareRules at adoption
    func adoptedShareWarning(_ rec: VMRecord) -> String? {
        do { _ = try judgedShareFolders(rec); return nil } catch {
            return "bromure-ac daemon: '\(rec.name)': taken back running with a shared folder these rules refuse (\(error)); "
                + "it keeps it until it's restarted, and won't start again with it\n"
        }
    }
}

extension Daemon {
    /// The check a share's virtiofsd runs on the folder as it opens it
    /// (MachineConfig.Share.pin): the directory that descriptor holds is
    /// still at `judged` (no rename or link since), and by what it is (its
    /// path now, device and inode, and its parents') passes the same rules
    /// as at the start. A managed machine's: still inside the state dir.
    // @port-skip linux-only: ShareRules at virtiofsd's open
    func sharePin(_ rec: VMRecord) -> @Sendable (_ judged: String, _ fd: Int32) throws -> Void {
        let managed = rec.folders != nil
        let state = ShareRules.resolved(config.stateDir) ?? config.stateDir
        let excluded = Daemon.hostFoldersExcluded(config), home = Daemon.shareHome()
        return { judged, fd in
            try ShareRules.checkOpened(fd, judged: judged, managedIn: managed ? state : nil, home: home, excluded: excluded)
        }
    }
}

extension ShareRules {
    /// What `fd` (an O_PATH directory) is: its path now, through
    /// /proc/self/fd, and its identity.
    // @port-skip linux-only: ShareRules at virtiofsd's open
    static func opened(_ fd: Int32) -> (path: String, id: FileID)? {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(fd)"),
              path.hasPrefix("/"), !path.hasSuffix(" (deleted)") else { return nil }
        return (path, FileID(dev: UInt64(st.st_dev), ino: UInt64(st.st_ino)))
    }

    /// The folder opened for virtiofsd is the one judged: at the same path,
    /// the same directory there, and allowed by what it is.
    // @port-skip linux-only: ShareRules at virtiofsd's open
    static func checkOpened(_ fd: Int32, judged: String, managedIn state: String?, home: String?, excluded: [String],
                            mounts: [Mount]? = mounts()) throws {
        func no(_ why: String) -> Refusal { Refusal(folder: judged, reason: "“\(judged)” can't be shared: \(why)") }
        guard let (path, id) = opened(fd) else { throw no("it couldn't be opened as a folder.") }
        guard path == judged, fileID(judged) == id else {
            throw no("it changed while the workspace was starting (it is now \(path)); start it again.")
        }
        if let state {
            guard within(state, path) else { throw no("a managed machine shares only Bromure's own folders.") }
            return
        }
        // The rules again, with this directory's own identity for its path.
        let verdict = judge(path, home: home, excluded: excluded, alreadyShared: [path], mounts: mounts,
                            id: { $0 == path ? id : fileID($0) })
        if case .failure(let r) = verdict { throw r }
    }
}
