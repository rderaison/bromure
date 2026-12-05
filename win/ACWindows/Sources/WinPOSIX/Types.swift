// Glibc's types and constants, for the POSIX layer (Core.swift).
//
// Values: what goes to Winsock unchanged (address families, socket
// options, SHUT_*) keeps Windows' value; what Linux has and Windows doesn't
// (SOCK_CLOEXEC, O_NONBLOCK, MSG_DONTWAIT, poll's bits, S_IF*) keeps Linux's
// value and is translated here. Types are Linux's widths where shared code
// does arithmetic with them (mode_t, off_t, ssize_t).
import WinSDK
import CRT
import CWinPlatform
@_exported import CGlibcTypes

// MARK: Integer types

public typealias mode_t = UInt32
public typealias pid_t = Int32
public typealias uid_t = UInt32
public typealias gid_t = UInt32
public typealias off_t = Int64
public typealias ssize_t = Int
public typealias nfds_t = UInt
public typealias sa_family_t = UInt16
public typealias in_addr_t = UInt32
public typealias in_port_t = UInt16
public typealias socklen_t = UInt32
public typealias useconds_t = UInt32
public typealias clockid_t = Int32
public typealias rlim_t = UInt64
public typealias blksize_t = Int64
public typealias blkcnt_t = Int64
public typealias ino_t = UInt64
public typealias dev_t = UInt64
public typealias nlink_t = UInt64

// MARK: Socket address types (Winsock's)

public typealias sockaddr = WinSDK.sockaddr
public typealias sockaddr_in = WinSDK.sockaddr_in
public typealias sockaddr_in6 = WinSDK.sockaddr_in6
public typealias sockaddr_storage = WinSDK.sockaddr_storage
public typealias in_addr = WinSDK.in_addr
public typealias in6_addr = WinSDK.in6_addr
public typealias linger = WinSDK.linger

/// Linux's `s_addr` (Winsock's is in a union).
extension WinSDK.in_addr {
    public var s_addr: in_addr_t {
        get { S_un.S_addr }
        set { S_un.S_addr = newValue }
    }
    public init(s_addr: in_addr_t) {
        self.init()
        self.S_un.S_addr = s_addr
    }
}

/// Linux's `__u6_addr` accessors on in6_addr (Winsock's is `u.Byte`).
extension WinSDK.in6_addr {
    /// The 16 address bytes.
    public var s6_addr: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                         UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) {
        get { u.Byte }
        set { u.Byte = newValue }
    }
}

/// AF_UNIX's address (afunix.h; Windows 10 1803+ has AF_UNIX streams).
public typealias sockaddr_un = BROMURE_SOCKADDR_UN
extension BROMURE_SOCKADDR_UN {
    public var sun_path_capacity: Int { Int(BROMURE_UNIX_PATH_MAX) }
}

/// Linux's vsock address: AF_VSOCK has no host side on Windows (HvSocket
/// replaces it, ACWindows), but the type is part of shared signatures.
public struct sockaddr_vm {
    public var svm_family: sa_family_t = 0
    public var svm_reserved1: UInt16 = 0
    public var svm_port: UInt32 = 0
    public var svm_cid: UInt32 = 0
    public var svm_zero: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    public init() {}
}

/// Linux's `struct addrinfo` (ai_addrlen a socklen_t; Winsock's is a size_t).
public struct addrinfo {
    public var ai_flags: Int32 = 0
    public var ai_family: Int32 = 0
    public var ai_socktype: Int32 = 0
    public var ai_protocol: Int32 = 0
    public var ai_addrlen: socklen_t = 0
    public var ai_addr: UnsafeMutablePointer<sockaddr>! = nil
    public var ai_canonname: UnsafeMutablePointer<CChar>! = nil
    public var ai_next: UnsafeMutablePointer<addrinfo>! = nil
    public init() {}
    public init(ai_flags: Int32, ai_family: Int32, ai_socktype: Int32, ai_protocol: Int32, ai_addrlen: socklen_t,
                ai_addr: UnsafeMutablePointer<sockaddr>?, ai_canonname: UnsafeMutablePointer<CChar>?,
                ai_next: UnsafeMutablePointer<addrinfo>?) {
        self.ai_flags = ai_flags; self.ai_family = ai_family; self.ai_socktype = ai_socktype
        self.ai_protocol = ai_protocol; self.ai_addrlen = ai_addrlen; self.ai_addr = ai_addr
        self.ai_canonname = ai_canonname; self.ai_next = ai_next
    }
}

