// Strings, accounts, ioctl and terminals, for the POSIX layer (Core.swift).
import CRT
import CWinPlatform
import WinSDK

// MARK: Strings, accounts, descriptors

public func strdup(_ s: UnsafePointer<CChar>!) -> UnsafeMutablePointer<CChar>! {
    guard let s else { return nil }
    return _strdup(s)
}

public func getdtablesize() -> Int32 { 8192 }

/// The reentrant lookups: the current user's entry (the only account
/// visible), its strings copied into the caller's buffer.
public func getpwnam_r(_ name: UnsafePointer<CChar>!, _ pwd: UnsafeMutablePointer<passwd>!,
                       _ buf: UnsafeMutablePointer<CChar>!, _ buflen: Int,
                       _ result: UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>!) -> Int32 {
    guard let found = getpwnam(name) else { result?.pointee = nil; return 0 }
    return copyPasswd(found, pwd, buf, buflen, result)
}

public func getpwuid_r(_ uid: uid_t, _ pwd: UnsafeMutablePointer<passwd>!,
                       _ buf: UnsafeMutablePointer<CChar>!, _ buflen: Int,
                       _ result: UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>!) -> Int32 {
    guard let found = getpwuid(uid) else { result?.pointee = nil; return 0 }
    return copyPasswd(found, pwd, buf, buflen, result)
}

private func copyPasswd(_ from: UnsafeMutablePointer<passwd>, _ pwd: UnsafeMutablePointer<passwd>,
                        _ buf: UnsafeMutablePointer<CChar>, _ buflen: Int,
                        _ result: UnsafeMutablePointer<UnsafeMutablePointer<passwd>?>?) -> Int32 {
    var used = 0
    var failed = false
    func put(_ p: UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
        guard let p else { return nil }
        let n = strlen(p) + 1
        guard used + n <= buflen else { failed = true; return nil }
        let dst = buf + used
        memcpy(dst, p, n)
        used += n
        return dst
    }
    var e = from.pointee
    e.pw_name = put(from.pointee.pw_name)
    e.pw_passwd = put(from.pointee.pw_passwd)
    e.pw_gecos = put(from.pointee.pw_gecos)
    e.pw_dir = put(from.pointee.pw_dir)
    e.pw_shell = put(from.pointee.pw_shell)
    guard !failed else { result?.pointee = nil; return ERANGE }
    pwd.pointee = e
    result?.pointee = pwd
    return 0
}

// MARK: ioctl: the window size, FICLONE

private func consoleHandle(_ fd: Int32) -> HANDLE? {
    guard let h = osHandle(fd), GetFileType(h) == DWORD(FILE_TYPE_CHAR) else { return nil }
    return h
}

/// TIOCGWINSZ on the console: its window's size. TIOCSWINSZ: accepted (a
/// console's size is the user's). Anything else: ENOSYS.
public func ioctl(_ fd: Int32, _ request: UInt, _ arg: UnsafeMutableRawPointer!) -> Int32 {
    switch Int32(truncatingIfNeeded: request) {
    case TIOCGWINSZ:
        guard let arg else { return fail(EFAULT) }
        guard let h = consoleHandle(fd) else { return fail(ENOTTY) }
        var info = CONSOLE_SCREEN_BUFFER_INFO()
        guard GetConsoleScreenBufferInfo(h, &info) else { return fail(ENOTTY) }
        var ws = winsize()
        ws.ws_col = UInt16(clamping: Int(info.srWindow.Right) - Int(info.srWindow.Left) + 1)
        ws.ws_row = UInt16(clamping: Int(info.srWindow.Bottom) - Int(info.srWindow.Top) + 1)
        arg.storeBytes(of: ws, as: winsize.self)
        return 0
    case TIOCSWINSZ:
        return consoleHandle(fd) == nil ? fail(ENOTTY) : 0
    default:
        return fail(ENOSYS)
    }
}

