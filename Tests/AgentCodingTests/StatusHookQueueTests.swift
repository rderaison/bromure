import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Regression (E2E 26.2/26.3): each tab reports through one status file,
/// collected by the host about every half second. A report written before
/// then replaced the last one unread: an agent's Notification right after a
/// `done` lost the done, and the task never left In Progress.
@Suite("A tab's turn end isn't overwritten before the host reads it", .serialized)
struct StatusHookQueueTests {
    struct Hook {
        let root: URL, hook: URL, status: URL, env: [String: String]

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent("hookq-\(UUID().uuidString)")
            let store = ProfileStore(rootDir: root)
            let seed = root.appendingPathComponent("seed")
            try store.writeHomeSeedFiles(for: Profile(name: "ws", tool: .claude, authMode: .token),
                                         into: seed, terminalDefaults: .fallback)
            let body = try String(contentsOf: seed.appendingPathComponent("files/.bromure/agent-status.sh"),
                                  encoding: .utf8)
            let outbox = root.appendingPathComponent("outbox")
            try fm.createDirectory(at: outbox.appendingPathComponent("agent"), withIntermediateDirectories: true)
            hook = root.appendingPathComponent("agent-status.sh")
            try body.replacingOccurrences(of: "/mnt/bromure-outbox", with: outbox.path)
                .replacingOccurrences(of: "/mnt/bromure-meta", with: root.appendingPathComponent("meta").path)
                .write(to: hook, atomically: true, encoding: .utf8)
            let bin = root.appendingPathComponent("bin")
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try "#!/bin/sh\necho 3\n".write(to: bin.appendingPathComponent("tmux"), atomically: true, encoding: .utf8)
            chmod(bin.appendingPathComponent("tmux").path, 0o755)
            status = outbox.appendingPathComponent("agent/agent-status-3.txt")
            env = ["HOME": root.appendingPathComponent("home").path, "TMUX_PANE": "%1",
                   "PATH": bin.path + ":/usr/bin:/bin"]
        }

        /// Runs the hook with `signal`; seconds it took.
        func run(_ signal: String) throws -> TimeInterval {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [hook.path, signal]
            p.environment = env
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            let t0 = Date()
            try p.run(); p.waitUntilExit()
            return Date().timeIntervalSince(t0)
        }
        func read() -> String? { try? String(contentsOf: status, encoding: .utf8) }
        func pending(_ s: String) throws { try s.write(to: status, atomically: true, encoding: .utf8) }
    }

    /// What the stand-in host collected (set on its queue, read after the
    /// semaphore: a class, as Swift 6 wants for a capture that's mutated).
    final class Seen: @unchecked Sendable { var value: String? }

    @Test("a done the host hasn't collected yet is delivered before the next report")
    func doneThenNotification() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("done\n")
        // The host collects it a moment later, as its poll does.
        let collected = DispatchSemaphore(value: 0)
        let seen = Seen()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) {
            seen.value = h.read(); try? FileManager.default.removeItem(at: h.status); collected.signal()
        }
        let took = try h.run("needsInput")
        collected.wait()
        #expect(seen.value?.hasPrefix("done") == true)
        #expect(h.read()?.hasPrefix("needsInput") == true)
        #expect(took >= 0.3)
    }

    @Test("a pending working is simply replaced, without waiting")
    func workingReplaced() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("working\n")
        let took = try h.run("done")
        #expect(h.read()?.hasPrefix("done") == true)
        #expect(took < 1)
    }

    @Test("a host that never collects holds a report at most ~1.5 s")
    func bounded() throws {
        let h = try Hook(); defer { try? FileManager.default.removeItem(at: h.root) }
        try h.pending("done\n")
        let took = try h.run("working")
        #expect(h.read()?.hasPrefix("working") == true)
        #expect(took >= 1.2 && took < 3)
    }
}
