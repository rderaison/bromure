// Files, descriptors and paths, over the Win32 file API and the CRT's
// descriptor table (see Core.swift).
import WinSDK
import CRT
import CWinPlatform

// MARK: Descriptors

/// The OS handle behind a CRT descriptor (nil if it isn't one).
func osHandle(_ fd: Int32) -> HANDLE? {
    let h = _get_osfhandle(fd)
    guard h != -1, h != -2 else { return nil }
    return HANDLE(bitPattern: h)
}

/// Descriptors opened on a directory (O_DIRECTORY / O_PATH): fsync on them
/// is a no-op, as NTFS makes metadata durable without it.
final class DirectoryDescriptors: @unchecked Sendable {
    private var lock = SRWLOCK()
    private var fds = Set<Int32>()
    init() { InitializeSRWLock(&lock) }
    func insert(_ fd: Int32) { AcquireSRWLockExclusive(&lock); fds.insert(fd); ReleaseSRWLockExclusive(&lock) }
    func remove(_ fd: Int32) { AcquireSRWLockExclusive(&lock); fds.remove(fd); ReleaseSRWLockExclusive(&lock) }
    func contains(_ fd: Int32) -> Bool {
        AcquireSRWLockShared(&lock)
        defer { ReleaseSRWLockShared(&lock) }
        return fds.contains(fd)
    }
}
let directoryFDs = DirectoryDescriptors()

/// Pipe descriptors set O_NONBLOCK (fcntl): Windows pipes have no such mode
/// a read honours, so `read` checks what's there first (PeekNamedPipe) and
/// answers EAGAIN instead of blocking. A wake pipe drained with
/// `while read(...) > 0` (TCPFlow's reader) used to block on its last read,
/// and the thread never got back to its socket.
let nonBlockingPipes = DirectoryDescriptors()

/// Linux's open: CreateFileW with every sharing mode (so an open file can be
/// renamed over or deleted, as on Linux), wrapped as a CRT descriptor. Not
/// inheritable (children get only what they're handed).
public func open(_ path: UnsafePointer<CChar>!, _ flags: Int32) -> Int32 {
    WinPOSIX.open(path, flags, 0o644)
}

// The CRT overlay has its own open(path, flags[, mode]) over _open (which
// rejects Linux's mode bits with EINVAL) and wins the pointer overloads'
// resolution. The shared sources pass Strings: for them these are the
// exact match, and resolve here.
public func open(_ path: String, _ flags: Int32) -> Int32 {
    path.withCString { WinPOSIX.open($0, flags, 0o644) }
}

public func open(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    path.withCString { WinPOSIX.open($0, flags, mode) }
}

public func open(_ path: UnsafePointer<CChar>!, _ flags: Int32, _ mode: mode_t) -> Int32 {
    guard let path else { return fail(EFAULT) }
    let acc = flags & O_ACCMODE
    var access: DWORD = 0
    if flags & O_PATH != 0 {
        access = 0
    } else {
        if acc == O_RDONLY || acc == O_RDWR { access |= DWORD(GENERIC_READ) }
        if acc == O_WRONLY || acc == O_RDWR { access |= DWORD(GENERIC_WRITE) }
    }
    let disposition: DWORD
    switch (flags & O_CREAT != 0, flags & O_EXCL != 0, flags & O_TRUNC != 0) {
    case (true, true, _): disposition = DWORD(CREATE_NEW)
    case (true, false, true): disposition = DWORD(CREATE_ALWAYS)
    case (true, false, false): disposition = DWORD(OPEN_ALWAYS)
    case (false, _, true): disposition = DWORD(TRUNCATE_EXISTING)
    default: disposition = DWORD(OPEN_EXISTING)
    }
    var attrs = DWORD(FILE_FLAG_BACKUP_SEMANTICS) // lets a directory open
    if flags & O_NOFOLLOW != 0 { attrs |= DWORD(FILE_FLAG_OPEN_REPARSE_POINT) }
    if flags & O_CREAT != 0 && mode & 0o200 == 0 { attrs |= DWORD(FILE_ATTRIBUTE_READONLY) } else { attrs |= DWORD(FILE_ATTRIBUTE_NORMAL) }
    let share = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
    let h = withWidePath(path) { CreateFileW($0, access, share, nil, disposition, attrs, nil) }
    guard let h, h != INVALID_HANDLE_VALUE else {
        let e = GetLastError()
        // Linux: EISDIR for a directory opened for writing.
        if e == ERROR_ACCESS_DENIED, isDirectory(String(cString: path)) { return fail(EISDIR) }
        return fail(errnoFromWin32(e))
    }
    var info = BY_HANDLE_FILE_INFORMATION()
    let isDir = GetFileInformationByHandle(h, &info) && info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
    if flags & O_DIRECTORY != 0 && !isDir {
        CloseHandle(h)
        return fail(ENOTDIR)
    }
    var crtFlags: Int32 = 0
    if acc == O_RDONLY { crtFlags |= 0x0000 /* _O_RDONLY */ }
    if flags & O_APPEND != 0 { crtFlags |= 0x0008 /* _O_APPEND */ }
    let fd = _open_osfhandle(Int(bitPattern: h), crtFlags)
    guard fd >= 0 else {
        CloseHandle(h)
        return fail(EMFILE)
    }
    _ = _setmode(fd, 0x8000 /* _O_BINARY */)
    if isDir { directoryFDs.insert(fd) }
    return fd
}

