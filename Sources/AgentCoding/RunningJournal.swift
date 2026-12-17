import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which workspaces a Bromure process has running, on disk for as long as
/// they run: rewritten whenever one starts or stops, removed at a clean
/// quit. A journal left behind by a process that is gone means it died with
/// those VMs up (a crash, a SIGKILL; a caught SIGTERM removes it): the next
/// start of the app offers to bring them back.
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
    /// When that process started (`processStartTime`): with the pid, which
    /// macOS hands out again, its identity. nil in a journal from before
    /// it was recorded, or where it can't be read.
    var processStart: Double? = nil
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
                      pid: Int32 = getpid(), processStart: Double? = myStart, now: Date = Date()) {
        let url = url(pid: pid, in: dir)
        guard !workspaces.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        save(RunningJournal(pid: pid, processStart: processStart, savedAt: now, workspaces: workspaces), to: url)
    }

    /// This process's start time, read once.
    static let myStart: Double? = processStartTime(getpid())

    /// A clean quit: nothing to offer at the next start.
    static func remove(in dir: URL = defaultDirectory, pid: Int32 = getpid()) {
        try? FileManager.default.removeItem(at: url(pid: pid, in: dir))
    }

    /// At launch: every journal whose process is gone (or is this one: a
    /// predecessor with the same pid) is merged into the crashed file and
    /// removed. A journal whose process lives (the other process, still up)
    /// stays. An unreadable one is dropped.
    ///
    /// Alive means the same process, not just the same pid: macOS gives a
    /// dead process's pid to another, and a crash's journal must not pass
    /// for a live one's while that other runs. Its recorded start time must
    /// match the one now running under the pid (`startTime`).
    static func adoptOrphans(in dir: URL = defaultDirectory, myPID: Int32 = getpid(),
                             isAlive: (Int32) -> Bool = RunningJournal.processAlive,
                             startTime: (Int32) -> Double? = RunningJournal.processStartTime) {
        // The app and its login agent both adopt at launch, and a reboot can
        // start them together: one at a time, or one's merge overwrites the
        // other's.
        withLock(dir) { adoptLocked(in: dir, myPID: myPID, isAlive: isAlive, startTime: startTime) }
    }

    /// The journal's own process is the one running under its pid now.
    private static func isLive(_ j: RunningJournal, isAlive: (Int32) -> Bool,
                               startTime: (Int32) -> Double?) -> Bool {
        guard isAlive(j.pid) else { return false }
        // A journal from before the start time was kept: the pid alone.
        guard let started = j.processStart else { return true }
        return startTime(j.pid) == started
    }

    private static func adoptLocked(in dir: URL, myPID: Int32, isAlive: (Int32) -> Bool,
                                    startTime: (Int32) -> Double?) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let crashed = crashedURL(in: dir)
        var merged = load(crashed)
        for f in files where f.lastPathComponent.hasPrefix("running-") && f.pathExtension == "json" {
            guard let j = load(f) else { try? FileManager.default.removeItem(at: f); continue }
            if j.pid != myPID, isLive(j, isAlive: isAlive, startTime: startTime) { continue }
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

    /// When the process `pid` started (seconds since 1970, to the
    /// microsecond, as the kernel keeps it); nil when there is none or it
    /// can't be read.
    static func processStartTime(_ pid: Int32) -> Double? {
        #if canImport(Darwin)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
        #else
        return nil
        #endif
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
