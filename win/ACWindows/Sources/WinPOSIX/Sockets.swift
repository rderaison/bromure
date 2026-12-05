// Sockets as descriptors, over Winsock (see Core.swift).
import WinSDK
import CRT
import CWinPlatform
import Dispatch

// MARK: Creating, binding, connecting

public func socket(_ domain: Int32, _ type: Int32, _ proto: Int32) -> Int32 {
    ensureWinsock()
    let nonBlocking = type & sockNonBlock != 0
    let baseType = type & ~(sockNonBlock | sockCloexec)
    if domain == AF_VSOCK || domain == AF_PACKET || domain == AF_NETLINK { return fail(EAFNOSUPPORT) }
    // Overlapped (what Winsock's own socket() makes): Windows serializes
    // the I/O of a non-overlapped handle, so a thread blocked in recv would
    // block another's send on the same socket, and every full-duplex use
    // (relays, the uplink's reader beside NIO's writer) would deadlock.
    // recv/send without an OVERLAPPED still block as on Linux.
    // Not inheritable: Linux's SOCK_CLOEXEC is what the shared code asks
    // for everywhere, and Windows children get only the handles they're given.
    let s = WSASocketW(domain, baseType, proto, nil, 0, DWORD(WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT))
    guard s != INVALID_SOCKET else {
        setErrnoFromWSA()
        return -1
    }
    let fd = register(s, family: domain, type: baseType)
    guard fd >= 0 else { closesocket(s); return -1 }
    if nonBlocking { _ = setNonBlocking(fd, true) }
    return fd
}

@discardableResult
func setNonBlocking(_ fd: Int32, _ on: Bool) -> Int32 {
    var mode: u_long = on ? 1 : 0
    guard ioctlsocket(socketHandle(fd), FIONBIO, &mode) == 0 else {
        setErrnoFromWSA()
        return -1
    }
    sockets.update(fd) { $0.nonBlocking = on }
    return 0
}

public func bind(_ fd: Int32, _ addr: UnsafePointer<sockaddr>!, _ len: socklen_t) -> Int32 {
    guard WinSDK.bind(socketHandle(fd), addr, Int32(clamping: len)) == 0 else { setErrnoFromWSA(); return -1 }
    return 0
}

public func listen(_ fd: Int32, _ backlog: Int32) -> Int32 {
    let s = socketHandle(fd)
    guard WinSDK.listen(s, backlog) == 0 else { setErrnoFromWSA(); return -1 }
    ListenWatch.start(fd, socket: s)
    return 0
}

/// A listening socket's readability, for libdispatch. Linux code learns of
/// incoming connections from a read source on the listener (epoll reports
/// one as readable); libdispatch on Windows never fires a read source on a
/// listening socket (its WSAEventSelect asks for FD_READ, not FD_ACCEPT). So
/// a listener's descriptor is re-pointed at the read end of a pipe, which
/// libdispatch does watch: a thread here puts one byte in it while a
/// connection waits (WSAPoll), and `accept` takes it out; the thread puts it
/// back if more are waiting. Everything else (accept itself, poll,
/// getsockname, close) uses the SOCKET, which the registry still holds.
final class ListenWatch: @unchecked Sendable {
    private static var lock = SRWLOCK()
    private static var watches: [Int32: ListenWatch] = [:]
    private static let ready: Void = InitializeSRWLock(&lock)

    /// BROMURE_DEBUG_LISTEN: each watch's start, token and exit, on stderr.
    private static let tracing: Bool = getenv("BROMURE_DEBUG_LISTEN") != nil
    private static func trace(_ s: String) {
        guard tracing else { return }
        fputs("[listen-watch] \(s)\n", stderr)
    }

    private let fd: Int32
    private let socket: SOCKET
    private let readEnd: HANDLE
    private let writeEnd: HANDLE
    private let drained: HANDLE
    private var tokenLock = SRWLOCK()
    private var token = false

    private init(fd: Int32, socket: SOCKET, readEnd: HANDLE, writeEnd: HANDLE, drained: HANDLE) {
        self.fd = fd
        self.socket = socket
        self.readEnd = readEnd
        self.writeEnd = writeEnd
        self.drained = drained
        InitializeSRWLock(&tokenLock)
    }

    static func start(_ fd: Int32, socket s: SOCKET) {
        _ = ready
        // A watch on this descriptor for ANOTHER socket is stale: that one
        // was closed past closeSocket (a raw CRT close frees the slot at
        // once) and the number reused. Its thread ends on its own (its
        // socket is no longer the descriptor's); this one takes its place.
        AcquireSRWLockExclusive(&lock)
        let watched = watches[fd].map { $0.socket == s } ?? false
        ReleaseSRWLockExclusive(&lock)
        trace("start fd=\(fd) socket=\(s) already=\(watched)")
        guard !watched else { return }
        var r: HANDLE? = nil, w: HANDLE? = nil
        guard CreatePipe(&r, &w, nil, 0), let r, let w else { return }
        guard let event = CreateEventW(nil, false, false, nil) else { CloseHandle(r); CloseHandle(w); return }
        // The descriptor's slot now holds the pipe's read end (its old handle,
        // the SOCKET's duplicate, goes; the registry keeps the SOCKET).
        let pfd = _open_osfhandle(Int(bitPattern: r), 0x8000 /* _O_BINARY */)
        guard pfd >= 0 else { CloseHandle(r); CloseHandle(w); CloseHandle(event); return }
        guard _dup2(pfd, fd) == 0 else { _ = _close(pfd); CloseHandle(w); CloseHandle(event); return }
        _ = _close(pfd)
        let readEnd = HANDLE(bitPattern: _get_osfhandle(fd))!
        let watch = ListenWatch(fd: fd, socket: s, readEnd: readEnd, writeEnd: w, drained: event)
        AcquireSRWLockExclusive(&lock)
        watches[fd] = watch
        ReleaseSRWLockExclusive(&lock)
        DispatchQueue(label: "winposix.listen-watch").async { watch.run() }
    }

