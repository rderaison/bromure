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
        // The app and its login agent both adopt at launch, and a reboot can
        // start them together: one at a time, or one's merge overwrites the
        // other's.
        withLock(dir) { adoptLocked(in: dir, myPID: myPID, isAlive: isAlive) }
    }

    private static func adoptLocked(in dir: URL, myPID: Int32, isAlive: (Int32) -> Bool) {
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
            // The journal goes only once the crash file holds it: a write
            // that failed (a full disk) keeps it for the next start to adopt,
            // and nothing more is moved now. A failure in between offers it
            // twice at worst, never not at all.
            guard save(m, to: crashed) else { return }
            merged = m
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// What crashed processes left running, read AND removed (so a start
    /// that dies while restoring doesn't offer it again), recent ones only.
    static func takeCrashed(in dir: URL = defaultDirectory, now: Date = Date()) -> [Entry] {
        withLock(dir) { takeLocked(in: dir, now: now) }
    }

    private static func takeLocked(in dir: URL, now: Date) -> [Entry] {
        let url = crashedURL(in: dir)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let j = load(url)
        do { try FileManager.default.removeItem(at: url) } catch { return [] }
        guard let j, now.timeIntervalSince(j.savedAt) < maxAge else { return [] }
        return j.workspaces
    }

    /// `body` under an exclusive lock on the directory's lock file (taken
    /// blocking: the other holder only moves a few small files). No lock to
    /// be had (no directory, no file): `body` runs anyway.
    private static func withLock<T>(_ dir: URL, _ body: () -> T) -> T {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }   // closing drops the flock
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
        return body()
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

    /// False if `j` isn't on disk at `url` (nothing encoded, the write failed).
    @discardableResult
    private static func save(_ j: RunningJournal, to url: URL) -> Bool {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(j) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        do { try data.write(to: url, options: .atomic) } catch { return false }
        return true
    }
}
