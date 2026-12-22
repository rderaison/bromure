import Foundation

/// What a Linux server lets a workspace share from the host, decided in one
/// place for every way a folder gets in (a save of any kind, through
/// ProfileStore.shareGuard, and each start):
///
/// 1. Bromure's own folders (Daemon.hostFoldersExcluded: its state, data,
///    runtime, image and secrets folders), anything in them, and any link
///    that leads there: never.
/// 2. A new folder outside the user's passwd home: refused at save. One the
///    workspace already shares (or what it was made from: a duplicate's
///    source, the preferences template) is kept, and still starts.
/// 3. A folder that holds one of Bromure's own: refused as 1 (the whole home
///    of a single-user server, ~/.local, /, /var/lib).
///
/// Judged after realpath; a path that doesn't exist yet by its nearest
/// existing parent. Read-only or not makes no difference.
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

    /// `path` where it really is: realpath, or for a path that doesn't exist
    /// (yet), its nearest existing parent's realpath with the rest put back
    /// (no link can hide in what doesn't exist). nil for a path that isn't
    /// a full one.
    // @port-skip linux-only: ShareRules
    static func resolved(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var head = path, rest: [String] = []
        while true {
            if let r = realpath(head, nil) {
                defer { free(r) }
                let base = String(cString: r)
                guard !rest.isEmpty else { return base }
                return ((base as NSString).appendingPathComponent(rest.reversed().joined(separator: "/")) as NSString).standardizingPath
            }
            guard head != "/" else { return nil }
            rest.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
            if head.isEmpty { head = "/" }
        }
    }

    /// `inner` is `outer` or under it (both resolved).
    // @port-skip linux-only: ShareRules
    static func within(_ outer: String, _ inner: String) -> Bool {
        inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/")
    }

    /// The verdict on one folder: the path to hand virtiofsd (as judged, so
    /// a link swapped in afterwards isn't followed somewhere else), or why
    /// not. `home` nil: none can be read (every new share is outside).
    /// `alreadyShared`: what the workspace shares now (at start: all of it).
    // @port-skip linux-only: ShareRules
    static func judge(_ path: String, home: String?, excluded: [String], alreadyShared: [String]) -> Result<String, Refusal> {
        func no(_ why: String) -> Result<String, Refusal> { .failure(Refusal(folder: path, reason: why)) }
        guard let at = resolved(path) else { return no("“\(path)” can't be shared: a shared folder needs its full path.") }
        for own in excluded.compactMap(resolved) {
            if within(own, at) {
                return no("“\(path)” can't be shared: it is inside Bromure's own data (\(own)), which no workspace may see.")
            }
            if within(at, own) {
                return no("“\(path)” can't be shared: it holds Bromure's own data (\(own)), which no workspace may see; share a folder inside it instead.")
            }
        }
        if let root = home.flatMap(resolved), within(root, at) { return .success(at) }
        let kept = alreadyShared.contains { $0 == path || Profile.folderKey($0) == Profile.folderKey(path) || resolved($0) == at }
        if kept { return .success(at) }
        guard let home else {
            return no("“\(path)” can't be shared: only folders in your home folder can be added, and this server can't read yours.")
        }
        return no("“\(path)” can't be shared: only folders in your home folder (\(home)) can be added.")
    }

    /// Every folder of `paths` judged: their paths for virtiofsd, in order,
    /// or the first refusal.
    // @port-skip linux-only: ShareRules
    static func check(_ paths: [String], home: String?, excluded: [String], alreadyShared: [String]) throws -> [String] {
        try paths.map { try judge($0, home: home, excluded: excluded, alreadyShared: alreadyShared).get() }
    }

    /// The save-side rule (ProfileStore.shareGuard): `profile`'s folders,
    /// unless they are exactly the ones already shared (a write that leaves
    /// them alone: a token refresh, the last-used time, a rename; its start
    /// still judges them).
    // @port-skip linux-only: ShareRules
    static func checkSave(_ profile: Profile, alreadyShared: [String], home: String?, excluded: [String]) throws {
        guard profile.folderPaths != alreadyShared else { return }
        _ = try check(profile.folderPaths, home: home, excluded: excluded, alreadyShared: alreadyShared)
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
            let home = Daemon.hostFoldersHome()
            try ShareRules.checkSave(profile, alreadyShared: already, home: home.isEmpty ? nil : home,
                                     excluded: Daemon.hostFoldersExcluded(config))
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
        let home = Daemon.hostFoldersHome()
        return try ShareRules.check(folders, home: home.isEmpty ? nil : home,
                                    excluded: Daemon.hostFoldersExcluded(config), alreadyShared: folders)
    }
}
