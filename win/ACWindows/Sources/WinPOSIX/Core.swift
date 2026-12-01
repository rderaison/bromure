// The POSIX layer for Windows (module WinPOSIX, which the server targets see as Glibc).
//
// The server's shared sources (macOS's, through linux/ACLinux) are written
// against Glibc: sockets are descriptors, `read`/`write`/`close`/`poll` work
// on any descriptor, errno says why. The server's targets see this module as
// Glibc (`-module-alias Glibc=WinPOSIX`), so their `import Glibc` and
// `Glibc.close(fd)` resolve here, unchanged; it gives
// those names Linux's semantics over Winsock and the CRT. The CRT's own
// POSIX names (close, read, open, ...) are hidden in every target that
// imports this (`-D_CRT_DECLARE_NONSTDC_NAMES=0`, Package.swift), so these
// are the only ones in scope.
//
// Descriptors: every descriptor is a CRT descriptor (small integers, as on
// Linux). Files, pipes and the console are the CRT's own. A socket's is a CRT
// descriptor holding a duplicate of its handle, so the CRT and libdispatch
// (DispatchSource.makeReadSource(fileDescriptor:), which goes through
// _get_osfhandle) see it as a socket, while the registry keeps the original
// SOCKET for Winsock (`socketHandle(_:)`, what NIO's Windows bootstraps take).
// Closing closes each once: closesocket on the original, _close on the
// duplicate, so no handle value is ever closed twice (a reused one could be
// another thread's by then). The calls that take any descriptor send a
// socket's to Winsock and the rest to the CRT.
//
// What Windows can't do is an error, not a silent success: errno is set
// (ENOSYS when there's no counterpart at all) and the call returns -1.
@_exported import ucrt
import CRT
import WinSDK
import CWinPlatform

// MARK: errno

// errno: the CRT overlay's (ucrt.errno), Linux's name already.

@inline(__always)
func fail<T: BinaryInteger>(_ e: Int32, _ value: T = -1) -> T {
    errno = e
    return value
}

/// Maps a Winsock error to the errno Linux would have set.
func errnoFromWSA(_ w: Int32) -> Int32 {
    switch w {
    case WSAEWOULDBLOCK: return EAGAIN
    case WSAEINPROGRESS, WSAEALREADY: return EINPROGRESS
    case WSAEINTR: return EINTR
    case WSAEBADF, WSAENOTSOCK: return EBADF
    case WSAEACCES: return EACCES
    case WSAEFAULT: return EFAULT
    case WSAEINVAL: return EINVAL
    case WSAEMFILE: return EMFILE
    case WSAEDESTADDRREQ: return EDESTADDRREQ
    case WSAEMSGSIZE: return EMSGSIZE
    case WSAEPROTOTYPE: return EPROTOTYPE
    case WSAENOPROTOOPT: return ENOPROTOOPT
    case WSAEPROTONOSUPPORT, WSAESOCKTNOSUPPORT: return EPROTONOSUPPORT
    case WSAEOPNOTSUPP: return EOPNOTSUPP
    case WSAEAFNOSUPPORT, WSAEPFNOSUPPORT: return EAFNOSUPPORT
    case WSAEADDRINUSE: return EADDRINUSE
    case WSAEADDRNOTAVAIL: return EADDRNOTAVAIL
    case WSAENETDOWN: return ENETDOWN
    case WSAENETUNREACH: return ENETUNREACH
    case WSAENETRESET: return ENETRESET
    case WSAECONNABORTED: return ECONNABORTED
    case WSAECONNRESET: return ECONNRESET
    case WSAENOBUFS: return ENOBUFS
    case WSAEISCONN: return EISCONN
    case WSAENOTCONN: return ENOTCONN
    case WSAESHUTDOWN: return EPIPE
    case WSAETIMEDOUT: return ETIMEDOUT
    case WSAECONNREFUSED: return ECONNREFUSED
    case WSAELOOP: return ELOOP
    case WSAENAMETOOLONG: return ENAMETOOLONG
    case WSAEHOSTDOWN, WSAEHOSTUNREACH: return EHOSTUNREACH
    case WSANOTINITIALISED: return EIO
    default: return EIO
    }
}

