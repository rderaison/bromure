import Foundation
import Darwin
import Testing
@testable import bromure_ac

/// Finding CWE-362: "Concurrent Sidecar launches can replace each other's
/// control socket". The embedded and the standalone Sidecar each checked
/// that the shared control socket didn't answer, then started -- unlinking
/// the socket before binding. Launched together, both passed the check and
/// the second took the first's live pathname. Now one holds a lifetime lock
/// taken before it looks, and only a socket nobody answers on is removed.
@Suite("Sidecar: one instance per Mac owns the shared sockets", .serialized)
struct SocketOwnershipTests {
    private func tempDir() throws -> URL {
        // /tmp, short: a Unix socket path has 104 bytes.
        let d = testTemp.appendingPathComponent("so-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// A listener on `path`, as a running Sidecar has.
    private func listen(_ path: String) -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in Array(path.utf8).enumerated() { buf[i] = b }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        Darwin.listen(fd, 4)
        return fd
    }

    @Test("launches at the same moment: exactly one becomes the instance")
    func concurrentClaims() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("instance.lock").path
        let fds = await withTaskGroup(of: Int32?.self) { g in
            for _ in 0..<16 { g.addTask { SocketOwnership.claim(lockPath: lock) } }
            var all: [Int32?] = []
            for await r in g { all.append(r) }
            return all
        }
        let won = fds.compactMap { $0 }
        #expect(won.count == 1)
        // Held until the winner ends; then the next launch gets it.
        #expect(SocketOwnership.claim(lockPath: lock) == nil)
        won.forEach { close($0) }
        let next = try #require(SocketOwnership.claim(lockPath: lock))
        close(next)
    }

    @Test("held by another process, until that process ends (crash included)",
          .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/lockf")))
    func otherProcess() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let lock = dir.appendingPathComponent("instance.lock").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        p.arguments = ["-k", lock, "/bin/sleep", "30"]
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        var held = false
        for _ in 0..<50 {
            if let fd = SocketOwnership.claim(lockPath: lock) { close(fd); usleep(50_000) } else { held = true; break }
        }
        #expect(held, "the other process's lock wasn't seen")
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        let fd = try #require(SocketOwnership.claim(lockPath: lock), "a dead holder still blocked the next launch")
        close(fd)
    }

    @Test("a live socket is never removed; a previous run's is")
    func clearStale() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("control.sock").path
        let live = listen(path)
        #expect(!SocketOwnership.clearStale(path))
        #expect(SocketOwnership.isLive(path), "the live listener lost its pathname")
        close(live)                                  // the previous run ended; its file stays
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(SocketOwnership.clearStale(path))
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(SocketOwnership.clearStale(path))   // nothing there at all
    }

    @Test("both Sidecars claim before starting, and neither unlinks a socket blindly")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        func src(_ p: String) throws -> String {
            try String(contentsOf: top.appendingPathComponent("Sources/AgentHost/" + p), encoding: .utf8)
        }
        for f in ["EmbeddedHost.swift", "AgentHostApp.swift"] {
            let s = try src(f)
            let claim = try #require(s.range(of: "SidecarInstance.claim()"), "\(f) doesn't claim the instance")
            let start = try #require(s.range(of: "ControlServer.shared.start()"))
            #expect(claim.lowerBound < start.lowerBound, "\(f) starts before it claims")
        }
        for f in ["ControlServer.swift", "DelegationHub.swift"] {
            let s = try src(f)
            #expect(s.contains("SocketOwnership.clearStale(path)"), "\(f)")
            #expect(!s.contains("unlink(path)"), "\(f) unlinks its socket without looking")
        }
        #expect(FileManager.default.fileExists(atPath: top.appendingPathComponent("Sources/AgentHost/Shared/SocketOwnership.swift").path))
    }
}
