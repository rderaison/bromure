import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which workspaces a Bromure process has running, on disk for as long as
/// they run: rewritten whenever one starts or stops, removed at a clean
/// quit. A journal left behind by a process that is gone means it died with
/// those VMs up (a crash, a kill): the next start of the app offers to bring
/// them back.
///
/// One file per process (`running-<pid>.json`): the app, its login agent
/// and a test instance beside them each keep their own. At launch, every
/// journal whose process is gone is moved into `crashed.json`
/// (`adoptOrphans`), which the app offers and removes (`takeCrashed`). The
/// login agent has no window to ask from, so what it finds waits there for
/// the app.
struct RunningJournal: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var profileID: UUID
        var name: String
    }
    var pid: Int32
    var savedAt: Date
    var workspaces: [Entry]

    /// Older than this, a crash's leftovers aren't offered (the app wasn't
    /// started again for weeks): the same age the quit's restore plan keeps.
    static let maxAge: TimeInterval = 14 * 24 * 3600

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC", isDirectory: true)
            .appendingPathComponent("running", isDirectory: true)
    }

    static func url(pid: Int32, in dir: URL) -> URL {
        dir.appendingPathComponent("running-\(pid).json")
    }

    static func crashedURL(in dir: URL) -> URL {
        dir.appendingPathComponent("crashed.json")
    }

    /// Record what runs now; nothing running: no journal.
    static func write(_ workspaces: [Entry], in dir: URL = defaultDirectory,
                      pid: Int32 = getpid(), now: Date = Date()) {
        let url = url(pid: pid, in: dir)
        guard !workspaces.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        save(RunningJournal(pid: pid, savedAt: now, workspaces: workspaces), to: url)
    }

    /// A clean quit: nothing to offer at the next start.
    static func remove(in dir: URL = defaultDirectory, pid: Int32 = getpid()) {
        try? FileManager.default.removeItem(at: url(pid: pid, in: dir))
    }

    /// At launch: every journal whose process is gone (or is this one: a
    /// predecessor with the same pid) is merged into the crashed file and
    /// removed. A journal whose process lives (the other process, still up)
    /// stays. An unreadable one is dropped.
    static func adoptOrphans(in dir: URL = defaultDirectory, myPID: Int32 = getpid(),
                             isAlive: (Int32) -> Bool = RunningJournal.processAlive) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let crashed = crashedURL(in: dir)
        var merged = load(crashed)
        for f in files where f.lastPathComponent.hasPrefix("running-") && f.pathExtension == "json" {
            guard let j = load(f) else { try? FileManager.default.removeItem(at: f); continue }
            if j.pid != myPID, isAlive(j.pid) { continue }
            var m = merged ?? RunningJournal(pid: j.pid, savedAt: j.savedAt, workspaces: [])
            for w in j.workspaces where !m.workspaces.contains(where: { $0.profileID == w.profileID }) {
                m.workspaces.append(w)
            }
            m.savedAt = max(m.savedAt, j.savedAt)
            merged = m
            // Saved before the journal goes: a failure in between offers it
            // twice at worst, never not at all.
            save(m, to: crashed)
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// What crashed processes left running, read AND removed (so a start
    /// that dies while restoring doesn't offer it again), recent ones only.
    static func takeCrashed(in dir: URL = defaultDirectory, now: Date = Date()) -> [Entry] {
        let url = crashedURL(in: dir)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let j = load(url)
        do { try FileManager.default.removeItem(at: url) } catch { return [] }
        guard let j, now.timeIntervalSince(j.savedAt) < maxAge else { return [] }
        return j.workspaces
    }

    /// `pid` names a live process (one this user may not signal counts).
    static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func load(_ url: URL) -> RunningJournal? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(RunningJournal.self, from: data)
    }

    private static func save(_ j: RunningJournal, to url: URL) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(j) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
