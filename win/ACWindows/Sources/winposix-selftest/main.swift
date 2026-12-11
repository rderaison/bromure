// A quick check of the POSIX layer's file calls, outside the server.
import Foundation
import struct WinSDK.WSAPOLLFD
import func WinSDK.WSAPoll
import func WinSDK.ioctlsocket
import func WinSDK.WSAGetLastError
import var WinSDK.POLLRDNORM
import var WinSDK.POLLWRNORM
import var WinSDK.FIONBIO
import typealias WinSDK.u_long
import Glibc

let dir = NSTemporaryDirectory() + "winposix-\(getpid())"
_ = mkdir(dir, 0o700)
let p = dir + "/a.log"
let fd = open(p, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
print("open O_CREAT|O_APPEND:", fd, fd < 0 ? String(cString: strerror(errno)) : "ok")
if fd >= 0 { print("write:", "hello\n".withCString { write(fd, $0, 6) }); print("close:", close(fd)) }
let fd2 = open(p, O_RDONLY)
var buf = [UInt8](repeating: 0, count: 16)
print("reopen:", fd2, "read:", fd2 >= 0 ? read(fd2, &buf, 16) : -1)
var st = stat()
print("stat:", stat(p, &st), "size", st.st_size, "mode", String(st.st_mode, radix: 8))
print("rename:", rename(p, dir + "/b.log"), "unlink:", unlink(dir + "/b.log"), "rmdir:", rmdir(dir))
var fds: [Int32] = [0, 0]
print("socketpair:", socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds), fds)
print("send:", "ping".withCString { send(fds[0], $0, 4, 0) }, "recv:", recv(fds[1], &buf, 16, 0))
var pfd = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
print("poll (nothing pending):", poll(&pfd, 1, 50))


if CommandLine.arguments.count > 1 {
    let sock = CommandLine.arguments[1]
    var s2 = stat()
    print("stat sock:", stat(sock, &s2), String(cString: strerror(errno)), "mode", String(s2.st_mode, radix: 8))
    let c = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    var a = sockaddr_un()
    a.sun_family = UInt16(AF_UNIX)
    let b = Array(sock.utf8)
    withUnsafeMutableBytes(of: &a.sun_path) { p in for (i, x) in b.enumerated() { p[i] = x }; p[b.count] = 0 }
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    print("connect:", r, r != 0 ? String(cString: strerror(errno)) : "ok")
    var cred = ucred(); var len = socklen_t(MemoryLayout<ucred>.size)
    print("peercred:", getsockopt(c, SOL_SOCKET, SO_PEERCRED, &cred, &len), cred.pid, String(cString: strerror(errno)))
}

// Does libdispatch's read source work on a socket wrapped as a CRT descriptor?
if CommandLine.arguments.contains("--dispatch") {
    var p: [Int32] = [0, 0]
    _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &p)
    let crt = _open_osfhandle(Int(socketHandle(p[1])), 0)
    print("crt fd for socket:", crt)
    let q = DispatchQueue(label: "t")
    let src = DispatchSource.makeReadSource(fileDescriptor: crt, queue: q)
    let got = DispatchSemaphore(value: 0)
    src.setEventHandler {
        var b = [UInt8](repeating: 0, count: 64)
        let n = recv(p[1], &b, 64, 0)
        print("read source fired:", n, String(decoding: b.prefix(max(0, n)), as: UTF8.self))
        got.signal()
    }
    src.resume()
    _ = "hello".withCString { send(p[0], $0, 5, 0) }
    print("waited:", got.wait(timeout: .now() + 3) == .success ? "fired" : "TIMEOUT")
}

// The same with a duplicate of the socket's handle in the CRT slot.
if CommandLine.arguments.contains("--dispatch-dup") {
    var p: [Int32] = [0, 0]
    _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &p)
    let crt = crtFDForHandleDup(UInt64(socketHandle(p[1])))
    print("crt fd (dup handle):", crt)
    let q = DispatchQueue(label: "t")
    let src = DispatchSource.makeReadSource(fileDescriptor: crt, queue: q)
    let got = DispatchSemaphore(value: 0)
    src.setEventHandler {
        var b = [UInt8](repeating: 0, count: 64)
        let n = recv(p[1], &b, 64, 0)
        print("read source fired:", n)
        got.signal()
    }
    src.resume()
    _ = "hello".withCString { send(p[0], $0, 5, 0) }
    print("waited:", got.wait(timeout: .now() + 3) == .success ? "fired" : "TIMEOUT")
}

@_silgen_name("bromure_crt_fd_for_handle_dup") func crtFDForHandleDup(_ h: UInt64) -> Int32