/// Linux's `struct timeval` (both fields Int; Winsock's are 32-bit):
/// setsockopt/getsockopt translate it for SO_RCVTIMEO / SO_SNDTIMEO.
public struct timeval {
    public var tv_sec: Int = 0
    public var tv_usec: Int = 0
    public init() {}
    public init(tv_sec: Int, tv_usec: Int) { self.tv_sec = tv_sec; self.tv_usec = tv_usec }
}

public struct iovec {
    public var iov_base: UnsafeMutableRawPointer?
    public var iov_len: Int
    public init() { iov_base = nil; iov_len = 0 }
    public init(iov_base: UnsafeMutableRawPointer?, iov_len: Int) {
        self.iov_base = iov_base
        self.iov_len = iov_len
    }
}

public struct pollfd {
    public var fd: Int32
    public var events: Int16
    public var revents: Int16
    public init() { fd = -1; events = 0; revents = 0 }
    public init(fd: Int32, events: Int16, revents: Int16) {
        self.fd = fd
        self.events = events
        self.revents = revents
    }
}

// MARK: Address families, socket types and options

public var AF_UNSPEC: Int32 { WinSDK.AF_UNSPEC }
public var AF_UNIX: Int32 { 1 }
public var AF_LOCAL: Int32 { 1 }
public var AF_INET: Int32 { WinSDK.AF_INET }
public var AF_INET6: Int32 { WinSDK.AF_INET6 }
/// Linux's value; socket() fails with EAFNOSUPPORT (HvSocket instead).
public var AF_VSOCK: Int32 { 40 }
public var AF_PACKET: Int32 { 17 }
public var AF_NETLINK: Int32 { 16 }
public var PF_INET: Int32 { AF_INET }
public var PF_INET6: Int32 { AF_INET6 }
public var PF_UNIX: Int32 { AF_UNIX }

/// Glibc imports the socket types as an enum (`Int32(SOCK_STREAM.rawValue)`
/// in the shared sources); so do we.
public struct __socket_type: RawRepresentable, Equatable, Sendable {
    public var rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public init(_ rawValue: UInt32) { self.rawValue = rawValue }
}
public var SOCK_STREAM: __socket_type { __socket_type(1) }
public var SOCK_DGRAM: __socket_type { __socket_type(2) }
public var SOCK_RAW: __socket_type { __socket_type(3) }
public var SOCK_SEQPACKET: __socket_type { __socket_type(5) }
/// Linux's type flags, stripped by socket()/accept4().
public var SOCK_NONBLOCK: __socket_type { __socket_type(0o4000) }
public var SOCK_CLOEXEC: __socket_type { __socket_type(0o2000000) }

public var SOL_SOCKET: Int32 { WinSDK.SOL_SOCKET }
public var SO_REUSEADDR: Int32 { WinSDK.SO_REUSEADDR }
public var SO_KEEPALIVE: Int32 { WinSDK.SO_KEEPALIVE }
public var SO_BROADCAST: Int32 { WinSDK.SO_BROADCAST }
public var SO_LINGER: Int32 { WinSDK.SO_LINGER }
public var SO_SNDBUF: Int32 { WinSDK.SO_SNDBUF }
public var SO_RCVBUF: Int32 { WinSDK.SO_RCVBUF }
public var SO_SNDTIMEO: Int32 { WinSDK.SO_SNDTIMEO }
public var SO_RCVTIMEO: Int32 { WinSDK.SO_RCVTIMEO }
public var SO_ERROR: Int32 { WinSDK.SO_ERROR }
public var SO_TYPE: Int32 { WinSDK.SO_TYPE }
public var SO_ACCEPTCONN: Int32 { WinSDK.SO_ACCEPTCONN }
/// Linux has SO_REUSEPORT; Windows' SO_REUSEADDR already allows sharing.
public var SO_REUSEPORT: Int32 { 0x7F00 }
/// Darwin's; no signals on Windows, accepted and ignored.
public var SO_NOSIGPIPE: Int32 { 0x7F01 }
/// Linux's peer credentials: answered from SIO_AF_UNIX_GETPEERPID on
/// AF_UNIX sockets (pid; uid/gid are the current user's).
public var SO_PEERCRED: Int32 { 0x7F02 }
public var SO_BINDTODEVICE: Int32 { 0x7F03 }