/// FICLONE (fd gets a reflink of src): ReFS block cloning
/// (FSCTL_DUPLICATE_EXTENTS_TO_FILE; a Dev Drive has it). EOPNOTSUPP
/// elsewhere (NTFS), and the caller copies, as on a Linux filesystem
/// without reflinks.
public func ioctl(_ fd: Int32, _ request: UInt, _ src: Int32) -> Int32 {
    guard Int32(truncatingIfNeeded: request) == FICLONE else { return fail(ENOSYS) }
    guard let dst = osHandle(fd), let from = osHandle(src) else { return fail(EBADF) }
    var size = LARGE_INTEGER()
    guard GetFileSizeEx(from, &size) else { setErrnoFromWin32(); return -1 }
    var info = FILE_END_OF_FILE_INFO()
    info.EndOfFile = size
    guard SetFileInformationByHandle(dst, FileEndOfFileInfo, &info, DWORD(MemoryLayout<FILE_END_OF_FILE_INFO>.size)) else {
        setErrnoFromWin32()
        return -1
    }
    // Whole clusters (64 KiB covers ReFS's 4 KiB and 64 KiB clusters).
    let cluster: Int64 = 64 * 1024
    var d = DUPLICATE_EXTENTS_DATA()
    d.FileHandle = from
    d.SourceFileOffset.QuadPart = 0
    d.TargetFileOffset.QuadPart = 0
    d.ByteCount.QuadPart = (size.QuadPart + cluster - 1) / cluster * cluster
    var got: DWORD = 0
    guard DeviceIoControl(dst, DWORD(0x98344) /* FSCTL_DUPLICATE_EXTENTS_TO_FILE */, &d,
                          DWORD(MemoryLayout<DUPLICATE_EXTENTS_DATA>.size), nil, 0, &got, nil) else {
        let e = GetLastError()
        return fail(e == ERROR_INVALID_FUNCTION || e == ERROR_NOT_SUPPORTED ? EOPNOTSUPP : errnoFromWin32(e))
    }
    return 0
}

// MARK: Terminals over the console

public func tcgetattr(_ fd: Int32, _ t: UnsafeMutablePointer<termios>!) -> Int32 {
    guard let t else { return fail(EFAULT) }
    guard let h = consoleHandle(fd) else { return fail(ENOTTY) }
    var mode: DWORD = 0
    guard GetConsoleMode(h, &mode) else { return fail(ENOTTY) }
    var r = termios()
    r.consoleIn = mode
    if let out = consoleHandle(1) {
        var m: DWORD = 0
        if GetConsoleMode(out, &m) { r.consoleOut = m }
    }
    if mode & DWORD(ENABLE_ECHO_INPUT) != 0 { r.c_lflag |= ECHO }
    if mode & DWORD(ENABLE_LINE_INPUT) != 0 { r.c_lflag |= ICANON }
    if mode & DWORD(ENABLE_PROCESSED_INPUT) != 0 { r.c_lflag |= ISIG }
    t.pointee = r
    return 0
}

/// Raw input: no echo, no line editing, no Ctrl-C processing, VT input
/// sequences (arrow keys arrive as ESC [ A, as from a Unix terminal), and
/// VT processing of the output. tcsetattr with the struct tcgetattr filled
/// restores the modes it read.
public func cfmakeraw(_ t: UnsafeMutablePointer<termios>!) {
    guard let t else { return }
    t.pointee.c_lflag &= ~(ECHO | ICANON | ISIG)
    t.pointee.raw = true
}

public func tcsetattr(_ fd: Int32, _ actions: Int32, _ t: UnsafePointer<termios>!) -> Int32 {
    guard let t else { return fail(EFAULT) }
    guard let h = consoleHandle(fd) else { return fail(ENOTTY) }
    var mode = t.pointee.consoleIn
    if t.pointee.raw {
        mode &= ~DWORD(ENABLE_ECHO_INPUT | ENABLE_LINE_INPUT | ENABLE_PROCESSED_INPUT)
        mode |= DWORD(ENABLE_VIRTUAL_TERMINAL_INPUT)
    }
    guard SetConsoleMode(h, mode) else { return fail(ENOTTY) }
    if let out = consoleHandle(1) {
        let outMode = t.pointee.raw
            ? t.pointee.consoleOut | DWORD(ENABLE_VIRTUAL_TERMINAL_PROCESSING | ENABLE_PROCESSED_OUTPUT)
            : t.pointee.consoleOut
        if outMode != 0 { _ = SetConsoleMode(out, outMode) }
    }
    return 0
}

/// No fork, so no forkpty: the PTY child is spawned with ConPTY instead
/// (ACWindows' PseudoConsole); this only fails.
public func forkpty(_ amaster: UnsafeMutablePointer<Int32>!, _ name: UnsafeMutablePointer<CChar>!,
                    _ termp: UnsafePointer<termios>!, _ winp: UnsafePointer<winsize>!) -> pid_t { fail(ENOSYS) }
