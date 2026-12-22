import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux

// POST /vms/{id}/exec's guest half (Daemon.exec(_:on:name:_:)): the body's
// `priority` decides who gets the guest's next free connection, so the
// Files pane isn't kept waiting behind chats read in the background.

extension GuestShellTests {
    /// A fake agentd on `fd`: reads one request, notes its command, answers
    /// with that command as stdout.
    static func echo(_ fd: Int32, into seen: NIOLockedValueBox<[String]>) {
        Thread {
            defer { close(fd) }
            func readAll(_ n: Int) -> [UInt8]? {
                var buf = [UInt8](repeating: 0, count: n), got = 0
                while got < n {
                    let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
                    if r <= 0 { return nil }
                    got += r
                }
                return buf
            }
            guard let hdr = readAll(4) else { return }
            let n = Int(hdr[0]) << 24 | Int(hdr[1]) << 16 | Int(hdr[2]) << 8 | Int(hdr[3])
            guard let body = readAll(n),
                  let req = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
                  let cmd = req["cmd"] as? String else { return }
            seen.withLockedValue { $0.append(cmd) }
            let json = Array((try! JSONSerialization.data(withJSONObject: ["stdout": cmd, "stderr": "", "exit_code": 0])))
            let h: [UInt8] = [UInt8(json.count >> 24 & 0xFF), UInt8(json.count >> 16 & 0xFF),
                              UInt8(json.count >> 8 & 0xFF), UInt8(json.count & 0xFF)]
            _ = (h + json).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        }.start()
    }

    @Test("exec's priority: 2 gets the next free connection before 0 and an unset one that asked earlier")
    func execPriorityFromTheBody() async throws {
        let (stream, sink) = AsyncStream<VsockConnection>.makeStream()
        let shell = await GuestShell(cid: 42, connections: stream)
        let seen = NIOLockedValueBox<[String]>([])
        func ask(_ command: String, _ body: JSONValue) -> Task<ControlResponse, Never> {
            Task { await Daemon.exec(command, on: shell, name: "ws", body) }
        }
        // Every connection is in use: a background read asks first, then one
        // that says nothing (normal), then the Files pane (2).
        let background = ask("background", ["command": "background", "priority": 0])
        try await Task.sleep(for: .milliseconds(50))
        let unset = ask("unset", ["command": "unset"])
        try await Task.sleep(for: .milliseconds(50))
        let pane = ask("pane", ["command": "pane", "priority": 2, "timeout": 30])
        try await Task.sleep(for: .milliseconds(50))
        // One connection comes free at a time.
        for k in 1...3 {
            let (c, far) = try await pair()
            Self.echo(far, into: seen)
            sink.yield(c)
            for _ in 0..<200 where seen.withLockedValue({ $0.count }) < k {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let answers = [await pane.value, await unset.value, await background.value]
        #expect(seen.withLockedValue { $0 } == ["pane", "unset", "background"],
                "the highest priority first, then who asked first")
        #expect(answers.map(\.status) == [200, 200, 200])
        #expect(answers.map { $0.body["stdout"]?.stringValue } == ["pane", "unset", "background"])
        await shell.stop()
    }

    @Test("exec's priority is read as macOS reads it: a raw value, else normal")
    func execPriorityValues() {
        #expect(Daemon.execPriority(["priority": 0]) == .background)
        #expect(Daemon.execPriority(["priority": 1]) == .normal)
        #expect(Daemon.execPriority(["priority": 2]) == .user)
        #expect(Daemon.execPriority([:]) == .normal)
        #expect(Daemon.execPriority(["priority": 7]) == .normal, "out of range isn't the top")
        #expect(Daemon.execPriority(["priority": -1]) == .normal)
        #expect(Daemon.execPriority(["priority": .number(1.5)]) == .normal)
        #expect(Daemon.execPriority(["priority": "2"]) == .normal)
    }
}
