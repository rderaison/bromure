import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#endif
@testable import ACLinux

/// One daemon per user (Finding CWE-362, as macOS's Sidecar fix): the
/// instance lock is exclusive, and the control socket's path is only
/// cleared when nothing answers on it.
@Suite("Socket ownership")
struct SocketOwnershipLinuxTests {
    static func dir() throws -> String {
        let d = "/tmp/acl-sock-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return d
    }

    @Test func theLockIsHeldByOneOnly() throws {
        let d = try Self.dir(); defer { try? FileManager.default.removeItem(atPath: d) }
        let first = try #require(SocketOwnership.claim(lockPath: d + "/x.lock"))
        #expect(SocketOwnership.claim(lockPath: d + "/x.lock") == nil, "a second open of the lock is refused")
        close(first)
        let again = try #require(SocketOwnership.claim(lockPath: d + "/x.lock"), "free once the holder lets go")
        close(again)
    }

    @Test func aLiveSocketIsNeverCleared() async throws {
        let d = try Self.dir(); defer { try? FileManager.default.removeItem(atPath: d) }
        let path = d + "/control.sock"
        let server = try await ControlServer.start(path: path) { _ in ControlResponse(200, ["ok": true]) }
        #expect(SocketOwnership.isLive(path))
        #expect(!SocketOwnership.clearStale(path))
        #expect(FileManager.default.fileExists(atPath: path), "still there")
        await #expect(throws: MachineError.socketInUse(path)) {
            _ = try await ControlServer.start(path: path) { _ in ControlResponse(200, [:]) }
        }
        await server.close()
    }

    @Test func aStaleSocketIsCleared() throws {
        let d = try Self.dir(); defer { try? FileManager.default.removeItem(atPath: d) }
        let path = d + "/stale.sock"
        // A socket file nobody listens on (a previous run's).
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in Array(path.utf8).enumerated() { buf[i] = b }
        }
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        close(fd)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(!SocketOwnership.isLive(path))
        #expect(SocketOwnership.clearStale(path))
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
