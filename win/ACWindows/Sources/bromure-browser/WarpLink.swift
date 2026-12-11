import ACWindows
import Foundation
import Glibc

/// macOS's WarpBridge (port 5700): the guest's warp-agent dials the host
/// and reports Cloudflare WARP's state; the host switches it on and off
/// (newline-delimited JSON: {"type":"status"|"enable"|"disable"} out,
/// {"type":"status","state":...} and the commands' results back).
final class WarpLink: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var fd: Int32 = -1
    private let log: (String) -> Void
    /// connected, disconnected, connecting, not_installed, error.
    private(set) var state = "unknown"
    /// The state changed (on the link's thread).
    var onState: ((String) -> Void)?

    init(log: @escaping (String) -> Void) { self.log = log }

    func start(runDir: String) throws {
        let l = try GuestPortListener.listen(path: runDir + "/v.sock_5700")
        listenFD = l
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(l, nil, nil)
                if c < 0 { return }
                // The newest connection is the agent's (a reconnect replaces
                // the old one at once, while its reader still waits).
                lock.withLock {
                    if fd >= 0 { Glibc.shutdown(fd, Int32(SHUT_RDWR)) }
                    fd = c
                }
                send(["type": "status"])
                let r = Thread { [self] in
                    read(c)
                    lock.withLock { if fd == c { fd = -1 } }
                    Glibc.close(c)
                }
                r.name = "warp-link-read"
                r.start()
            }
        }
        t.name = "warp-link"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { if fd >= 0 { Glibc.shutdown(fd, Int32(SHUT_RDWR)) } }
    }

    /// WARP on or off (the guest's routing switches at once).
    func set(enabled: Bool) {
        log("warp: \(enabled ? "on" : "off") asked")
        update("connecting")
        send(["type": enabled ? "enable" : "disable"])
    }

    var connected: Bool { lock.withLock { state == "connected" } }

    private func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(10)
        lock.withLock {
            guard fd >= 0 else { return }
            data.withUnsafeBytes { p in _ = Glibc.write(fd, p.baseAddress!, p.count) }
        }
    }

    private func update(_ s: String) {
        let changed = lock.withLock { () -> Bool in defer { state = s }; return state != s }
        if changed { onState?(s) }
    }

    private func read(_ c: Int32) {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Glibc.read(c, &chunk, chunk.count)
            if n <= 0 { return }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > 64 << 10 { return }
            while let nl = buf.firstIndex(of: 10) {
                let line = buf[buf.startIndex..<nl]
                buf = Data(buf[(nl + 1)...])
                guard let msg = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let type = msg["type"] as? String else { continue }
                if type == "status", let s = msg["state"] as? String, s.count < 32 {
                    if s != state || s == "error" {
                        log("warp: " + s + ((msg["error"] as? String).map { " (" + String($0.prefix(300)) + ")" } ?? ""))
                    }
                    update(s)
                } else if type == "enable" || type == "disable" {
                    if msg["ok"] as? Bool == false { log("warp: \(type) failed: \(msg["error"] as? String ?? "?")") }
                    send(["type": "status"])
                }
            }
        }
    }
}