public func openat(_ dirfd: Int32, _ path: UnsafePointer<CChar>!, _ flags: Int32) -> Int32 {
    openat(dirfd, path, flags, 0o644)
}

public func openat(_ dirfd: Int32, _ path: UnsafePointer<CChar>!, _ flags: Int32, _ mode: mode_t) -> Int32 {
    guard dirfd == AT_FDCWD || isAbsolute(path) else { return fail(ENOSYS) }
    return WinPOSIX.open(path, flags, mode)
}

func isAbsolute(_ path: UnsafePointer<CChar>!) -> Bool {
    guard let path else { return false }
    let s = String(cString: path)
    return s.hasPrefix("/") || s.hasPrefix("\\") || (s.count >= 2 && s.dropFirst().first == ":")
}

func isDirectory(_ path: String) -> Bool {
    let a = withWidePath(path) { GetFileAttributesW($0) }
    return a != INVALID_FILE_ATTRIBUTES && a & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
}

public func close(_ fd: Int32) -> Int32 {
    if isSocketDescriptor(fd) { return closeSocket(fd) }
    directoryFDs.remove(fd)
    nonBlockingPipes.remove(fd)
    return _close(fd)
}

public func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer!, _ n: Int) -> Int {
    if isSocketDescriptor(fd) { return recv(fd, buf, n, 0) }
    var want = n
    if nonBlockingPipes.contains(fd), let h = osHandle(fd) {
        var avail: DWORD = 0
        guard PeekNamedPipe(h, nil, 0, nil, &avail, nil) else {
            return GetLastError() == ERROR_BROKEN_PIPE ? 0 : fail(EIO)
        }
        if avail == 0 { return fail(EAGAIN) }
        want = min(n, Int(avail))
    }
    let r = _read(fd, buf, UInt32(clamping: want))
    if r < 0, let h = osHandle(fd), GetFileType(h) == DWORD(FILE_TYPE_PIPE), GetLastError() == ERROR_BROKEN_PIPE {
        return 0 // a pipe whose writer is gone: end of file
    }
    return Int(r)
}

public func write(_ fd: Int32, _ buf: UnsafeRawPointer!, _ n: Int) -> Int {
    if isSocketDescriptor(fd) { return send(fd, buf, n, 0) }
    return Int(_write(fd, buf, UInt32(clamping: n)))
}

public func writev(_ fd: Int32, _ iov: UnsafePointer<iovec>!, _ count: Int32) -> Int {
    var total = 0
    for i in 0..<Int(count) {
        let v = iov[i]
        guard v.iov_len > 0 else { continue }
        let w = write(fd, v.iov_base, v.iov_len)
        if w < 0 { return total > 0 ? total : -1 }
        total += w
        if w < v.iov_len { break }
    }
    return total
}

/// pread/pwrite: ReadFile/WriteFile at an offset. On Windows that also
/// moves the descriptor's file position (Linux's doesn't); callers here
/// don't mix them with positioned reads on the same descriptor.
public func pread(_ fd: Int32, _ buf: UnsafeMutableRawPointer!, _ n: Int, _ offset: off_t) -> Int {
    guard let h = osHandle(fd) else { return fail(EBADF) }
    var ov = OVERLAPPED()
    ov.Offset = DWORD(truncatingIfNeeded: offset)
    ov.OffsetHigh = DWORD(truncatingIfNeeded: offset >> 32)
    var got: DWORD = 0
    guard ReadFile(h, buf, DWORD(clamping: n), &got, &ov) else {
        if GetLastError() == ERROR_HANDLE_EOF { return 0 }
        setErrnoFromWin32()
        return -1
    }
    return Int(got)
}