    /// After an accept on `fd`: its byte taken out, if it had one.
    static func accepted(_ fd: Int32) {
        AcquireSRWLockShared(&lock)
        let watch = watches[fd]
        ReleaseSRWLockShared(&lock)
        watch?.drain()
    }

    private func drain() {
        Self.trace("drain fd=\(fd) token=\(token)")
        AcquireSRWLockExclusive(&tokenLock)
        if token {
            var b: UInt8 = 0, got: DWORD = 0
            _ = ReadFile(readEnd, &b, 1, &got, nil)
            token = false
        }
        ReleaseSRWLockExclusive(&tokenLock)
        SetEvent(drained)
    }

    private func run() {
        defer {
            Self.trace("exit fd=\(fd)")
            AcquireSRWLockExclusive(&Self.lock)
            if Self.watches[fd] === self { Self.watches[fd] = nil }
            ReleaseSRWLockExclusive(&Self.lock)
            CloseHandle(writeEnd)
            CloseHandle(drained)
        }
        while sockets.entry(fd)?.socket == socket {
            AcquireSRWLockShared(&tokenLock)
            let holding = token
            ReleaseSRWLockShared(&tokenLock)
            if holding {
                // Until accept takes it (or the listener closes).
                WaitForSingleObject(drained, 200)
                continue
            }
            var p = WSAPOLLFD(fd: socket, events: Int16(WinSDK.POLLRDNORM), revents: 0)
            let r = WSAPoll(&p, 1, 200)
            if r < 0 || p.revents & Int16(WinSDK.POLLNVAL | WinSDK.POLLERR) != 0 { return }
            guard r > 0, p.revents & Int16(WinSDK.POLLRDNORM) != 0 else { continue }
            AcquireSRWLockExclusive(&tokenLock)
            if !token {
                var b: UInt8 = 1, put: DWORD = 0
                token = WriteFile(writeEnd, &b, 1, &put, nil) && put == 1
                Self.trace("token fd=\(fd) put=\(token)")
            }
            ReleaseSRWLockExclusive(&tokenLock)
        }
    }
}

public func accept(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>!, _ len: UnsafeMutablePointer<socklen_t>!) -> Int32 {
    accept4(fd, addr, len, 0)
}

public func accept4(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>!, _ len: UnsafeMutablePointer<socklen_t>!,
                    _ flags: Int32) -> Int32 {
    let s = withWinsockLength(len) { WinSDK.accept(socketHandle(fd), addr, $0) }
    ListenWatch.accepted(fd)
    guard s != INVALID_SOCKET else { setErrnoFromWSA(); return -1 }
    let parent = sockets.entry(fd)
    let child = register(s, family: parent?.family ?? 0, type: parent?.type ?? sockStream)
    guard child >= 0 else { closesocket(s); return -1 }
    // An accepted socket inherits the listener's non-blocking mode on
    // Windows; Linux's doesn't unless asked.
    _ = setNonBlocking(child, flags & sockNonBlock != 0)
    return child
}

public func connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>!, _ len: socklen_t) -> Int32 {
    guard WinSDK.connect(socketHandle(fd), addr, Int32(clamping: len)) == 0 else {
        let w = WSAGetLastError()
        // A non-blocking connect under way is EINPROGRESS on Linux.
        errno = w == WSAEWOULDBLOCK ? EINPROGRESS : errnoFromWSA(w)
        return -1
    }
    return 0
}

public func shutdown(_ fd: Int32, _ how: Int32) -> Int32 {
    guard WinSDK.shutdown(socketHandle(fd), how) == 0 else { setErrnoFromWSA(); return -1 }
    return 0
}

public func getsockname(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>!, _ len: UnsafeMutablePointer<socklen_t>!) -> Int32 {
    guard withWinsockLength(len, { WinSDK.getsockname(socketHandle(fd), addr, $0) }) == 0 else { setErrnoFromWSA(); return -1 }
    return 0
}

public func getpeername(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>!, _ len: UnsafeMutablePointer<socklen_t>!) -> Int32 {
    guard withWinsockLength(len, { WinSDK.getpeername(socketHandle(fd), addr, $0) }) == 0 else { setErrnoFromWSA(); return -1 }
    return 0
}

/// Linux's close on a socket, with libdispatch in mind. POSIX code cancels a
/// dispatch source and closes its descriptor right away; on Linux epoll
/// tolerates that, but libdispatch on Windows still has the handle under
/// WSAEventSelect until the cancel is processed, and a handle closed under it
/// traps (WSAENOTSOCK). So the original SOCKET is closed now, while the
/// descriptor's duplicate handle and its CRT slot are released a second
/// later, once any source on it is gone (the slot isn't reused meanwhile).
/// The connection ends when its last handle does: here, a second after the
/// close. Never a shutdown, which would end it for every holder: a socket
/// handed to a child (the uplink's stdin) outlives this descriptor, as on
/// Linux, where close only drops one reference.
func closeSocket(_ fd: Int32) -> Int32 {
    guard let e = sockets.take(fd) else { return fail(EBADF) }
    let r = closesocket(e.socket)
    let err = r == 0 ? 0 : errnoFromWSA(WSAGetLastError())
    deferredRelease(fd)
    return r == 0 ? 0 : fail(err)
}