public var IPPROTO_IP: Int32 { 0 }
public var IPPROTO_TCP: Int32 { 6 }
public var IPPROTO_UDP: Int32 { 17 }
public var IPPROTO_IPV6: Int32 { 41 }
public var IPPROTO_ICMP: Int32 { 1 }
public var IP_TOS: Int32 { 3 }
public var IP_TTL: Int32 { 4 }
public var IPV6_V6ONLY: Int32 { 27 }
public var TCP_NODELAY: Int32 { 1 }
/// Windows' TCP_KEEPALIVE is Linux's TCP_KEEPIDLE (seconds idle).
public var TCP_KEEPIDLE: Int32 { 3 }
public var TCP_KEEPALIVE: Int32 { 3 }
public var TCP_KEEPCNT: Int32 { 16 }
public var TCP_KEEPINTVL: Int32 { 17 }
/// Linux's (milliseconds); mapped to TCP_MAXRT (seconds).
public var TCP_USER_TIMEOUT: Int32 { 0x7F10 }
/// Darwin's; accepted and ignored.
public var TCP_RXT_CONNDROPTIME: Int32 { 0x7F11 }

/// No SIGPIPE on Windows: a send to a closed peer fails with EPIPE anyway.
public var MSG_NOSIGNAL: Int32 { 0 }
public var MSG_PEEK: Int32 { WinSDK.MSG_PEEK }
public var MSG_OOB: Int32 { WinSDK.MSG_OOB }
public var MSG_WAITALL: Int32 { WinSDK.MSG_WAITALL }
/// Linux's value: this one call doesn't block (send/recv poll first).
public var MSG_DONTWAIT: Int32 { 0x40 }
public var MSG_CMSG_CLOEXEC: Int32 { 0 }
public var MSG_TRUNC: Int32 { 0x20 }

/// An enum in Glibc, so Int (callers convert: `Int32(SHUT_WR)`).
public var SHUT_RD: Int { 0 }
public var SHUT_WR: Int { 1 }
public var SHUT_RDWR: Int { 2 }

public var INADDR_ANY: in_addr_t { 0 }
public var INADDR_LOOPBACK: in_addr_t { 0x7F00_0001 }
public var INADDR_BROADCAST: in_addr_t { 0xFFFF_FFFF }
public var INADDR_NONE: in_addr_t { 0xFFFF_FFFF }
public var INET_ADDRSTRLEN: Int32 { 16 }
public var INET6_ADDRSTRLEN: Int32 { 46 }

public var AI_PASSIVE: Int32 { WinSDK.AI_PASSIVE }
public var AI_CANONNAME: Int32 { WinSDK.AI_CANONNAME }
public var AI_NUMERICHOST: Int32 { WinSDK.AI_NUMERICHOST }
public var AI_NUMERICSERV: Int32 { WinSDK.AI_NUMERICSERV }
public var AI_ADDRCONFIG: Int32 { WinSDK.AI_ADDRCONFIG }
public var AI_V4MAPPED: Int32 { WinSDK.AI_V4MAPPED }
public var AI_ALL: Int32 { WinSDK.AI_ALL }
public var NI_NUMERICHOST: Int32 { WinSDK.NI_NUMERICHOST }
public var NI_NUMERICSERV: Int32 { WinSDK.NI_NUMERICSERV }
public var NI_NAMEREQD: Int32 { WinSDK.NI_NAMEREQD }
public var NI_MAXHOST: Int32 { 1025 }
public var NI_MAXSERV: Int32 { 32 }
public var EAI_NONAME: Int32 { WinSDK.EAI_NONAME }
public var EAI_AGAIN: Int32 { WinSDK.EAI_AGAIN }
public var EAI_FAIL: Int32 { WinSDK.EAI_FAIL }