public func pwrite(_ fd: Int32, _ buf: UnsafeRawPointer!, _ n: Int, _ offset: off_t) -> Int {
    guard let h = osHandle(fd) else { return fail(EBADF) }
    var ov = OVERLAPPED()
    ov.Offset = DWORD(truncatingIfNeeded: offset)
    ov.OffsetHigh = DWORD(truncatingIfNeeded: offset >> 32)
    var put: DWORD = 0
    guard WriteFile(h, buf, DWORD(clamping: n), &put, &ov) else {
        setErrnoFromWin32()
        return -1
    }
    return Int(put)
}

public func lseek(_ fd: Int32, _ offset: off_t, _ whence: Int32) -> off_t { _lseeki64(fd, offset, whence) }

public func fsync(_ fd: Int32) -> Int32 {
    if directoryFDs.contains(fd) { return 0 }
    guard let h = osHandle(fd) else { return fail(EBADF) }
    switch GetFileType(h) {
    case DWORD(FILE_TYPE_DISK):
        guard FlushFileBuffers(h) else { setErrnoFromWin32(); return -1 }
        return 0
    default:
        return 0
    }
}

public func fdatasync(_ fd: Int32) -> Int32 { fsync(fd) }

/// Linux's ftruncate: growing a file leaves a hole, so the file is made
/// sparse first (NTFS otherwise writes the zeros: a 16 GiB home image would
/// take 16 GiB); then its end is set, either way.
public func ftruncate(_ fd: Int32, _ size: off_t) -> Int32 {
    guard let h = osHandle(fd) else { return fail(EBADF) }
    var current = LARGE_INTEGER()
    guard GetFileSizeEx(h, &current) else { setErrnoFromWin32(); return -1 }
    if size > current.QuadPart {
        var got: DWORD = 0
        _ = DeviceIoControl(h, DWORD(0x900C4) /* FSCTL_SET_SPARSE */, nil, 0, nil, 0, &got, nil)
    }
    var info = FILE_END_OF_FILE_INFO()
    info.EndOfFile.QuadPart = size
    guard SetFileInformationByHandle(h, FileEndOfFileInfo, &info, DWORD(MemoryLayout<FILE_END_OF_FILE_INFO>.size)) else {
        setErrnoFromWin32()
        return -1
    }
    return 0
}

public func truncate(_ path: UnsafePointer<CChar>!, _ size: off_t) -> Int32 {
    let fd = WinPOSIX.open(path, O_WRONLY)
    guard fd >= 0 else { return -1 }
    defer { _ = close(fd) }
    return ftruncate(fd, size)
}

/// A socket's duplicate is a second descriptor on the same connection
/// (WSADuplicateSocketW into this process), as dup gives on Linux.
public func dup(_ fd: Int32) -> Int32 {
    if let e = sockets.entry(fd) {
        var info = WSAPROTOCOL_INFOW()
        guard WSADuplicateSocketW(socketHandle(fd), GetCurrentProcessId(), &info) == 0 else { setErrnoFromWSA(); return -1 }
        let s = WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, &info, 0,
                           DWORD(WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT))
        guard s != INVALID_SOCKET else { setErrnoFromWSA(); return -1 }
        let d = register(s, family: e.family, type: e.type)
        if d < 0 { closesocket(s) }
        return d
    }
    return _dup(fd)
}

public func dup2(_ fd: Int32, _ to: Int32) -> Int32 {
    if isSocketDescriptor(fd) { return fail(ENOSYS) }
    return _dup2(fd, to) == 0 ? to : -1
}

/// A pipe whose ends children don't inherit.
public func pipe(_ fds: UnsafeMutablePointer<Int32>!) -> Int32 {
    _pipe(fds, 65536, 0x8000 /* _O_BINARY */ | 0x0080 /* _O_NOINHERIT */)
}

public func pipe2(_ fds: UnsafeMutablePointer<Int32>!, _ flags: Int32) -> Int32 { pipe(fds) }

public func isatty(_ fd: Int32) -> Int32 { _isatty(fd) }

public func fcntl(_ fd: Int32, _ cmd: Int32) -> Int32 { fcntl(fd, cmd, 0) }