// A read source on the layer's own socket descriptor (the SSH bridges' case).
if CommandLine.arguments.contains("--dispatch-fd") {
    var p: [Int32] = [0, 0]
    print("socketpair:", socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &p), p)
    let src = DispatchSource.makeReadSource(fileDescriptor: p[1], queue: DispatchQueue(label: "t"))
    let got = DispatchSemaphore(value: 0)
    src.setEventHandler {
        var b = [UInt8](repeating: 0, count: 64)
        print("read source fired:", read(p[1], &b, 64))
        got.signal()
    }
    src.resume()
    _ = "hello".withCString { write(p[0], $0, 5) }
    print("waited:", got.wait(timeout: .now() + 3) == .success ? "fired" : "TIMEOUT")
    src.cancel()
    print("close:", close(p[0]), close(p[1]), "close again (EBADF expected):", close(p[1]))
}

// A read source on a listening socket (MCPLineListener's accept source).
if CommandLine.arguments.contains("--dispatch-listen") {
    let path = NSTemporaryDirectory() + "wl-\(getpid()).sock"
    let l = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
    let pb = Array(path.utf8)
    withUnsafeMutableBytes(of: &a.sun_path) { b in for (i, c) in pb.enumerated() { b[i] = c }; b[pb.count] = 0 }
    let br = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(l, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    print("bind/listen:", br, listen(l, 8), "nonblock:", fcntl(l, F_SETFL, fcntl(l, F_GETFL) | O_NONBLOCK))
    let got = DispatchSemaphore(value: 0)
    let src = DispatchSource.makeReadSource(fileDescriptor: l, queue: DispatchQueue(label: "l"))
    src.setEventHandler { print("accept source fired: accept ->", accept(l, nil, nil)); got.signal() }
    src.resume()
    let c = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    let cr = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    print("connect:", cr)
    print("waited:", got.wait(timeout: .now() + 3) == .success ? "fired" : "TIMEOUT")
    src.cancel()
}

// POLLOUT on a stream socketpair after the buffer filled (TCPFlow's wait).
if CommandLine.arguments.contains("--pollout") {
    var p: [Int32] = [0, 0]
    _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &p)
    _ = fcntl(p[0], F_SETFL, fcntl(p[0], F_GETFL) | O_NONBLOCK)
    var chunk = [UInt8](repeating: 7, count: 4096)
    var filled = 0
    while true {
        let n = send(p[0], &chunk, chunk.count, 0)
        if n <= 0 { print("filled \(filled) B, then errno \(errno)"); break }
        filled += n
    }
    var pfd = pollfd(fd: p[0], events: Int16(POLLOUT), revents: 0)
    print("poll POLLOUT while full:", poll(&pfd, 1, 200), "revents", pfd.revents)
    // Drain on the other end, then poll again.
    var sink = [UInt8](repeating: 0, count: 65536)
    var drained = 0
    while drained < filled {
        let n = recv(p[1], &sink, sink.count, 0)
        if n <= 0 { break }
        drained += n
    }
    print("drained \(drained) B")
    pfd.revents = 0
    print("poll POLLOUT after drain:", poll(&pfd, 1, 2000), "revents", pfd.revents)
    print("send after drain:", send(p[0], &chunk, chunk.count, 0))
}

// WSAPoll on a full AF_UNIX stream socket, asking for read and write (NIO's
// registration): any POLLHUP / POLLERR while the peer is alive?
if CommandLine.arguments.contains("--pollhup") {
    var p: [Int32] = [0, 0]
    _ = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &p)
    let s = socketHandle(p[0])
    var mode: u_long = 1
    _ = ioctlsocket(s, FIONBIO, &mode)
    var chunk = [UInt8](repeating: 7, count: 4096)
    var filled = 0
    while Glibc.send(p[0], &chunk, 4096, 0) > 0 { filled += 4096 }
    print("filled \(filled), last error \(WSAGetLastError())")
    for events in [Int16(POLLRDNORM), Int16(POLLWRNORM), Int16(POLLRDNORM | POLLWRNORM)] {
        var pfd = WSAPOLLFD(fd: s, events: events, revents: 0)
        let r = WSAPoll(&pfd, 1, 300)
        print("events 0x\(String(events, radix: 16)) -> r \(r) revents 0x\(String(pfd.revents, radix: 16))")
    }
    // The peer drains a little, then again.
    var sink = [UInt8](repeating: 0, count: 8192)
    _ = Glibc.recv(p[1], &sink, 8192, 0)
    var pfd = WSAPOLLFD(fd: s, events: Int16(POLLRDNORM | POLLWRNORM), revents: 0)
    let r = WSAPoll(&pfd, 1, 300)
    print("after 8 KiB drained: r \(r) revents 0x\(String(pfd.revents, radix: 16))")
}