public var IFF_UP: UInt32 { 0x1 }
public var IFF_BROADCAST: UInt32 { 0x2 }
public var IFF_LOOPBACK: UInt32 { 0x8 }
public var IFF_POINTOPOINT: UInt32 { 0x10 }
public var IFF_RUNNING: UInt32 { 0x40 }
public var IFF_MULTICAST: UInt32 { 0x1000 }
public var IF_NAMESIZE: Int32 { 16 }

// MARK: poll (Linux's bits, Int32 as Glibc imports them; Sockets translates to WSAPoll's)

public var POLLIN: Int32 { 0x001 }
public var POLLPRI: Int32 { 0x002 }
public var POLLOUT: Int32 { 0x004 }
public var POLLERR: Int32 { 0x008 }
public var POLLHUP: Int32 { 0x010 }
public var POLLNVAL: Int32 { 0x020 }
public var POLLRDNORM: Int32 { 0x040 }
public var POLLWRNORM: Int32 { 0x100 }
public var POLLRDHUP: Int32 { 0x2000 }

// MARK: open / fcntl
//
// The CRT's flag values where it has the flag (they're passed to _wsopen_s);
// Linux-only flags take bits the CRT doesn't use and are stripped.

public var O_RDONLY: Int32 { 0x0000 }
public var O_WRONLY: Int32 { 0x0001 }
public var O_RDWR: Int32 { 0x0002 }
public var O_ACCMODE: Int32 { 0x0003 }
public var O_APPEND: Int32 { 0x0008 }
public var O_CREAT: Int32 { 0x0100 }
public var O_TRUNC: Int32 { 0x0200 }
public var O_EXCL: Int32 { 0x0400 }
/// _O_NOINHERIT: children don't get it.
public var O_CLOEXEC: Int32 { 0x0080 }
public var O_NOFOLLOW: Int32 { 0x0100_0000 }
public var O_DIRECTORY: Int32 { 0x0200_0000 }
public var O_PATH: Int32 { 0x0400_0000 }
public var O_NONBLOCK: Int32 { 0x0800_0000 }
public var O_NOCTTY: Int32 { 0x1000_0000 }
public var O_SYNC: Int32 { 0x2000_0000 }
public var O_DSYNC: Int32 { 0x2000_0000 }
public var O_NDELAY: Int32 { O_NONBLOCK }
let linuxOnlyOpenFlags: Int32 = 0x0100_0000 | 0x0200_0000 | 0x0400_0000 | 0x0800_0000 | 0x1000_0000 | 0x2000_0000

public var F_DUPFD: Int32 { 0 }
public var F_GETFD: Int32 { 1 }
public var F_SETFD: Int32 { 2 }
public var F_GETFL: Int32 { 3 }
public var F_SETFL: Int32 { 4 }
public var F_DUPFD_CLOEXEC: Int32 { 1030 }
public var FD_CLOEXEC: Int32 { 1 }
public var AT_FDCWD: Int32 { -100 }
public var AT_REMOVEDIR: Int32 { 0x200 }
public var AT_SYMLINK_NOFOLLOW: Int32 { 0x100 }

// SEEK_*: the CRT's (the same values).

public var F_OK: Int32 { 0 }
public var X_OK: Int32 { 1 }
public var W_OK: Int32 { 2 }
public var R_OK: Int32 { 4 }

public var LOCK_SH: Int32 { 1 }
public var LOCK_EX: Int32 { 2 }
public var LOCK_NB: Int32 { 4 }
public var LOCK_UN: Int32 { 8 }

// MARK: File modes (Linux's values, as mode_t like Swift's Glibc overlay)