private let releaseQueue = DispatchQueue(label: "winposix.socket-release")

private func deferredRelease(_ fd: Int32) {
    releaseQueue.asyncAfter(deadline: .now() + 1) { _ = _close(fd) }
}

// MARK: Data

/// For MSG_DONTWAIT: whether `fd` is ready now (no wait), EAGAIN if not.
private func readyNow(_ fd: Int32, write: Bool) -> Bool {
    var p = WSAPOLLFD(fd: socketHandle(fd), events: Int16(write ? WinSDK.POLLWRNORM : WinSDK.POLLRDNORM), revents: 0)
    return WSAPoll(&p, 1, 0) > 0
}

public func send(_ fd: Int32, _ buf: UnsafeRawPointer!, _ n: Int, _ flags: Int32) -> Int {
    if flags & MSG_DONTWAIT != 0, sockets.entry(fd)?.nonBlocking == false, !readyNow(fd, write: true) {
        return fail(EAGAIN)
    }
    let wsFlags = flags & ~(MSG_DONTWAIT | MSG_NOSIGNAL)
    let r = WinSDK.send(socketHandle(fd), buf?.assumingMemoryBound(to: CChar.self), Int32(clamping: n), wsFlags)
    guard r != SOCKET_ERROR else {
        let w = WSAGetLastError()
        errno = (w == WSAECONNRESET || w == WSAESHUTDOWN || w == WSAECONNABORTED) ? EPIPE : errnoFromWSA(w)
        return -1
    }
    return Int(r)
}

public func recv(_ fd: Int32, _ buf: UnsafeMutableRawPointer!, _ n: Int, _ flags: Int32) -> Int {
    if flags & MSG_DONTWAIT != 0, sockets.entry(fd)?.nonBlocking == false, !readyNow(fd, write: false) {
        return fail(EAGAIN)
    }
    let wsFlags = flags & ~(MSG_DONTWAIT | MSG_CMSG_CLOEXEC | MSG_TRUNC)
    let r = WinSDK.recv(socketHandle(fd), buf?.assumingMemoryBound(to: CChar.self), Int32(clamping: n), wsFlags)
    guard r != SOCKET_ERROR else {
        let w = WSAGetLastError()
        // A datagram larger than the buffer: Linux returns the truncated
        // datagram; Winsock fills the buffer and fails with WSAEMSGSIZE.
        if w == WSAEMSGSIZE { return n }
        errno = errnoFromWSA(w)
        return -1
    }
    return Int(r)
}

public func sendto(_ fd: Int32, _ buf: UnsafeRawPointer!, _ n: Int, _ flags: Int32,
                   _ addr: UnsafePointer<sockaddr>!, _ len: socklen_t) -> Int {
    let r = WinSDK.sendto(socketHandle(fd), buf?.assumingMemoryBound(to: CChar.self), Int32(clamping: n),
                          flags & ~(MSG_DONTWAIT | MSG_NOSIGNAL), addr, Int32(clamping: len))
    guard r != SOCKET_ERROR else { setErrnoFromWSA(); return -1 }
    return Int(r)
}

public func recvfrom(_ fd: Int32, _ buf: UnsafeMutableRawPointer!, _ n: Int, _ flags: Int32,
                     _ addr: UnsafeMutablePointer<sockaddr>!, _ len: UnsafeMutablePointer<socklen_t>!) -> Int {
    if flags & MSG_DONTWAIT != 0, sockets.entry(fd)?.nonBlocking == false, !readyNow(fd, write: false) {
        return fail(EAGAIN)
    }
    let r = withWinsockLength(len) {
        WinSDK.recvfrom(socketHandle(fd), buf?.assumingMemoryBound(to: CChar.self), Int32(clamping: n),
                        flags & ~(MSG_DONTWAIT | MSG_TRUNC), addr, $0)
    }
    guard r != SOCKET_ERROR else {
        if WSAGetLastError() == WSAEMSGSIZE { return n }
        setErrnoFromWSA()
        return -1
    }
    return Int(r)
}

// MARK: Options

public func setsockopt(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: UnsafeRawPointer!, _ len: socklen_t) -> Int32 {
    let s = socketHandle(fd)
    if level == SOL_SOCKET && (name == SO_NOSIGPIPE || name == SO_REUSEPORT || name == SO_BINDTODEVICE) { return 0 }
    if level == IPPROTO_TCP && name == TCP_RXT_CONNDROPTIME { return 0 }
    if level == SOL_SOCKET && (name == SO_RCVTIMEO || name == SO_SNDTIMEO), let value, len >= MemoryLayout<timeval>.size {
        // Linux: a timeval; Winsock: a DWORD of milliseconds.
        let tv = value.loadUnaligned(as: timeval.self)
        var ms = DWORD(clamping: tv.tv_sec * 1000 + tv.tv_usec / 1000)
        if ms == 0 && (tv.tv_sec != 0 || tv.tv_usec != 0) { ms = 1 }
        guard WinSDK.setsockopt(s, level, name, withUnsafeBytes(of: &ms) { $0.baseAddress!.assumingMemoryBound(to: CChar.self) },
                                Int32(MemoryLayout<DWORD>.size)) == 0 else { setErrnoFromWSA(); return -1 }
        sockets.update(fd) { if name == SO_RCVTIMEO { $0.rcvTimeout = tv } else { $0.sndTimeout = tv } }
        return 0
    }
    if level == IPPROTO_TCP && name == TCP_USER_TIMEOUT, let value {
        // Linux: milliseconds until unacknowledged data drops the
        // connection; Windows' TCP_MAXRT is in seconds.
        var secs = DWORD(max(1, (Int(value.load(as: UInt32.self)) + 999) / 1000))
        guard WinSDK.setsockopt(s, Int32(IPPROTO_TCP), 5 /* TCP_MAXRT */,
                                withUnsafeBytes(of: &secs) { $0.baseAddress!.assumingMemoryBound(to: CChar.self) },
                                Int32(MemoryLayout<DWORD>.size)) == 0 else { setErrnoFromWSA(); return -1 }
        return 0
    }
    guard WinSDK.setsockopt(s, level, name, value?.assumingMemoryBound(to: CChar.self), Int32(clamping: len)) == 0 else {
        setErrnoFromWSA()
        return -1
    }
    return 0
}

