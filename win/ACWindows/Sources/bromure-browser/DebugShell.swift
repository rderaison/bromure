import ACWindows
import Foundation
import Glibc

/// The host side of the image's shell-agent.py (vsock 5800; macOS: with
/// BROMURE_DEBUG_CLAUDE set): the guest keeps connections open to the host,
/// and each runs one command. Debugging only: the guest runs it only when
/// the config asks (debugShell), and the session only offers it then.
///
///   request:  [u32 BE length][{"cmd": "...", "timeout": 30}]
///   response: [u32 BE length][{"stdout": "...", "stderr": "...", "exit_code": 0}]
final class DebugShell: @unchecked Sendable {
    static var enabled: Bool { ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil }

    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var idle: [Int32] = []
    private let ready = DispatchSemaphore(value: 0)

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_5800")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                lock.withLock { idle.append(c) }
                ready.signal()
            }
        }
        t.name = "debug-shell"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { for c in idle { Glibc.close(c) }; idle = [] }
    }

    private func readExact(_ fd: Int32, _ n: Int) -> Data? {
        var out = Data(count: n)
        var got = 0
        let ok = out.withUnsafeMutableBytes { p -> Bool in
            while got < n {
                let r = Glibc.read(fd, p.baseAddress! + got, n - got)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? out : nil
    }

    /// Runs `cmd` in the guest (as root); its output, or nil.
    func run(_ cmd: String, timeout: Int = 30) -> String? {
        guard ready.wait(timeout: .now() + .seconds(60)) == .success,
              let fd = lock.withLock({ idle.isEmpty ? nil : idle.removeFirst() }) else { return nil }
        defer { Glibc.close(fd) }
        guard let body = try? JSONSerialization.data(withJSONObject: ["cmd": cmd, "timeout": timeout]) else { return nil }
        var frame = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        frame.append(body)
        let sent = frame.withUnsafeBytes { p -> Bool in
            var off = 0
            while off < p.count {
                let n = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        guard sent, let head = readExact(fd, 4) else { return nil }
        let len = head.reduce(0) { $0 << 8 | Int($1) }
        guard len < 64 << 20, let data = readExact(fd, len),
              let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (r["stdout"] as? String ?? "") + (r["stderr"] as? String ?? "") + "[exit \(r["exit_code"] ?? "?")]"
    }
}