public func fcntl(_ fd: Int32, _ cmd: Int32, _ arg: Int32) -> Int32 {
    switch cmd {
    case F_GETFL:
        if let e = sockets.entry(fd) { return O_RDWR | (e.nonBlocking ? O_NONBLOCK : 0) }
        guard osHandle(fd) != nil else { return fail(EBADF) }
        return O_RDWR | (nonBlockingPipes.contains(fd) ? O_NONBLOCK : 0)
    case F_SETFL:
        if isSocketDescriptor(fd) { return setNonBlocking(fd, arg & O_NONBLOCK != 0) }
        guard let h = osHandle(fd) else { return fail(EBADF) }
        if GetFileType(h) == DWORD(FILE_TYPE_PIPE) {
            if arg & O_NONBLOCK != 0 { nonBlockingPipes.insert(fd) } else { nonBlockingPipes.remove(fd) }
        }
        return 0
    case F_GETFD:
        // Everything this layer opens is close-on-exec already.
        return FD_CLOEXEC
    case F_SETFD:
        return 0
    case F_DUPFD, F_DUPFD_CLOEXEC:
        return dup(fd)
    default:
        return fail(EINVAL)
    }
}

/// Linux's flock is advisory; Windows' LockFileEx is mandatory for the
/// bytes it locks. Locking one byte far past any real end of file gives
/// the advisory behavior: holders exclude each other, readers and writers
/// of the file's data aren't blocked.
public func flock(_ fd: Int32, _ op: Int32) -> Int32 {
    guard let h = osHandle(fd) else { return fail(EBADF) }
    var ov = OVERLAPPED()
    ov.Offset = 0xFFFF_FFFE
    ov.OffsetHigh = 0x7FFF_FFFF
    if op & LOCK_UN != 0 {
        guard UnlockFileEx(h, 0, 1, 0, &ov) else { setErrnoFromWin32(); return -1 }
        return 0
    }
    var flags: DWORD = 0
    if op & LOCK_EX != 0 { flags |= DWORD(LOCKFILE_EXCLUSIVE_LOCK) }
    if op & LOCK_NB != 0 { flags |= DWORD(LOCKFILE_FAIL_IMMEDIATELY) }
    guard LockFileEx(h, flags, 0, 1, 0, &ov) else {
        let e = GetLastError()
        return fail(e == ERROR_LOCK_VIOLATION || e == ERROR_IO_PENDING ? EWOULDBLOCK : errnoFromWin32(e))
    }
    return 0
}

// MARK: stat

private func timespecFrom(_ ft: FILETIME) -> timespec {
    let ticks = (Int64(ft.dwHighDateTime) << 32) | Int64(ft.dwLowDateTime)
    let unix100ns = ticks - 116_444_736_000_000_000
    var ts = timespec()
    ts.tv_sec = time_t(unix100ns / 10_000_000)
    ts.tv_nsec = Int32(unix100ns % 10_000_000) * 100
    return ts
}

private func fill(_ st: inout stat, _ info: BY_HANDLE_FILE_INFORMATION, reparseTag: DWORD, path: String?) {
    st = stat()
    st.st_blksize = 4096
    let a = info.dwFileAttributes
    let isDir = a & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0
    let readOnly = a & DWORD(FILE_ATTRIBUTE_READONLY) != 0
    let IO_REPARSE_TAG_AF_UNIX: DWORD = 0x8000_0023
    if reparseTag == IO_REPARSE_TAG_AF_UNIX {
        st.st_mode = S_IFSOCK | 0o600
    } else if reparseTag == DWORD(IO_REPARSE_TAG_SYMLINK) || reparseTag == 0xA000_0003 /* a junction */ {
        st.st_mode = S_IFLNK | 0o777
    } else if isDir {
        st.st_mode = S_IFDIR | 0o755
    } else {
        var m: mode_t = readOnly ? 0o444 : 0o644
        if let path, path.lowercased().hasSuffix(".exe") || path.lowercased().hasSuffix(".bat")
            || path.lowercased().hasSuffix(".cmd") || path.lowercased().hasSuffix(".ps1") { m |= 0o111 }
        st.st_mode = S_IFREG | m
    }
    st.st_size = off_t((UInt64(info.nFileSizeHigh) << 32) | UInt64(info.nFileSizeLow))
    st.st_blocks = (st.st_size + 511) / 512
    st.st_nlink = nlink_t(info.nNumberOfLinks)
    st.st_ino = (UInt64(info.nFileIndexHigh) << 32) | UInt64(info.nFileIndexLow)
    st.st_dev = dev_t(info.dwVolumeSerialNumber)
    st.st_uid = getuid()
    st.st_gid = getgid()
    st.st_atim = timespecFrom(info.ftLastAccessTime)
    st.st_mtim = timespecFrom(info.ftLastWriteTime)
    st.st_ctim = timespecFrom(info.ftLastWriteTime)
}

