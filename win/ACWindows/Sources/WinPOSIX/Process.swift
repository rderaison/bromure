// Processes, time, the environment and identity (see Core.swift).
import WinSDK
import CRT
import CWinPlatform

// MARK: Identity
//
// Windows accounts have SIDs, not uids. The server only compares a uid with
// its own (a peer is "the same user") or with 0 ("root"), so every uid here
// is one constant, never 0: the daemon runs as an ordinary user, and
// Windows' own checks (ACLs, the Hyper-V Administrators group) decide what
// it may do.

public let windowsUID: uid_t = 1000

public func getpid() -> pid_t { pid_t(bitPattern: GetCurrentProcessId()) }
public func getppid() -> pid_t { 0 }
public func getuid() -> uid_t { windowsUID }
public func geteuid() -> uid_t { windowsUID }
public func getgid() -> gid_t { windowsUID }
public func getegid() -> gid_t { windowsUID }
public func setsid() -> pid_t { getpid() }

private func currentUserName() -> String {
    var buf = [WCHAR](repeating: 0, count: 257)
    var n = DWORD(buf.count)
    guard GetUserNameW(&buf, &n) else { return "user" }
    return String(decoding: buf.prefix { $0 != 0 }, as: UTF16.self)
}

private func envString(_ name: String) -> String? {
    var buf = [WCHAR](repeating: 0, count: 32768)
    let n = withWidePath(name) { GetEnvironmentVariableW($0, &buf, DWORD(buf.count)) }
    guard n > 0 else { return nil }
    return String(decoding: buf.prefix(Int(n)), as: UTF16.self)
}

private let passwdEntry: UnsafeMutablePointer<passwd> = {
    let p = UnsafeMutablePointer<passwd>.allocate(capacity: 1)
    var e = passwd()
    e.pw_name = strdupUTF8(currentUserName())
    e.pw_passwd = strdupUTF8("x")
    e.pw_uid = windowsUID
    e.pw_gid = windowsUID
    e.pw_gecos = strdupUTF8("")
    e.pw_dir = strdupUTF8((envString("USERPROFILE") ?? "C:/Users/Default").replacingAll("\\", with: "/"))
    e.pw_shell = strdupUTF8(envString("ComSpec") ?? "C:/Windows/System32/cmd.exe")
    p.initialize(to: e)
    return p
}()

/// The current user, whatever the uid (there is only one).
public func getpwuid(_ uid: uid_t) -> UnsafeMutablePointer<passwd>? { passwdEntry }

/// The current user if `name` is theirs; no other account is visible.
public func getpwnam(_ name: UnsafePointer<CChar>!) -> UnsafeMutablePointer<passwd>? {
    guard let name else { return nil }
    return String(cString: name).lowercased() == currentUserName().lowercased() ? passwdEntry : nil
}

// MARK: Signals

// signal(), SIG_IGN, SIG_DFL: the CRT's. A signal the CRT doesn't know
// (SIGPIPE above all, which Windows never raises) makes its signal() fail
// with EINVAL instead of ending the process: CWinPlatform's start-up sets a
// quiet invalid-parameter handler (init.c).

/// kill: SIGKILL and SIGTERM end the process (TerminateProcess, exit code
/// 128 + the signal, as a shell reports it); signal 0 tests it exists.
/// Other signals have no Windows meaning: EINVAL.
public func kill(_ pid: pid_t, _ sig: Int32) -> Int32 {
    let access = DWORD(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION)
    guard let h = OpenProcess(access, false, DWORD(bitPattern: pid)) else {
        let e = GetLastError()
        return fail(e == ERROR_INVALID_PARAMETER ? ESRCH : errnoFromWin32(e))
    }
    defer { CloseHandle(h) }
    switch sig {
    case 0:
        var code: DWORD = 0
        if GetExitCodeProcess(h, &code), code != DWORD(STILL_ACTIVE) { return fail(ESRCH) }
        return 0
    case SIGKILL, SIGTERM, SIGINT, SIGHUP, SIGQUIT:
        guard TerminateProcess(h, UINT(128 + sig)) else { setErrnoFromWin32(); return -1 }
        return 0
    default:
        return fail(EINVAL)
    }
}

// MARK: Sleeping and clocks

public func usleep(_ us: useconds_t) -> Int32 {
    Sleep(DWORD(us / 1000) + (us % 1000 == 0 ? 0 : 1))
    return 0
}