/// Linux's SO_PEERCRED answer.
public struct ucred {
    public var pid: pid_t = 0
    public var uid: uid_t = 0
    public var gid: gid_t = 0
    public init() {}
}

public func getsockopt(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: UnsafeMutableRawPointer!,
                       _ len: UnsafeMutablePointer<socklen_t>!) -> Int32 {
    let s = socketHandle(fd)
    if level == SOL_SOCKET && name == SO_PEERCRED, let value, let len {
        // The peer's pid (AF_UNIX); the same user, as only the current user
        // can reach the daemon's sockets (their directory's ACL).
        var pid: ULONG = 0
        var got: DWORD = 0
        let SIO_AF_UNIX_GETPEERPID: DWORD = 0x5800_0100
        guard WSAIoctl(s, SIO_AF_UNIX_GETPEERPID, nil, 0, &pid, DWORD(MemoryLayout<ULONG>.size), &got, nil, nil) == 0 else {
            setErrnoFromWSA()
            return -1
        }
        var cred = ucred()
        cred.pid = pid_t(bitPattern: pid)
        cred.uid = getuid()
        cred.gid = getgid()
        value.storeBytes(of: cred, as: ucred.self)
        len.pointee = socklen_t(MemoryLayout<ucred>.size)
        return 0
    }
    if level == SOL_SOCKET && (name == SO_RCVTIMEO || name == SO_SNDTIMEO), let value, let len {
        let e = sockets.entry(fd)
        value.storeBytes(of: name == SO_RCVTIMEO ? (e?.rcvTimeout ?? timeval()) : (e?.sndTimeout ?? timeval()), as: timeval.self)
        len.pointee = socklen_t(MemoryLayout<timeval>.size)
        return 0
    }
    guard withWinsockLength(len, { WinSDK.getsockopt(s, level, name, value?.assumingMemoryBound(to: CChar.self), $0) }) == 0 else {
        setErrnoFromWSA()
        return -1
    }
    if level == SOL_SOCKET && name == SO_ERROR, let value {
        // Winsock reports a WSA code; Linux an errno.
        let w = value.load(as: Int32.self)
        if w != 0 { value.storeBytes(of: errnoFromWSA(w), as: Int32.self) }
    }
    return 0
}

// MARK: socketpair

/// Linux's socketpair (Windows has none). A stream pair is two AF_UNIX
/// stream sockets connected through a temporary listener. A datagram pair
/// (the VMs' network ports: one Ethernet frame per datagram) can't be
/// AF_UNIX, which is stream-only on Windows: it's two UDP sockets on
/// loopback, each connected to the other, so each send is one datagram and
/// each socket takes datagrams from its peer only. Datagrams are limited to
/// UDP's 65507 bytes (a frame of a 65,000-byte MTU fits).
public func socketpair(_ domain: Int32, _ type: Int32, _ proto: Int32, _ fds: UnsafeMutablePointer<Int32>!) -> Int32 {
    ensureWinsock()
    let base = type & ~(sockNonBlock | sockCloexec)
    guard domain == AF_UNIX else { return fail(EAFNOSUPPORT) }
    if base == 2 /* SOCK_DGRAM */ { return datagramPair(type, fds) }
    guard base == sockStream else { return fail(EOPNOTSUPP) }
    var path = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 1)
    var tmp = [WCHAR](repeating: 0, count: Int(MAX_PATH) + 1)
    GetTempPathW(DWORD(MAX_PATH), &tmp)
    GetTempFileNameW(tmp, Array("bsp".utf16) + [0], 0, &path)
    let p = String(decoding: path.prefix { $0 != 0 }, as: UTF16.self)
    DeleteFileW(path)
    var addr = sockaddr_un()
    addr.sun_family = ADDRESS_FAMILY(AF_UNIX)
    let bytes = Array(p.utf8)
    guard bytes.count < Int(BROMURE_UNIX_PATH_MAX) else { return fail(ENAMETOOLONG) }
    withUnsafeMutableBytes(of: &addr.sun_path) { b in
        b.copyBytes(from: bytes)
        b[bytes.count] = 0
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let l = WinPOSIX.socket(AF_UNIX, sockStream, 0)
    guard l >= 0 else { return -1 }
    defer { _ = closeSocket(l); DeleteFileW(path) }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
            bind(l, a, len) == 0 && listen(l, 1) == 0
        }
    }
    guard ok else { return -1 }
    let a = WinPOSIX.socket(AF_UNIX, sockStream, 0)
    guard a >= 0 else { return -1 }
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(a, $0, len) == 0 }
    }
    guard connected else { _ = closeSocket(a); return -1 }
    let b = accept(l, nil, nil)
    guard b >= 0 else { _ = closeSocket(a); return -1 }
    if type & sockNonBlock != 0 {
        setNonBlocking(a, true)
        setNonBlocking(b, true)
    }
    fds[0] = a
    fds[1] = b
    return 0
}

// MARK: poll