private func statPath(_ path: UnsafePointer<CChar>!, _ st: UnsafeMutablePointer<stat>!, follow: Bool) -> Int32 {
    guard let path, let st else { return fail(EFAULT) }
    let p = String(cString: path)
    var flags = DWORD(FILE_FLAG_BACKUP_SEMANTICS)
    if !follow { flags |= DWORD(FILE_FLAG_OPEN_REPARSE_POINT) }
    // An AF_UNIX socket file can't be followed: always open it as itself.
    var h = withWidePath(p) {
        CreateFileW($0, DWORD(FILE_READ_ATTRIBUTES), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                    nil, DWORD(OPEN_EXISTING), flags, nil)
    }
    if (h == nil || h == INVALID_HANDLE_VALUE) && follow && GetLastError() == ERROR_CANT_ACCESS_FILE {
        h = withWidePath(p) {
            CreateFileW($0, DWORD(FILE_READ_ATTRIBUTES), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                        nil, DWORD(OPEN_EXISTING), flags | DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
    }
    guard let h, h != INVALID_HANDLE_VALUE else { setErrnoFromWin32(); return -1 }
    defer { CloseHandle(h) }
    var info = BY_HANDLE_FILE_INFORMATION()
    guard GetFileInformationByHandle(h, &info) else { setErrnoFromWin32(); return -1 }
    var tag: DWORD = 0
    if info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        var ti = FILE_ATTRIBUTE_TAG_INFO()
        if GetFileInformationByHandleEx(h, FileAttributeTagInfo, &ti, DWORD(MemoryLayout<FILE_ATTRIBUTE_TAG_INFO>.size)) {
            tag = ti.ReparseTag
        }
    }
    fill(&st.pointee, info, reparseTag: tag, path: p)
    return 0
}

public func stat(_ path: UnsafePointer<CChar>!, _ st: UnsafeMutablePointer<stat>!) -> Int32 {
    statPath(path, st, follow: true)
}

public func lstat(_ path: UnsafePointer<CChar>!, _ st: UnsafeMutablePointer<stat>!) -> Int32 {
    statPath(path, st, follow: false)
}

public func fstatat(_ dirfd: Int32, _ path: UnsafePointer<CChar>!, _ st: UnsafeMutablePointer<stat>!,
                    _ flags: Int32) -> Int32 {
    guard dirfd == AT_FDCWD || isAbsolute(path) else { return fail(ENOSYS) }
    return statPath(path, st, follow: flags & AT_SYMLINK_NOFOLLOW == 0)
}

public func fstat(_ fd: Int32, _ st: UnsafeMutablePointer<stat>!) -> Int32 {
    guard let st else { return fail(EFAULT) }
    if isSocketDescriptor(fd) {
        st.pointee = stat()
        st.pointee.st_blksize = 4096
        st.pointee.st_mode = S_IFSOCK | 0o600
        return 0
    }
    guard let h = osHandle(fd) else { return fail(EBADF) }
    switch GetFileType(h) {
    case DWORD(FILE_TYPE_PIPE):
        st.pointee = stat()
        st.pointee.st_blksize = 4096
        st.pointee.st_mode = S_IFIFO | 0o600
        return 0
    case DWORD(FILE_TYPE_CHAR):
        st.pointee = stat()
        st.pointee.st_blksize = 4096
        st.pointee.st_mode = S_IFCHR | 0o620
        return 0
    default:
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(h, &info) else { setErrnoFromWin32(); return -1 }
        fill(&st.pointee, info, reparseTag: 0, path: nil)
        return 0
    }
}

// MARK: Paths

public func unlink(_ path: UnsafePointer<CChar>!) -> Int32 {
    guard let path else { return fail(EFAULT) }
    let p = String(cString: path)
    if withWidePath(p, { DeleteFileW($0) }) { return 0 }
    var e = GetLastError()
    if e == ERROR_ACCESS_DENIED {
        // A read-only file (Linux unlinks those), or a directory (EISDIR).
        if isDirectory(p) { return fail(EISDIR) }
        let a = withWidePath(p) { GetFileAttributesW($0) }
        if a != INVALID_FILE_ATTRIBUTES, a & DWORD(FILE_ATTRIBUTE_READONLY) != 0 {
            _ = withWidePath(p) { SetFileAttributesW($0, a & ~DWORD(FILE_ATTRIBUTE_READONLY)) }
            if withWidePath(p, { DeleteFileW($0) }) { return 0 }
            e = GetLastError()
        }
    }
    return fail(errnoFromWin32(e))
}

public func unlinkat(_ dirfd: Int32, _ path: UnsafePointer<CChar>!, _ flags: Int32) -> Int32 {
    guard dirfd == AT_FDCWD || isAbsolute(path) else { return fail(ENOSYS) }
    return flags & AT_REMOVEDIR != 0 ? rmdir(path) : unlink(path)
}

/// Linux's rename replaces the target, also when it's open elsewhere (the
/// CRT's standard rename fails when it exists). The shared sources pass
/// Strings: for them this overload is the exact match, and wins over the
/// CRT's pointer one.
public func rename(_ from: String, _ to: String) -> Int32 {
    from.withCString { f in to.withCString { t in renameReplacing(f, t) } }
}

func renameReplacing(_ from: UnsafePointer<CChar>!, _ to: UnsafePointer<CChar>!) -> Int32 {
    guard let from, let to else { return fail(EFAULT) }
    let ok = withWidePath(from) { f in
        withWidePath(to) { t in MoveFileExW(f, t, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) }
    }
    guard ok else { setErrnoFromWin32(); return -1 }
    return 0
}

public func mkdir(_ path: UnsafePointer<CChar>!, _ mode: mode_t) -> Int32 {
    guard let path else { return fail(EFAULT) }
    guard withWidePath(path, { CreateDirectoryW($0, nil) }) else { setErrnoFromWin32(); return -1 }
    return 0
}

public func rmdir(_ path: UnsafePointer<CChar>!) -> Int32 {
    guard let path else { return fail(EFAULT) }
    guard withWidePath(path, { RemoveDirectoryW($0) }) else { setErrnoFromWin32(); return -1 }
    return 0
}

/// Only the owner-write bit means anything on Windows (the read-only
/// attribute); ownership and the rest are the ACL's (SecureDir sets those).
public func chmod(_ path: UnsafePointer<CChar>!, _ mode: mode_t) -> Int32 {
    guard let path else { return fail(EFAULT) }
    let a = withWidePath(path) { GetFileAttributesW($0) }
    guard a != INVALID_FILE_ATTRIBUTES else { setErrnoFromWin32(); return -1 }
    if a & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 { return 0 }
    let want = mode & 0o200 == 0 ? a | DWORD(FILE_ATTRIBUTE_READONLY) : a & ~DWORD(FILE_ATTRIBUTE_READONLY)
    if want != a { _ = withWidePath(path) { SetFileAttributesW($0, want) } }
    return 0
}

public func fchmod(_ fd: Int32, _ mode: mode_t) -> Int32 { osHandle(fd) == nil && !isSocketDescriptor(fd) ? fail(EBADF) : 0 }
public func chown(_ path: UnsafePointer<CChar>!, _ uid: uid_t, _ gid: gid_t) -> Int32 { 0 }
public func lchown(_ path: UnsafePointer<CChar>!, _ uid: uid_t, _ gid: gid_t) -> Int32 { 0 }
public func fchown(_ fd: Int32, _ uid: uid_t, _ gid: gid_t) -> Int32 { 0 }
public func umask(_ mask: mode_t) -> mode_t { 0o022 }

public func link(_ existing: UnsafePointer<CChar>!, _ new: UnsafePointer<CChar>!) -> Int32 {
    guard let existing, let new else { return fail(EFAULT) }
    let ok = withWidePath(new) { n in withWidePath(existing) { e in CreateHardLinkW(n, e, nil) } }
    guard ok else { setErrnoFromWin32(); return -1 }
    return 0
}

/// Needs Developer Mode or the symlink privilege; EPERM otherwise.
public func symlink(_ target: UnsafePointer<CChar>!, _ path: UnsafePointer<CChar>!) -> Int32 {
    guard let target, let path else { return fail(EFAULT) }
    let t = String(cString: target)
    var flags = DWORD(0x2 /* SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE */)
    let full = isAbsolute(target) ? t : (String(cString: path) as String).split(separator: "/").dropLast().joined(separator: "/") + "/" + t
    if isDirectory(full) { flags |= DWORD(SYMBOLIC_LINK_FLAG_DIRECTORY) }
    let ok = withWidePath(path) { p in withWidePath(t.replacingAll("/", with: "\\")) { CreateSymbolicLinkW(p, $0, flags) } }
    guard ok != 0 else {
        let e = GetLastError()
        return fail(e == ERROR_PRIVILEGE_NOT_HELD ? EPERM : errnoFromWin32(e))
    }
    return 0
}

public func readlink(_ path: UnsafePointer<CChar>!, _ buf: UnsafeMutablePointer<CChar>!, _ size: Int) -> Int {
    var st = stat()
    guard lstat(path, &st) == 0 else { return -1 }
    guard S_ISLNK(st.st_mode) else { return fail(EINVAL) }
    // The link's resolved target (Windows keeps no relative text we can
    // read without the reparse-point ioctl's raw buffer).
    guard let r = realpath(path, nil) else { return -1 }
    defer { free(r) }
    let n = min(strlen(r), size)
    memcpy(buf, r, n)
    return n
}

public func access(_ path: UnsafePointer<CChar>!, _ mode: Int32) -> Int32 {
    guard let path else { return fail(EFAULT) }
    let a = withWidePath(path) { GetFileAttributesW($0) }
    guard a != INVALID_FILE_ATTRIBUTES else { setErrnoFromWin32(); return -1 }
    if mode & W_OK != 0, a & DWORD(FILE_ATTRIBUTE_READONLY) != 0, a & DWORD(FILE_ATTRIBUTE_DIRECTORY) == 0 {
        return fail(EACCES)
    }
    return 0
}

/// The canonical path, in `/` form (C:/x/y), symlinks resolved.
public func realpath(_ path: UnsafePointer<CChar>!, _ resolved: UnsafeMutablePointer<CChar>!) -> UnsafeMutablePointer<CChar>! {
    guard let path else { errno = EFAULT; return nil }
    let h = withWidePath(path) {
        CreateFileW($0, 0, DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil,
                    DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
    }
    guard let h, h != INVALID_HANDLE_VALUE else { setErrnoFromWin32(); return nil }
    defer { CloseHandle(h) }
    var buf = [WCHAR](repeating: 0, count: 32768)
    let n = GetFinalPathNameByHandleW(h, &buf, DWORD(buf.count), DWORD(FILE_NAME_NORMALIZED))
    guard n > 0, Int(n) < buf.count else { setErrnoFromWin32(); return nil }
    var s = String(decoding: buf.prefix(Int(n)), as: UTF16.self)
    if s.hasPrefix("\\\\?\\UNC\\") { s = "\\\\" + s.dropFirst(8) } else if s.hasPrefix("\\\\?\\") { s = String(s.dropFirst(4)) }
    s = s.replacingAll("\\", with: "/")
    if let resolved {
        let b = Array(s.utf8)
        guard b.count < Int(PATH_MAX) else { errno = ENAMETOOLONG; return nil }
        for (i, c) in b.enumerated() { resolved[i] = CChar(bitPattern: c) }
        resolved[b.count] = 0
        return resolved
    }
    return strdupUTF8(s)
}

private func randomName(_ template: UnsafeMutablePointer<CChar>) -> Bool {
    let n = strlen(template)
    guard n >= 6 else { return false }
    let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)
    for i in (n - 6)..<n {
        guard template[i] == CChar(UInt8(ascii: "X")) || true else { return false }
        template[i] = CChar(bitPattern: chars[Int(arc4random_uniform(UInt32(chars.count)))])
    }
    return true
}

public func mkdtemp(_ template: UnsafeMutablePointer<CChar>!) -> UnsafeMutablePointer<CChar>! {
    guard let template, strlen(template) >= 6 else { errno = EINVAL; return nil }
    let original = Array(UnsafeBufferPointer(start: template, count: strlen(template)))
    for _ in 0..<100 {
        for (i, c) in original.enumerated() { template[i] = c }
        _ = randomName(template)
        if mkdir(template, 0o700) == 0 { return template }
        if errno != EEXIST { return nil }
    }
    errno = EEXIST
    return nil
}

public func mkstemp(_ template: UnsafeMutablePointer<CChar>!) -> Int32 {
    guard let template, strlen(template) >= 6 else { return fail(EINVAL) }
    let original = Array(UnsafeBufferPointer(start: template, count: strlen(template)))
    for _ in 0..<100 {
        for (i, c) in original.enumerated() { template[i] = c }
        _ = randomName(template)
        let fd = WinPOSIX.open(template, O_RDWR | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 { return fd }
        if errno != EEXIST { return -1 }
    }
    return fail(EEXIST)
}

// MARK: Directories (opendir/readdir over FindFirstFileW)

public struct dirent {
    public var d_ino: ino_t = 0
    public var d_off: off_t = 0
    public var d_reclen: UInt16 = 0
    public var d_type: UInt8 = 0
    public var d_name: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                        CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    public init() {}
}

public var DT_UNKNOWN: UInt8 { 0 }
public var DT_DIR: UInt8 { 4 }
public var DT_REG: UInt8 { 8 }
public var DT_LNK: UInt8 { 10 }
public var DT_SOCK: UInt8 { 12 }

public final class DIR {
    var handle: HANDLE?
    var pending: WIN32_FIND_DATAW?
    var entry = UnsafeMutablePointer<dirent>.allocate(capacity: 1)
    init(handle: HANDLE, first: WIN32_FIND_DATAW) {
        self.handle = handle
        self.pending = first
        entry.initialize(to: dirent())
    }
    deinit {
        if let handle { FindClose(handle) }
        entry.deinitialize(count: 1)
        entry.deallocate()
    }
}

public func opendir(_ path: UnsafePointer<CChar>!) -> UnsafeMutablePointer<DIR>? {
    guard let path else { errno = EFAULT; return nil }
    var p = String(cString: path)
    if !p.hasSuffix("/") && !p.hasSuffix("\\") { p += "/" }
    var data = WIN32_FIND_DATAW()
    let h = withWidePath(p + "*") { FindFirstFileW($0, &data) }
    guard let h, h != INVALID_HANDLE_VALUE else {
        let e = GetLastError()
        errno = e == ERROR_DIRECTORY ? ENOTDIR : errnoFromWin32(e)
        return nil
    }
    let d = UnsafeMutablePointer<DIR>.allocate(capacity: 1)
    d.initialize(to: DIR(handle: h, first: data))
    return d
}

public func readdir(_ d: UnsafeMutablePointer<DIR>!) -> UnsafeMutablePointer<dirent>? {
    guard let d, let h = d.pointee.handle, var data = d.pointee.pending else { return nil }
    let name = withUnsafePointer(to: &data.cFileName) {
        String(decodingCString: UnsafeRawPointer($0).assumingMemoryBound(to: WCHAR.self), as: UTF16.self)
    }
    var next = WIN32_FIND_DATAW()
    d.pointee.pending = FindNextFileW(h, &next) ? next : nil
    let e = d.pointee.entry
    e.pointee = dirent()
    let a = data.dwFileAttributes
    if a & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        e.pointee.d_type = data.dwReserved0 == 0x8000_0023 ? DT_SOCK : DT_LNK
    } else {
        e.pointee.d_type = a & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 ? DT_DIR : DT_REG
    }
    let bytes = Array(name.utf8.prefix(255))
    withUnsafeMutableBytes(of: &e.pointee.d_name) { b in
        b.copyBytes(from: bytes)
        b[bytes.count] = 0
    }
    return e
}

public func closedir(_ d: UnsafeMutablePointer<DIR>!) -> Int32 {
    guard let d else { return fail(EBADF) }
    d.deinitialize(count: 1)
    d.deallocate()
    return 0
}

/// opendir on the directory behind descriptor `fd` (its path from the
/// handle); the descriptor is closed, as fdopendir takes it over.
public func fdopendir(_ fd: Int32) -> UnsafeMutablePointer<DIR>? {
    guard let h = osHandle(fd) else { errno = EBADF; return nil }
    var buf = [WCHAR](repeating: 0, count: 32768)
    let n = GetFinalPathNameByHandleW(h, &buf, DWORD(buf.count), DWORD(FILE_NAME_NORMALIZED))
    guard n > 0, Int(n) < buf.count else { setErrnoFromWin32(); return nil }
    var path = String(decoding: buf.prefix(Int(n)), as: UTF16.self)
    if path.hasPrefix("\\\\?\\") { path = String(path.dropFirst(4)) }
    let d = path.withCString { opendir($0) }
    if d != nil { _ = close(fd) }
    return d
}