public func sleep(_ s: UInt32) -> UInt32 {
    Sleep(DWORD(s) * 1000)
    return 0
}

public func nanosleep(_ req: UnsafePointer<timespec>!, _ rem: UnsafeMutablePointer<timespec>!) -> Int32 {
    guard let req else { return fail(EFAULT) }
    let ms = Int64(req.pointee.tv_sec) * 1000 + (Int64(req.pointee.tv_nsec) + 999_999) / 1_000_000
    Sleep(DWORD(clamping: ms))
    return 0
}

/// REALTIME: the system clock. MONOTONIC: the interrupt time without
/// sleep (Linux's monotonic stops in suspend). BOOTTIME: with sleep.
public func clock_gettime(_ clock: clockid_t, _ ts: UnsafeMutablePointer<timespec>!) -> Int32 {
    guard let ts else { return fail(EFAULT) }
    var t100: UInt64
    switch clock {
    case CLOCK_REALTIME:
        var ft = FILETIME()
        GetSystemTimePreciseAsFileTime(&ft)
        t100 = ((UInt64(ft.dwHighDateTime) << 32) | UInt64(ft.dwLowDateTime)) - 116_444_736_000_000_000
    case CLOCK_BOOTTIME:
        var it: ULONGLONG = 0
        QueryInterruptTimePrecise(&it)
        t100 = it
    case CLOCK_PROCESS_CPUTIME_ID:
        var c = FILETIME(), e = FILETIME(), k = FILETIME(), u = FILETIME()
        GetProcessTimes(GetCurrentProcess(), &c, &e, &k, &u)
        t100 = ((UInt64(k.dwHighDateTime) << 32) | UInt64(k.dwLowDateTime))
            + ((UInt64(u.dwHighDateTime) << 32) | UInt64(u.dwLowDateTime))
    default:
        var it: ULONGLONG = 0
        QueryUnbiasedInterruptTimePrecise(&it)
        t100 = it
    }
    ts.pointee.tv_sec = time_t(t100 / 10_000_000)
    ts.pointee.tv_nsec = Int32(t100 % 10_000_000) * 100
    return 0
}

public func gettimeofday(_ tv: UnsafeMutablePointer<timeval>!, _ tz: UnsafeMutableRawPointer!) -> Int32 {
    var ts = timespec()
    _ = clock_gettime(CLOCK_REALTIME, &ts)
    tv?.pointee.tv_sec = Int(ts.tv_sec)
    tv?.pointee.tv_usec = Int(ts.tv_nsec / 1000)
    return 0
}

// MARK: The environment

/// Both the CRT's table (getenv) and the process's (child processes,
/// Foundation's ProcessInfo).
public func setenv(_ name: UnsafePointer<CChar>!, _ value: UnsafePointer<CChar>!, _ overwrite: Int32) -> Int32 {
    guard let name, let value else { return fail(EINVAL) }
    if overwrite == 0, getenv(name) != nil { return 0 }
    let r = _putenv_s(name, value)
    guard r == 0 else { return fail(r) }
    _ = withWidePath(name) { n in withWidePath(value) { SetEnvironmentVariableW(n, $0) } }
    return 0
}

public func unsetenv(_ name: UnsafePointer<CChar>!) -> Int32 {
    guard let name else { return fail(EINVAL) }
    _ = _putenv_s(name, "")
    _ = withWidePath(name) { SetEnvironmentVariableW($0, nil) }
    return 0
}

// MARK: Randomness

public func getrandom(_ buf: UnsafeMutableRawPointer!, _ n: Int, _ flags: UInt32) -> Int {
    guard n > 0 else { return 0 }
    let st = BCryptGenRandom(nil, buf.assumingMemoryBound(to: UInt8.self), ULONG(clamping: n),
                             ULONG(BCRYPT_USE_SYSTEM_PREFERRED_RNG))
    return st >= 0 ? n : fail(EIO)
}

public func arc4random() -> UInt32 {
    var v: UInt32 = 0
    _ = getrandom(&v, 4, 0)
    return v
}

public func arc4random_buf(_ buf: UnsafeMutableRawPointer!, _ n: Int) { _ = getrandom(buf, n, 0) }