/// Linux's poll. Sockets go to WSAPoll. Other descriptors: a pipe is
/// readable when PeekNamedPipe sees data or its writer is gone; a file or
/// the console is always ready. With non-sockets in the set, it polls in
/// short steps until something is ready or the timeout passes.
public func poll(_ fds: UnsafeMutablePointer<pollfd>!, _ n: nfds_t, _ timeout: Int32) -> Int32 {
    ensureWinsock()
    let count = Int(n)
    if count == 0 {
        if timeout > 0 { Sleep(DWORD(timeout)) } else if timeout < 0 { Sleep(INFINITE) }
        return 0
    }
    let allSockets = (0..<count).allSatisfy { fds[$0].fd < 0 || isSocketDescriptor(fds[$0].fd) }
    if allSockets { return pollSockets(fds, count, timeout) }
    let deadline = timeout < 0 ? UInt64.max : GetTickCount64() + UInt64(timeout)
    while true {
        var ready: Int32 = 0
        var socketIndexes: [Int] = []
        for i in 0..<count {
            fds[i].revents = 0
            let fd = fds[i].fd
            if fd < 0 { continue }
            if isSocketDescriptor(fd) { socketIndexes.append(i); continue }
            fds[i].revents = pollOther(fd, fds[i].events)
            if fds[i].revents != 0 { ready += 1 }
        }
        if !socketIndexes.isEmpty {
            var sub = socketIndexes.map { fds[$0] }
            let r = sub.withUnsafeMutableBufferPointer { pollSockets($0.baseAddress!, $0.count, 0) }
            if r < 0 { return -1 }
            for (k, i) in socketIndexes.enumerated() {
                fds[i].revents = sub[k].revents
                if sub[k].revents != 0 { ready += 1 }
            }
        }
        if ready > 0 || timeout == 0 { return ready }
        if GetTickCount64() >= deadline { return 0 }
        Sleep(5)
    }
}

private func pollSockets(_ fds: UnsafeMutablePointer<pollfd>, _ count: Int, _ timeout: Int32) -> Int32 {
    var wsa = [WSAPOLLFD]()
    wsa.reserveCapacity(count)
    for i in 0..<count {
        let f = fds[i]
        var ev: Int16 = 0
        if f.events & (Int16(POLLIN) | Int16(POLLRDNORM) | Int16(POLLPRI)) != 0 { ev |= Int16(WinSDK.POLLRDNORM) }
        if f.events & (Int16(POLLOUT) | Int16(POLLWRNORM)) != 0 { ev |= Int16(WinSDK.POLLWRNORM) }
        // A negative descriptor is skipped (Linux); WSAPoll would fail on it.
        wsa.append(WSAPOLLFD(fd: f.fd < 0 ? INVALID_SOCKET : socketHandle(f.fd), events: ev, revents: 0))
    }
    // WSAPoll rejects INVALID_SOCKET entries: poll the valid ones only.
    let valid = (0..<count).filter { fds[$0].fd >= 0 }
    var sub = valid.map { wsa[$0] }
    let r: Int32
    if sub.isEmpty {
        if timeout > 0 { Sleep(DWORD(timeout)) }
        r = 0
    } else {
        r = sub.withUnsafeMutableBufferPointer { WSAPoll($0.baseAddress, ULONG($0.count), timeout) }
    }
    guard r >= 0 else { setErrnoFromWSA(); return -1 }
    for i in 0..<count { fds[i].revents = 0 }
    var ready: Int32 = 0
    for (k, i) in valid.enumerated() {
        let rv = Int32(sub[k].revents)
        var out: Int16 = 0
        if rv & Int32(WinSDK.POLLRDNORM | WinSDK.POLLRDBAND) != 0 { out |= fds[i].events & (Int16(POLLIN) | Int16(POLLRDNORM) | Int16(POLLPRI)) }
        if rv & Int32(WinSDK.POLLWRNORM) != 0 { out |= fds[i].events & (Int16(POLLOUT) | Int16(POLLWRNORM)) }
        if rv & Int32(WinSDK.POLLERR) != 0 { out |= Int16(POLLERR) }
        if rv & Int32(WinSDK.POLLHUP) != 0 {
            out |= Int16(POLLHUP)
            if fds[i].events & Int16(POLLRDHUP) != 0 { out |= Int16(POLLRDHUP) }
        }
        if rv & Int32(WinSDK.POLLNVAL) != 0 { out |= Int16(POLLNVAL) }
        fds[i].revents = out
        if out != 0 { ready += 1 }
    }
    return ready
}

private func pollOther(_ fd: Int32, _ events: Int16) -> Int16 {
    let h = HANDLE(bitPattern: _get_osfhandle(fd))
    guard let h, h != INVALID_HANDLE_VALUE else { return Int16(POLLNVAL) }
    switch GetFileType(h) {
    case DWORD(FILE_TYPE_PIPE):
        var out: Int16 = 0
        if events & (Int16(POLLIN) | Int16(POLLRDNORM)) != 0 {
            var avail: DWORD = 0
            if PeekNamedPipe(h, nil, 0, nil, &avail, nil) {
                if avail > 0 { out |= events & (Int16(POLLIN) | Int16(POLLRDNORM)) }
            } else {
                out |= Int16(POLLHUP)
            }
        }
        if events & (Int16(POLLOUT) | Int16(POLLWRNORM)) != 0 { out |= events & (Int16(POLLOUT) | Int16(POLLWRNORM)) }
        return out
    case DWORD(FILE_TYPE_CHAR):
        var out: Int16 = 0
        if events & (Int16(POLLIN) | Int16(POLLRDNORM)) != 0 {
            var pending: DWORD = 0
            if GetNumberOfConsoleInputEvents(h, &pending) {
                if pending > 0 { out |= events & (Int16(POLLIN) | Int16(POLLRDNORM)) }
            } else {
                out |= events & (Int16(POLLIN) | Int16(POLLRDNORM))
            }
        }
        out |= events & (Int16(POLLOUT) | Int16(POLLWRNORM))
        return out
    default:
        return events & (Int16(POLLIN) | Int16(POLLOUT) | Int16(POLLRDNORM) | Int16(POLLWRNORM))
    }
}