/// Maps a Win32 error to errno.
func errnoFromWin32(_ w: DWORD) -> Int32 {
    switch Int32(bitPattern: w) {
    case ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_INVALID_DRIVE, ERROR_BAD_NETPATH, ERROR_BAD_NET_NAME:
        return ENOENT
    case ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION, ERROR_PRIVILEGE_NOT_HELD:
        return EACCES
    case ERROR_ALREADY_EXISTS, ERROR_FILE_EXISTS: return EEXIST
    case ERROR_DIR_NOT_EMPTY: return ENOTEMPTY
    case ERROR_INVALID_HANDLE: return EBADF
    case ERROR_NOT_ENOUGH_MEMORY, ERROR_OUTOFMEMORY: return ENOMEM
    case ERROR_INVALID_PARAMETER, ERROR_INVALID_NAME, ERROR_DIRECTORY: return EINVAL
    case ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL: return ENOSPC
    case ERROR_BROKEN_PIPE, ERROR_NO_DATA: return EPIPE
    case ERROR_NOT_SAME_DEVICE: return EXDEV
    case ERROR_FILENAME_EXCED_RANGE: return ENAMETOOLONG
    case ERROR_NOT_SUPPORTED, ERROR_CALL_NOT_IMPLEMENTED: return ENOSYS
    case ERROR_OPERATION_ABORTED: return EINTR
    case ERROR_IO_PENDING: return EAGAIN
    case ERROR_NEGATIVE_SEEK: return EINVAL
    default: return EIO
    }
}

func setErrnoFromWSA() { errno = errnoFromWSA(WSAGetLastError()) }
func setErrnoFromWin32() { errno = errnoFromWin32(GetLastError()) }

// MARK: Winsock start-up

private let winsockStarted: Bool = {
    var data = WSADATA()
    return WSAStartup(0x0202, &data) == 0
}()

/// Winsock is started on first use, once per process.
@inline(__always)
public func ensureWinsock() { _ = winsockStarted }

// MARK: The socket registry

/// Which descriptors are sockets, and their state Winsock doesn't report
/// (non-blocking mode, the status flags F_GETFL returns).
final class SocketTable: @unchecked Sendable {
    struct Entry {
        /// The original SOCKET (the descriptor holds a duplicate of it).
        var socket: SOCKET = INVALID_SOCKET
        var nonBlocking = false
        var family: Int32 = 0
        var type: Int32 = 0
        /// SO_RCVTIMEO / SO_SNDTIMEO, kept to answer getsockopt.
        var rcvTimeout = timeval()
        var sndTimeout = timeval()
    }
    private var lock = SRWLOCK()
    private var entries: [Int32: Entry] = [:]

    init() { InitializeSRWLock(&lock) }

    func add(_ fd: Int32, socket: SOCKET, family: Int32, type: Int32) {
        AcquireSRWLockExclusive(&lock)
        entries[fd] = Entry(socket: socket, family: family, type: type)
        ReleaseSRWLockExclusive(&lock)
    }
    /// Removes and returns `fd`'s entry.
    func take(_ fd: Int32) -> Entry? {
        AcquireSRWLockExclusive(&lock)
        defer { ReleaseSRWLockExclusive(&lock) }
        return entries.removeValue(forKey: fd)
    }
    func remove(_ fd: Int32) {
        AcquireSRWLockExclusive(&lock)
        entries[fd] = nil
        ReleaseSRWLockExclusive(&lock)
    }
    func entry(_ fd: Int32) -> Entry? {
        AcquireSRWLockShared(&lock)
        defer { ReleaseSRWLockShared(&lock) }
        return entries[fd]
    }
    func update(_ fd: Int32, _ body: (inout Entry) -> Void) {
        AcquireSRWLockExclusive(&lock)
        if var e = entries[fd] {
            body(&e)
            entries[fd] = e
        }
        ReleaseSRWLockExclusive(&lock)
    }
}

