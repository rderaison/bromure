import Foundation

/// Where this process keeps the files of its live sessions: the disk clones,
/// the files received from a guest, the network traces.
///
/// They all sit in one directory per run, held by a lock the kernel drops with
/// the process. So a crash leaves a directory nobody holds, and the next launch
/// can delete exactly that, whatever other copies of Bromure are running.
public final class SessionScratch: @unchecked Sendable {
    /// This process's directory. The first use deletes what dead runs left.
    public static let current: SessionScratch = {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-sessions", isDirectory: true)
        let scratch = SessionScratch(root: root)
        sweepDeadRuns(in: root)
        return scratch
    }()

    /// This run's directory.
    public let url: URL
    private var lockFD: Int32 = -1

    init(root: URL) {
        url = root.appendingPathComponent("run-\(UUID().uuidString)", isDirectory: true)
        let url = self.url
        lockFD = Self.withLock(on: root) {
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return Self.lock(url)
        } ?? -1
        if lockFD < 0 { print("[SessionScratch] could not hold \(url.path): \(String(cString: strerror(errno)))") }
    }

    /// The process keeps `current` for its life; tests let go of theirs.
    deinit { if lockFD >= 0 { close(lockFD) } }

    /// Delete the directories of runs that are over.
    static func sweepDeadRuns(in root: URL) {
        withLock(on: root) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            where name.hasPrefix("run-") {
                let run = root.appendingPathComponent(name, isDirectory: true)
                let fd = lock(run)
                guard fd >= 0 else { continue }   // a live copy holds it
                try? FileManager.default.removeItem(at: run)
                close(fd)
            }
        }
    }

    /// Delete what versions before this layout left in the temporary directory
    /// itself. Nothing there says who owns a file, so this waits for a launch
    /// with no other copy running.
    public static func sweepLegacyLeftovers(
        in tmp: URL = FileManager.default.temporaryDirectory,
        otherCopyRunning: Bool = SessionScratch.otherCopyRunning
    ) {
        guard !otherCopyRunning else { return }
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? []
        where name == "bromure" || (name.hasPrefix("bromure-trace-") && name.contains(".sqlite")) {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }

    /// Whether another Bromure process, either app, is running.
    public static var otherCopyRunning: Bool {
        var pids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        var path = [CChar](repeating: 0, count: 4096)
        return pids.prefix(Int(max(count, 0))).contains { pid in
            guard pid != getpid(), proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            return ["bromure", "bromure-ac"].contains((String(cString: path) as NSString).lastPathComponent)
        }
    }

    // MARK: - Locks

    /// Take the exclusive lock on a directory without waiting; -1 when it is held.
    private static func lock(_ dir: URL) -> Int32 {
        let fd = open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return -1 }
        return fd
    }

    /// Run `body` holding the root's own lock, so that no sweep sees a run's
    /// directory in the moment between its creation and its lock.
    @discardableResult
    private static func withLock<T>(on root: URL, _ body: () -> T) -> T? {
        try? FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        return body()
    }
}