// MARK: Names and addresses

public func inet_pton(_ af: Int32, _ src: UnsafePointer<CChar>!, _ dst: UnsafeMutableRawPointer!) -> Int32 {
    ensureWinsock()
    return WinSDK.inet_pton(af, src, dst)
}

public func inet_ntop(_ af: Int32, _ src: UnsafeRawPointer!, _ dst: UnsafeMutablePointer<CChar>!,
                      _ size: socklen_t) -> UnsafePointer<CChar>! {
    ensureWinsock()
    return WinSDK.inet_ntop(af, src, dst, Int(size))
}

public func inet_aton(_ cp: UnsafePointer<CChar>!, _ inp: UnsafeMutablePointer<in_addr>!) -> Int32 {
    var a = in_addr()
    guard WinSDK.inet_pton(AF_INET, cp, &a) == 1 else { return 0 }
    inp.pointee = a
    return 1
}

public func inet_addr(_ cp: UnsafePointer<CChar>!) -> in_addr_t {
    var a = in_addr()
    guard WinSDK.inet_pton(AF_INET, cp, &a) == 1 else { return INADDR_NONE }
    return a.s_addr
}

/// Linux's getaddrinfo: Winsock's answer copied into Linux's `addrinfo`
/// layout (ai_addrlen a socklen_t), freed by freeaddrinfo below.
public func getaddrinfo(_ node: UnsafePointer<CChar>!, _ service: UnsafePointer<CChar>!,
                        _ hints: UnsafePointer<addrinfo>!,
                        _ res: UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>!) -> Int32 {
    ensureWinsock()
    var wh = WinSDK.addrinfo()
    if let hints {
        wh.ai_flags = hints.pointee.ai_flags
        wh.ai_family = hints.pointee.ai_family
        wh.ai_socktype = hints.pointee.ai_socktype
        wh.ai_protocol = hints.pointee.ai_protocol
    }
    var wres: UnsafeMutablePointer<WinSDK.addrinfo>? = nil
    let r = hints == nil ? WinSDK.getaddrinfo(node, service, nil, &wres) : WinSDK.getaddrinfo(node, service, &wh, &wres)
    guard r == 0 else { return r }
    defer { WinSDK.freeaddrinfo(wres) }
    var head: UnsafeMutablePointer<addrinfo>? = nil
    var tail: UnsafeMutablePointer<addrinfo>? = nil
    var w = wres
    while let cur = w {
        let e = UnsafeMutablePointer<addrinfo>.allocate(capacity: 1)
        var a = addrinfo()
        a.ai_flags = cur.pointee.ai_flags
        a.ai_family = cur.pointee.ai_family
        a.ai_socktype = cur.pointee.ai_socktype
        a.ai_protocol = cur.pointee.ai_protocol
        a.ai_addrlen = socklen_t(cur.pointee.ai_addrlen)
        if let sa = cur.pointee.ai_addr, cur.pointee.ai_addrlen > 0 {
            let copy = UnsafeMutableRawPointer.allocate(byteCount: Int(cur.pointee.ai_addrlen), alignment: 8)
            copy.copyMemory(from: sa, byteCount: Int(cur.pointee.ai_addrlen))
            a.ai_addr = copy.assumingMemoryBound(to: sockaddr.self)
        }
        if let cn = cur.pointee.ai_canonname { a.ai_canonname = strdupUTF8(String(cString: cn)) }
        e.initialize(to: a)
        if let t = tail { t.pointee.ai_next = e } else { head = e }
        tail = e
        w = cur.pointee.ai_next
    }
    res.pointee = head
    return 0
}

public func freeaddrinfo(_ ai: UnsafeMutablePointer<addrinfo>!) {
    var p: UnsafeMutablePointer<addrinfo>? = ai
    while let e = p {
        p = e.pointee.ai_next
        if let a = e.pointee.ai_addr { UnsafeMutableRawPointer(a).deallocate() }
        if let c = e.pointee.ai_canonname { free(c) }
        e.deinitialize(count: 1)
        e.deallocate()
    }
}

public func gai_strerror(_ code: Int32) -> UnsafePointer<CChar>! {
    // gai_strerrorA is a header inline: give the code's meaning ourselves.
    let text: StaticString
    switch code {
    case WinSDK.EAI_NONAME: text = "Name or service not known"
    case WinSDK.EAI_AGAIN: text = "Temporary failure in name resolution"
    case WinSDK.EAI_FAIL: text = "Non-recoverable failure in name resolution"
    case WinSDK.EAI_FAMILY: text = "ai_family not supported"
    case WinSDK.EAI_MEMORY: text = "Memory allocation failure"
    case WinSDK.EAI_SERVICE: text = "Servname not supported for ai_socktype"
    default: text = "Unknown error"
    }
    return UnsafeRawPointer(text.utf8Start).assumingMemoryBound(to: CChar.self)
}

public func getnameinfo(_ sa: UnsafePointer<sockaddr>!, _ salen: socklen_t, _ host: UnsafeMutablePointer<CChar>!,
                        _ hostlen: socklen_t, _ serv: UnsafeMutablePointer<CChar>!, _ servlen: socklen_t,
                        _ flags: Int32) -> Int32 {
    ensureWinsock()
    return WinSDK.getnameinfo(sa, Int32(clamping: salen), host, DWORD(hostlen), serv, DWORD(servlen), flags)
}

