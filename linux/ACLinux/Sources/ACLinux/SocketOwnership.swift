import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// One live owner of a Unix socket's pathname, across processes (macOS:
/// Sources/AgentCoding/SocketOwnership.swift, for Bromure Sidecar).
///
/// Finding CWE-362: "Concurrent Sidecar launches can replace each other's
/// control socket". The daemon had the same race: it unlinked its control
/// socket before binding, so a second `bromure-ac daemon` for the same user
/// (a manual one beside the unit) took the first's live pathname -- two
/// daemons on one registry and one set of VMs. Now the daemon holds an
/// exclusive `flock` for its whole life, taken before it starts anything,
/// and the socket is only removed when nothing answers on it.
public enum SocketOwnership {
    /// Take `lockPath` for the rest of this process's life: the descriptor
    /// returned is never to be closed. nil when another process holds it.
    // @port SocketOwnership.static claim(lockPath: String) h=666f891ac84a6eeb @3128e82b5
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
    // @port SocketOwnership.static isLive(_: String) h=9917867cf8af1119 @3128e82b5
    static func isLive(_ path: String) -> Bool {
        guard let fd = connect(path) else { return false }
        close(fd)
        return true
    }

    /// Clear `path` for a new listener: removes a socket nobody answers on
    /// (a previous run's), never a live one. False when one is live.
    // @port SocketOwnership.static clearStale(_: String) h=758093197bcc27df @3128e82b5
    static func clearStale(_ path: String) -> Bool {
        if isLive(path) { return false }
        unlink(path)
        return true
    }

    // partial: Glibc's socket type and connect; no SO_NOSIGPIPE (the daemon ignores SIGPIPE)
    // @port SocketOwnership.static connect(_: String) h=f6c0b6f9555ff20e @3128e82b5
    private static func connect(_ path: String) -> Int32? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { return nil }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { close(fd); return nil }
        return fd
    }

    /// Become this user's daemon, before anything is started or bound:
    /// false when another one already is (its lock, or -- a daemon from
    /// before the lock -- a live control socket). Held until the process ends.
    // @port-skip linux-only: the daemon's instance (macOS: Sources/AgentHost's SidecarInstance.claim, the Sidecar's)
    public static func claimDaemon(runtimeDir: String, controlSocket: String, inherited: Bool) throws -> Bool {
        // Its dir as the daemon makes it (refused when another user owns it).
        close(try SecureDir.runtime(runtimeDir, create: true))
        guard let fd = claim(lockPath: runtimeDir + "/daemon.lock") else { return false }
        // systemd made the socket and holds it: it answers for systemd, not a daemon.
        if !inherited, isLive(controlSocket) {
            close(fd)
            return false
        }
        daemonLockFD = fd
        return true
    }

    // @port-skip linux-only: see claimDaemon
    nonisolated(unsafe) private static var daemonLockFD: Int32 = -1
}
