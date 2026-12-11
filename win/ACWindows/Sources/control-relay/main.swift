// control-relay: the daemon's control socket on a loopback TCP port, for
// an SSH tunnel to reach it where the SSH server can't forward a Unix
// socket path (Win32-OpenSSH): `ssh -L /tmp/ctl.sock:127.0.0.1:<port> host`.
//
//   control-relay <control.sock> <port>
//
// Bound to 127.0.0.1 only: the control API is unauthenticated (owner-only
// by the socket's ACL), so it must never be reachable from the network.
// Anyone who can connect to 127.0.0.1 on this machine can use it while the
// relay runs: run it only for as long as a test session needs it.
// Each TCP connection gets its own connection to the socket; bytes are
// copied both ways until either side closes.
import Foundation

let args = CommandLine.arguments
guard args.count == 3, let port = UInt16(args[2]) else {
    FileHandle.standardError.write(Data("usage: control-relay <control.sock> <port>\n".utf8))
    exit(2)
}
let target = args[1]

let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
guard listener >= 0 else { fatalError("socket: \(String(cString: strerror(errno)))") }
var on: Int32 = 1
_ = setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
var addr = sockaddr_in()
addr.sin_family = sa_family_t(AF_INET)
addr.sin_port = htons(port)
addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK)
let bound = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
}
guard bound == 0, listen(listener, 64) == 0 else { fatalError("bind 127.0.0.1:\(port): \(String(cString: strerror(errno)))") }
let verbose = ProcessInfo.processInfo.environment["RELAY_DEBUG"] != nil
func log(_ m: String) { FileHandle.standardError.write(Data("control-relay: \(m)\n".utf8)) }
log("127.0.0.1:\(port) -> \(target)")

func dialTarget() -> Int32? {
    let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    guard fd >= 0 else { return nil }
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(target.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &a.sun_path) { p in
        for (i, b) in bytes.enumerated() { p[i] = b }
        p[bytes.count] = 0
    }
    let r = withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if r != 0 { close(fd); return nil }
    return fd
}

/// Copies `from` to `to` until end of stream, then half-closes `to`.
func pump(_ from: Int32, _ to: Int32) {
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let n = buf.withUnsafeMutableBytes { recv(from, $0.baseAddress, $0.count, 0) }
        if verbose { log("\(from) -> \(to): \(n)\(n < 0 ? " " + String(cString: strerror(errno)) : "")") }
        if n <= 0 { break }
        var off = 0
        while off < n {
            let w = buf.withUnsafeBytes { send(to, $0.baseAddress! + off, n - off, 0) }
            if verbose { log("  sent \(w) to \(to)\(w < 0 ? " " + String(cString: strerror(errno)) : "")") }
            if w <= 0 { return }
            off += w
        }
    }
    _ = shutdown(to, Int32(SHUT_WR))
}

while true {
    let client = accept(listener, nil, nil)
    if client < 0 { if verbose { log("accept: \(String(cString: strerror(errno)))") }; continue }
    if verbose { log("accepted \(client)") }
    guard let upstream = dialTarget() else {
        FileHandle.standardError.write(Data("control-relay: can't reach \(target)\n".utf8))
        close(client)
        continue
    }
    Thread.detachNewThread {
        let done = DispatchGroup()
        done.enter()
        Thread.detachNewThread { pump(client, upstream); done.leave() }
        pump(upstream, client)
        done.wait()
        close(client)
        close(upstream)
    }
}