public func gethostname(_ name: UnsafeMutablePointer<CChar>!, _ len: Int) -> Int32 {
    ensureWinsock()
    guard WinSDK.gethostname(name, Int32(clamping: len)) == 0 else { setErrnoFromWSA(); return -1 }
    return 0
}

public func htons(_ v: UInt16) -> UInt16 { v.bigEndian }
public func ntohs(_ v: UInt16) -> UInt16 { UInt16(bigEndian: v) }
public func htonl(_ v: UInt32) -> UInt32 { v.bigEndian }
public func ntohl(_ v: UInt32) -> UInt32 { UInt32(bigEndian: v) }

public func if_nametoindex(_ name: UnsafePointer<CChar>!) -> UInt32 { WinSDK.if_nametoindex(name) }

// MARK: getifaddrs

/// Linux's interface list from GetAdaptersAddresses: one entry per unicast
/// address of each adapter, named by its friendly name; IFF_UP when the
/// adapter is up, IFF_LOOPBACK for the loopback adapter.
public func getifaddrs(_ out: UnsafeMutablePointer<UnsafeMutablePointer<ifaddrs>?>!) -> Int32 {
    ensureWinsock()
    var size: ULONG = 16 * 1024
    var buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
    defer { buffer.deallocate() }
    let flags = ULONG(GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER)
    var r = GetAdaptersAddresses(ULONG(AF_UNSPEC), flags, nil, buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES.self), &size)
    if r == ERROR_BUFFER_OVERFLOW {
        buffer.deallocate()
        buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        r = GetAdaptersAddresses(ULONG(AF_UNSPEC), flags, nil, buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES.self), &size)
    }
    guard r == ERROR_SUCCESS else { return fail(errnoFromWin32(DWORD(r))) }
    var head: UnsafeMutablePointer<ifaddrs>? = nil
    var tail: UnsafeMutablePointer<ifaddrs>? = nil
    var adapter: UnsafeMutablePointer<IP_ADAPTER_ADDRESSES>? = buffer.assumingMemoryBound(to: IP_ADAPTER_ADDRESSES.self)
    while let a = adapter {
        let name = a.pointee.FriendlyName.map { String(decodingCString: $0, as: UTF16.self) } ?? ""
        var ifFlags: UInt32 = 0
        if a.pointee.OperStatus == IfOperStatusUp { ifFlags |= IFF_UP | IFF_RUNNING }
        if a.pointee.IfType == IF_TYPE_SOFTWARE_LOOPBACK { ifFlags |= IFF_LOOPBACK } else { ifFlags |= IFF_BROADCAST | IFF_MULTICAST }
        var ua = a.pointee.FirstUnicastAddress
        while let u = ua {
            let sa = u.pointee.Address.lpSockaddr!
            let saLen = Int(u.pointee.Address.iSockaddrLength)
            let addrCopy = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<sockaddr_storage>.size, alignment: 8)
            addrCopy.initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<sockaddr_storage>.size)
            addrCopy.copyMemory(from: sa, byteCount: min(saLen, MemoryLayout<sockaddr_storage>.size))
            let mask = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<sockaddr_storage>.size, alignment: 8)
            mask.initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<sockaddr_storage>.size)
            let prefix = Int(u.pointee.OnLinkPrefixLength)
            if Int32(sa.pointee.sa_family) == AF_INET {
                var m = sockaddr_in()
                m.sin_family = ADDRESS_FAMILY(AF_INET)
                m.sin_addr.s_addr = prefix == 0 ? 0 : (UInt32.max << (32 - UInt32(min(prefix, 32)))).bigEndian
                mask.storeBytes(of: m, as: sockaddr_in.self)
            } else {
                var m = sockaddr_in6()
                m.sin6_family = ADDRESS_FAMILY(AF_INET6)
                withUnsafeMutableBytes(of: &m.sin6_addr) { b in
                    for i in 0..<16 {
                        let bits = max(0, min(8, prefix - i * 8))
                        b[i] = bits == 0 ? 0 : UInt8(0xFF << (8 - bits) & 0xFF)
                    }
                }
                mask.storeBytes(of: m, as: sockaddr_in6.self)
            }
            let entry = UnsafeMutablePointer<ifaddrs>.allocate(capacity: 1)
            entry.initialize(to: ifaddrs(ifa_next: nil, ifa_name: strdupUTF8(name), ifa_flags: ifFlags,
                                         ifa_addr: addrCopy.assumingMemoryBound(to: sockaddr.self),
                                         ifa_netmask: mask.assumingMemoryBound(to: sockaddr.self),
                                         ifa_dstaddr: nil, ifa_data: nil))
            if let t = tail { t.pointee.ifa_next = entry } else { head = entry }
            tail = entry
            ua = u.pointee.Next
        }
        adapter = a.pointee.Next
    }
    out.pointee = head
    return 0
}

public func freeifaddrs(_ list: UnsafeMutablePointer<ifaddrs>!) {
    var p: UnsafeMutablePointer<ifaddrs>? = list
    while let e = p {
        p = e.pointee.ifa_next
        free(e.pointee.ifa_name)
        UnsafeMutableRawPointer(e.pointee.ifa_addr).deallocate()
        UnsafeMutableRawPointer(e.pointee.ifa_netmask).deallocate()
        e.deinitialize(count: 1)
        e.deallocate()
    }
}

