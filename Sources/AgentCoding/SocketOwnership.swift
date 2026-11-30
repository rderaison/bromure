import Foundation
import Darwin

/// One live owner of a Unix socket's pathname, across processes.
///
/// Finding CWE-362: "Concurrent Sidecar launches can replace each other's
/// control socket". The embedded Sidecar (Bromure AC's This Mac) and the
/// standalone one share a control socket, a sessions file and a tmux
/// server. Each checked whether the socket answered, then started -- and
/// start's first act was `unlink` before `bind`. Two launching at once both
/// saw nothing, and the second unlinked the first's live socket: two
/// engines on one sessions file and tmux server, requests going to either.
///
/// Now an instance holds an exclusive `flock` for its whole life, taken
/// before it looks and kept while it serves; a socket path is only removed
/// when nothing answers on it. The kernel drops the lock when the process
/// ends, crash or not, so a dead instance never blocks the next.
/// (Shared with Bromure Sidecar through Sources/AgentHost/Shared.)
enum SocketOwnership {
    /// Take `lockPath` for the rest of this process's life: the descriptor
    /// returned is never to be closed. nil when another process holds it.
    static func claim(lockPath: String) -> Int32? {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            close(fd)
            return nil
        }
        return fd
    }

    /// Something accepts connections at `path` now.
    static func isLive(_ path: String) -> Bool {
        guard let fd = connect(path) else { return false }
        close(fd)
        return true
    }

    /// Clear `path` for a new listener: removes a socket nobody answers on
    /// (a previous run's), never a live one. False when one is live.
    static func clearStale(_ path: String) -> Bool {
        if isLive(path) { return false }
        unlink(path)
        return true
    }

    private static func connect(_ path: String) -> Int32? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { close(fd); return nil }
        return fd
    }
}
