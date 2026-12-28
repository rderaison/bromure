import Foundation

/// A folder read a bounded slice at a time, each slice where the last
/// one stopped: a huge folder is never materialized, and every name in it
/// comes up in turn (a listing restarted at the top each tick kept
/// returning the same first names, and a flood of them hid the rest).
/// At the end it closes, so the next slice reopens: new files, and the
/// folder as it is now. Not thread-safe: one owner, one queue. Shared by the
/// macOS sandbox's outbox poll and the Linux daemon's.
final class OutboxDirCursor {
    /// Outbox names looked at per tick, and of its URL relay and hook
    /// folders: the guest can fill any of them with files (CWE-400).
    static let maxOutboxEntriesPerTick = 2048
    static let maxRelayNamesPerTick = 4096
    /// Names kept from the relay (or the hooks' folder) per tick; the ones
    /// that don't match are skipped while reading, so they can't fill this.
    static let maxRelayEntriesPerTick = 256
    /// More URL files than this in one tick's listing is a flood.
    static let urlBacklogHighWater = 64

    #if canImport(Darwin)
    private var dir: UnsafeMutablePointer<DIR>?
    #else
    private var dir: OpaquePointer?
    #endif
    deinit { if let dir { closedir(dir) } }

    /// Up to `keep` names that pass `match`, looking at `examine` names
    /// at most (no "." or ".."); nil when the folder can't be opened.
    func next(_ url: URL, examine: Int, keep: Int, match: (String) -> Bool = { _ in true }) -> [String]? {
        if dir == nil { dir = opendir(url.path) }
        guard let d = dir else { return nil }
        var names: [String] = []
        var seen = 0
        while seen < examine, names.count < keep {
            guard let ent = readdir(d) else {
                closedir(d)
                dir = nil
                break
            }
            let name = DirEntry.name(ent)
            if name == "." || name == ".." { continue }
            seen += 1
            if match(name) { names.append(name) }
        }
        return names
    }

    /// Close now: the next slice starts over (the folder is gone, or
    /// isn't one any more).
    func reset() {
        if let dir { closedir(dir) }
        dir = nil
    }
}

/// What readdir returned, read where it is. An entry is only as long as its
/// name, not the whole `dirent`: `ent.pointee.d_name` copies all of the field
/// (256 bytes, 1024 on macOS), past the end of the folder's buffer for the
/// last entries in it -- a crash when nothing is mapped there.
enum DirEntry {
    private static let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name)!

    static func name(_ ent: UnsafeMutablePointer<dirent>) -> String {
        String(cString: UnsafeRawPointer(ent).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self))
    }
}
