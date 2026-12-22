import Foundation

/// Where this run's tests put their files: one folder, short enough for a
/// Unix socket's path, that is gone when the process ends.
let testTemp: URL = {
    let fm = FileManager.default
    // A run that crashed or was killed left its own.
    for name in (try? fm.contentsOfDirectory(atPath: "/tmp")) ?? [] where name.hasPrefix("bt-") {
        if let pid = pid_t(name.dropFirst(3)), kill(pid, 0) != 0, errno == ESRCH {
            try? fm.removeItem(atPath: "/tmp/\(name)")
        }
    }
    let dir = URL(fileURLWithPath: "/tmp/bt-\(getpid())", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    atexit { try? FileManager.default.removeItem(atPath: "/tmp/bt-\(getpid())") }
    return dir
}()