public var S_IFMT: mode_t { 0o170000 }
public var S_IFSOCK: mode_t { 0o140000 }
public var S_IFLNK: mode_t { 0o120000 }
public var S_IFREG: mode_t { 0o100000 }
public var S_IFBLK: mode_t { 0o060000 }
public var S_IFDIR: mode_t { 0o040000 }
public var S_IFCHR: mode_t { 0o020000 }
public var S_IFIFO: mode_t { 0o010000 }
public var S_ISUID: mode_t { 0o4000 }
public var S_ISGID: mode_t { 0o2000 }
public var S_ISVTX: mode_t { 0o1000 }
public var S_IRWXU: mode_t { 0o700 }
public var S_IRUSR: mode_t { 0o400 }
public var S_IWUSR: mode_t { 0o200 }
public var S_IXUSR: mode_t { 0o100 }
public var S_IRWXG: mode_t { 0o070 }
public var S_IRGRP: mode_t { 0o040 }
public var S_IWGRP: mode_t { 0o020 }
public var S_IXGRP: mode_t { 0o010 }
public var S_IRWXO: mode_t { 0o007 }
public var S_IROTH: mode_t { 0o004 }
public var S_IWOTH: mode_t { 0o002 }
public var S_IXOTH: mode_t { 0o001 }

public func S_ISREG(_ m: mode_t) -> Bool { m & S_IFMT == S_IFREG }
public func S_ISDIR(_ m: mode_t) -> Bool { m & S_IFMT == S_IFDIR }
public func S_ISLNK(_ m: mode_t) -> Bool { m & S_IFMT == S_IFLNK }
public func S_ISSOCK(_ m: mode_t) -> Bool { m & S_IFMT == S_IFSOCK }
public func S_ISFIFO(_ m: mode_t) -> Bool { m & S_IFMT == S_IFIFO }
public func S_ISCHR(_ m: mode_t) -> Bool { m & S_IFMT == S_IFCHR }

/// Linux's `struct stat` (CGlibcTypes): the old names for its times.
extension stat {
    public var st_atime: Int { Int(st_atim.tv_sec) }
    public var st_mtime: Int { Int(st_mtim.tv_sec) }
    public var st_ctime: Int { Int(st_ctim.tv_sec) }
}

// MARK: Signals (Linux's numbers; SIGINT, SIGILL, SIGFPE, SIGSEGV, SIGTERM and SIGABRT are the CRT's)

public var SIGHUP: Int32 { 1 }
public var SIGQUIT: Int32 { 3 }
public var SIGTRAP: Int32 { 5 }
public var SIGBUS: Int32 { 7 }
public var SIGKILL: Int32 { 9 }
public var SIGUSR1: Int32 { 10 }
public var SIGUSR2: Int32 { 12 }
public var SIGPIPE: Int32 { 13 }
public var SIGALRM: Int32 { 14 }
public var SIGCHLD: Int32 { 17 }
public var SIGCONT: Int32 { 18 }
public var SIGSTOP: Int32 { 19 }
public var SIGTSTP: Int32 { 20 }
public var SIGWINCH: Int32 { 28 }

// MARK: Clocks, limits, misc

public var CLOCK_REALTIME: clockid_t { 0 }
public var CLOCK_MONOTONIC: clockid_t { 1 }
public var CLOCK_PROCESS_CPUTIME_ID: clockid_t { 2 }
public var CLOCK_MONOTONIC_RAW: clockid_t { 4 }
public var CLOCK_BOOTTIME: clockid_t { 7 }

/// An enum in Glibc (`Int32(RLIMIT_NOFILE.rawValue)`).
public struct __rlimit_resource: RawRepresentable, Equatable, Sendable {
    public var rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
}
public var RLIMIT_NOFILE: __rlimit_resource { __rlimit_resource(rawValue: 7) }
public var RLIMIT_CORE: __rlimit_resource { __rlimit_resource(rawValue: 4) }
public var RLIM_INFINITY: rlim_t { ~0 }
public struct rlimit {
    public var rlim_cur: rlim_t = 0
    public var rlim_max: rlim_t = 0
    public init() {}
    public init(rlim_cur: rlim_t, rlim_max: rlim_t) { self.rlim_cur = rlim_cur; self.rlim_max = rlim_max }
}