let sockets = SocketTable()

/// The SOCKET behind a socket descriptor (INVALID_SOCKET if it isn't one).
public func socketHandle(_ fd: Int32) -> SOCKET { sockets.entry(fd)?.socket ?? INVALID_SOCKET }

/// A descriptor for SOCKET `s` (a CRT descriptor holding a duplicate of its
/// handle; see the header comment), recorded as a socket. -1 with errno set
/// if none could be made (`s` stays open: the caller's).
func register(_ s: SOCKET, family: Int32, type: Int32) -> Int32 {
    var dup: HANDLE? = nil
    guard DuplicateHandle(GetCurrentProcess(), HANDLE(bitPattern: UInt(s)), GetCurrentProcess(), &dup, 0, false,
                          DWORD(DUPLICATE_SAME_ACCESS)), let dup else {
        setErrnoFromWin32()
        return -1
    }
    let fd = _open_osfhandle(Int(bitPattern: dup), 0x8000 /* _O_BINARY */)
    guard fd >= 0 else {
        CloseHandle(dup)
        errno = EMFILE
        return -1
    }
    sockets.add(fd, socket: s, family: family, type: type)
    return fd
}

/// Whether `fd` is a socket this layer made or adopted.
public func isSocketDescriptor(_ fd: Int32) -> Bool { sockets.entry(fd) != nil }

/// Records a SOCKET made elsewhere (NIO, a Winsock call) as a descriptor;
/// -1 if it can't be.
@discardableResult
public func adoptSocket(_ s: SOCKET, family: Int32 = 0, type: Int32 = 1 /* SOCK_STREAM */) -> Int32 {
    register(s, family: family, type: type)
}

/// Gives up descriptor `fd` without closing its SOCKET, which the caller
/// now owns (NIO, taking it over): only the descriptor's duplicate handle
/// is closed. Returns the SOCKET (INVALID_SOCKET if `fd` wasn't one).
@discardableResult
public func releaseSocketDescriptor(_ fd: Int32) -> SOCKET {
    guard let e = sockets.take(fd) else { return INVALID_SOCKET }
    _ = _close(fd)
    return e.socket
}

// MARK: UTF-8 paths to the wide API

/// `path` (UTF-8, `/` or `\`) as a NUL-terminated UTF-16 string.
func withWidePath<R>(_ path: UnsafePointer<CChar>, _ body: (UnsafePointer<WCHAR>) -> R) -> R {
    let s = windowsPath(String(cString: path))
    var w = Array(s.utf16)
    w.append(0)
    return w.withUnsafeBufferPointer { body($0.baseAddress!) }
}

/// Linux device paths with a Windows counterpart: /dev/null is NUL.
func windowsPath(_ path: String) -> String {
    path == "/dev/null" ? "NUL" : path
}

func withWidePath<R>(_ path: String, _ body: (UnsafePointer<WCHAR>) -> R) -> R {
    var w = Array(windowsPath(path).utf16)
    w.append(0)
    return w.withUnsafeBufferPointer { body($0.baseAddress!) }
}

extension String {
    /// Replaces every `from` with `to` (no Foundation in this module).
    func replacingAll(_ from: String, with to: String) -> String {
        guard !from.isEmpty else { return self }
        var out = ""
        var rest = Substring(self)
        while let r = rest.range(of: from) {
            out += rest[..<r.lowerBound]
            out += to
            rest = rest[r.upperBound...]
        }
        return out + rest
    }
}

extension Substring {
    func range(of needle: String) -> Range<Substring.Index>? {
        guard !needle.isEmpty, count >= needle.count else { return nil }
        var i = startIndex
        while i < endIndex {
            if self[i...].hasPrefix(needle) {
                return i..<index(i, offsetBy: needle.count)
            }
            i = index(after: i)
        }
        return nil
    }
}