func strdupUTF8(_ s: String) -> UnsafeMutablePointer<CChar> {
    let bytes = Array(s.utf8)
    let p = malloc(bytes.count + 1)!.assumingMemoryBound(to: CChar.self)
    bytes.withUnsafeBufferPointer { b in
        for (i, c) in b.enumerated() { p[i] = CChar(bitPattern: c) }
    }
    p[bytes.count] = 0
    return p
}

/// Calls a Winsock function that takes an in/out Int32 length with Linux's
/// in/out socklen_t (UInt32).
func withWinsockLength<R>(_ len: UnsafeMutablePointer<socklen_t>?, _ body: (UnsafeMutablePointer<Int32>?) -> R) -> R {
    guard let len else { return body(nil) }
    var l = Int32(clamping: len.pointee)
    let r = body(&l)
    len.pointee = socklen_t(max(0, l))
    return r
}

// MARK: sendmsg / recvmsg (data only)

/// Linux's msghdr and cmsghdr. Their data travels; descriptors don't
/// (SCM_RIGHTS has no Windows counterpart): a sendmsg carrying control
/// data fails with ENOSYS, and recvmsg never returns any.
public struct msghdr {
    public var msg_name: UnsafeMutableRawPointer? = nil
    public var msg_namelen: socklen_t = 0
    public var msg_iov: UnsafeMutablePointer<iovec>? = nil
    public var msg_iovlen: Int = 0
    public var msg_control: UnsafeMutableRawPointer? = nil
    public var msg_controllen: Int = 0
    public var msg_flags: Int32 = 0
    public init() {}
}

public struct cmsghdr {
    public var cmsg_len: Int = 0
    public var cmsg_level: Int32 = 0
    public var cmsg_type: Int32 = 0
    public init() {}
}

public var SCM_RIGHTS: Int32 { 1 }
public var SCM_CREDENTIALS: Int32 { 2 }

public func sendmsg(_ fd: Int32, _ msg: UnsafePointer<msghdr>!, _ flags: Int32) -> Int {
    guard let msg else { return fail(EFAULT) }
    if msg.pointee.msg_controllen > 0, msg.pointee.msg_control != nil { return fail(ENOSYS) }
    var total = 0
    for i in 0..<msg.pointee.msg_iovlen {
        let v = msg.pointee.msg_iov![i]
        guard v.iov_len > 0 else { continue }
        let n = send(fd, v.iov_base, v.iov_len, flags)
        if n < 0 { return total > 0 ? total : -1 }
        total += n
        if n < v.iov_len { break }
    }
    return total
}

public func recvmsg(_ fd: Int32, _ msg: UnsafeMutablePointer<msghdr>!, _ flags: Int32) -> Int {
    guard let msg else { return fail(EFAULT) }
    msg.pointee.msg_controllen = 0
    msg.pointee.msg_flags = 0
    guard msg.pointee.msg_iovlen > 0, let iov = msg.pointee.msg_iov else { return 0 }
    return recv(fd, iov[0].iov_base, iov[0].iov_len, flags)
}

/// socketpair's datagram case (see socketpair): two loopback UDP sockets,
/// each bound to an ephemeral port and connected to the other's.
private func datagramPair(_ type: Int32, _ fds: UnsafeMutablePointer<Int32>) -> Int32 {
    var ends: [Int32] = []
    var addrs: [sockaddr_in] = []
    for _ in 0..<2 {
        let fd = WinPOSIX.socket(AF_INET, 2 /* SOCK_DGRAM */, 0)
        guard fd >= 0 else { for e in ends { _ = closeSocket(e) }; return -1 }
        var a = sockaddr_in()
        a.sin_family = ADDRESS_FAMILY(AF_INET)
        a.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        a.sin_port = 0
        var len = Int32(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p -> Bool in
            p.withMemoryRebound(to: WinSDK.sockaddr.self, capacity: 1) {
                WinSDK.bind(socketHandle(fd), $0, len) == 0 && WinSDK.getsockname(socketHandle(fd), $0, &len) == 0
            }
        }
        guard ok else { setErrnoFromWSA(); _ = closeSocket(fd); for e in ends { _ = closeSocket(e) }; return -1 }
        // Room for bursts of frames (Winsock's default is 64 KiB).
        var size: Int32 = 4 << 20
        _ = withUnsafeBytes(of: &size) { b in
            WinSDK.setsockopt(socketHandle(fd), WinSDK.SOL_SOCKET, WinSDK.SO_RCVBUF, b.baseAddress!.assumingMemoryBound(to: CChar.self), 4)
        }
        _ = withUnsafeBytes(of: &size) { b in
            WinSDK.setsockopt(socketHandle(fd), WinSDK.SOL_SOCKET, WinSDK.SO_SNDBUF, b.baseAddress!.assumingMemoryBound(to: CChar.self), 4)
        }
        ends.append(fd)
        addrs.append(a)
    }
    for (i, fd) in ends.enumerated() {
        var peer = addrs[1 - i]
        let r = withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: WinSDK.sockaddr.self, capacity: 1) {
                WinSDK.connect(socketHandle(fd), $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard r == 0 else { setErrnoFromWSA(); for e in ends { _ = closeSocket(e) }; return -1 }
        // A datagram to a closed peer shouldn't fail the next recv with
        // WSAECONNRESET (Windows' ICMP-unreachable report on UDP).
        var off: UInt32 = 0
        var got: DWORD = 0
        _ = WSAIoctl(socketHandle(fd), DWORD(0x9800_000C) /* SIO_UDP_CONNRESET */, &off, 4, nil, 0, &got, nil, nil)
        if type & sockNonBlock != 0 { setNonBlocking(fd, true) }
    }
    fds[0] = ends[0]
    fds[1] = ends[1]
    return 0
}