public var _SC_NPROCESSORS_ONLN: Int32 { 84 }
public var _SC_NPROCESSORS_CONF: Int32 { 83 }
public var _SC_PAGESIZE: Int32 { 30 }
public var _SC_PAGE_SIZE: Int32 { 30 }
public var _SC_PHYS_PAGES: Int32 { 85 }
public var _SC_OPEN_MAX: Int32 { 4 }
public var _SC_CLK_TCK: Int32 { 2 }

public var PATH_MAX: Int32 { 4096 }
// STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO: the CRT's.
public var _SC_GETPW_R_SIZE_MAX: Int32 { 70 }

public var WNOHANG: Int32 { 1 }

/// Linux's `struct passwd`: Windows accounts have no uid/gid or shell.
public struct passwd {
    public var pw_name: UnsafeMutablePointer<CChar>!
    public var pw_passwd: UnsafeMutablePointer<CChar>!
    public var pw_uid: uid_t = 0
    public var pw_gid: gid_t = 0
    public var pw_gecos: UnsafeMutablePointer<CChar>!
    public var pw_dir: UnsafeMutablePointer<CChar>!
    public var pw_shell: UnsafeMutablePointer<CChar>!
    public init() {}
}

// MARK: Terminals (Linux's shapes; Process.swift maps them to the console)

public struct winsize {
    public var ws_row: UInt16 = 0
    public var ws_col: UInt16 = 0
    public var ws_xpixel: UInt16 = 0
    public var ws_ypixel: UInt16 = 0
    public init() {}
    public init(ws_row: UInt16, ws_col: UInt16, ws_xpixel: UInt16, ws_ypixel: UInt16) {
        self.ws_row = ws_row; self.ws_col = ws_col; self.ws_xpixel = ws_xpixel; self.ws_ypixel = ws_ypixel
    }
}
public var TIOCGWINSZ: Int32 { 0x5413 }
public var TIOCSWINSZ: Int32 { 0x5414 }
/// Linux's FICLONE: a reflink (ReFS block cloning here).
public var FICLONE: Int32 { 0x4004_9409 }

public typealias tcflag_t = UInt32
public typealias cc_t = UInt8
public typealias speed_t = UInt32
public struct termios {
    public var c_iflag: tcflag_t = 0
    public var c_oflag: tcflag_t = 0
    public var c_cflag: tcflag_t = 0
    public var c_lflag: tcflag_t = 0
    public var c_line: cc_t = 0
    public var c_cc: (cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t,
                      cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t, cc_t)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    public var c_ispeed: speed_t = 0
    public var c_ospeed: speed_t = 0
    /// The console modes this was read from (tcgetattr), restored by tcsetattr.
    var consoleIn: UInt32 = 0
    var consoleOut: UInt32 = 0
    var raw = false
    public init() {}
}
public var TCSANOW: Int32 { 0 }
public var TCSADRAIN: Int32 { 1 }
public var TCSAFLUSH: Int32 { 2 }
public var ECHO: tcflag_t { 0o10 }
public var ICANON: tcflag_t { 0o2 }
public var ISIG: tcflag_t { 0o1 }

/// `uname`'s answer.
public struct utsname {
    public var sysname: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                         CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    public var nodename = [CChar](repeating: 0, count: 65)
    public var release = [CChar](repeating: 0, count: 65)
    public var version = [CChar](repeating: 0, count: 65)
    public var machine = [CChar](repeating: 0, count: 65)
    public init() {}
}

/// Linux's interface list entry (getifaddrs).
public struct ifaddrs {
    public var ifa_next: UnsafeMutablePointer<ifaddrs>?
    public var ifa_name: UnsafeMutablePointer<CChar>!
    public var ifa_flags: UInt32
    public var ifa_addr: UnsafeMutablePointer<sockaddr>!
    public var ifa_netmask: UnsafeMutablePointer<sockaddr>!
    public var ifa_dstaddr: UnsafeMutablePointer<sockaddr>?
    public var ifa_data: UnsafeMutableRawPointer?
}

// The socket type flags as the integers socket() takes.
let sockStream: Int32 = 1
let sockNonBlock: Int32 = 0o4000
let sockCloexec: Int32 = 0o2000000