public func arc4random_uniform(_ bound: UInt32) -> UInt32 {
    guard bound > 1 else { return 0 }
    // Rejection sampling, as libbsd does: no modulo bias.
    let min = (0 &- bound) % bound
    while true {
        let r = arc4random()
        if r >= min { return r % bound }
    }
}

// MARK: System information

public func sysconf(_ name: Int32) -> Int {
    var si = SYSTEM_INFO()
    GetSystemInfo(&si)
    switch name {
    case _SC_NPROCESSORS_ONLN, _SC_NPROCESSORS_CONF: return Int(GetActiveProcessorCount(WORD(ALL_PROCESSOR_GROUPS)))
    case _SC_PAGESIZE: return Int(si.dwPageSize)
    case _SC_PHYS_PAGES:
        var m = MEMORYSTATUSEX()
        m.dwLength = DWORD(MemoryLayout<MEMORYSTATUSEX>.size)
        GlobalMemoryStatusEx(&m)
        return Int(m.ullTotalPhys / UInt64(si.dwPageSize))
    case _SC_OPEN_MAX: return 8192
    case _SC_CLK_TCK: return 100
    default: return fail(EINVAL)
    }
}

public func getrlimit(_ resource: Int32, _ r: UnsafeMutablePointer<rlimit>!) -> Int32 {
    guard let r else { return fail(EFAULT) }
    switch resource {
    case Int32(RLIMIT_NOFILE.rawValue): r.pointee = rlimit(rlim_cur: 8192, rlim_max: 8192)
    default: r.pointee = rlimit(rlim_cur: RLIM_INFINITY, rlim_max: RLIM_INFINITY)
    }
    return 0
}

public func setrlimit(_ resource: Int32, _ r: UnsafePointer<rlimit>!) -> Int32 {
    if resource == Int32(RLIMIT_NOFILE.rawValue) { _ = _setmaxstdio(8192) }
    return 0
}

/// sysname "Windows"; release is the build number (10.0.26200).
public func uname(_ u: UnsafeMutablePointer<utsname>!) -> Int32 {
    guard let u else { return fail(EFAULT) }
    u.pointee = utsname()
    var host = [CChar](repeating: 0, count: 65)
    _ = gethostname(&host, 64)
    u.pointee.nodename = host
    func put(_ s: String, _ into: inout [CChar]) {
        let b = Array(s.utf8.prefix(64))
        into = b.map { CChar(bitPattern: $0) } + [CChar](repeating: 0, count: 65 - b.count)
    }
    var v = OSVERSIONINFOW()
    v.dwOSVersionInfoSize = DWORD(MemoryLayout<OSVERSIONINFOW>.size)
    typealias RtlGetVersionFn = @convention(c) (UnsafeMutablePointer<OSVERSIONINFOW>) -> Int32
    if let ntdll = GetModuleHandleA("ntdll.dll"), let f = GetProcAddress(ntdll, "RtlGetVersion") {
        _ = unsafeBitCast(f, to: RtlGetVersionFn.self)(&v)
    }
    put("\(v.dwMajorVersion).\(v.dwMinorVersion).\(v.dwBuildNumber)", &u.pointee.release)
    put("Windows", &u.pointee.version)
    put("x86_64", &u.pointee.machine)
    withUnsafeMutableBytes(of: &u.pointee.sysname) { b in
        let s = Array("Windows".utf8)
        b.copyBytes(from: s)
        b[s.count] = 0
    }
    return 0
}

// MARK: What Windows doesn't have

/// fork/exec, waitpid on arbitrary children, splice, terminal ioctls: the
/// Windows server spawns through Foundation.Process (ChildProcess), so
/// these fail with ENOSYS if anything still reaches them.
public func waitpid(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>!, _ options: Int32) -> pid_t { fail(ENOSYS) }
public func execve(_ path: UnsafePointer<CChar>!, _ argv: UnsafePointer<UnsafeMutablePointer<CChar>?>!,
                   _ envp: UnsafePointer<UnsafeMutablePointer<CChar>?>!) -> Int32 { fail(ENOSYS) }
public func splice(_ fdIn: Int32, _ offIn: UnsafeMutablePointer<off_t>!, _ fdOut: Int32, _ offOut: UnsafeMutablePointer<off_t>!,
                   _ len: Int, _ flags: UInt32) -> Int { fail(ENOSYS) }
public func ioctl(_ fd: Int32, _ request: UInt) -> Int32 { fail(ENOSYS) }
