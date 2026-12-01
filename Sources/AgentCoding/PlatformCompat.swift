import Foundation
#if canImport(Darwin)
import Darwin
import Security
#elseif canImport(Glibc)
import Glibc
#endif

// Small platform differences behind one function each, so the code that
// needs them reads the same on Apple platforms and on Linux.

/// A raw Thread never drains its implicit autorelease pool on Apple
/// platforms: per-iteration work wraps itself in one. Elsewhere there is no
/// autorelease pool.
@inline(__always)
func threadAutoreleasepool<T>(_ body: () throws -> T) rethrows -> T {
#if canImport(ObjectiveC)
    try autoreleasepool(invoking: body)
#else
    try body()
#endif
}

/// An IPv4 TCP socket: SOCK_STREAM is an Int32 in Darwin, an enum in Glibc
/// (and in the Windows server's Glibc layer).
func tcpSocket() -> Int32 {
#if os(Linux) || os(Windows)
    socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
#else
    socket(AF_INET, SOCK_STREAM, 0)
#endif
}

/// BSD's sockaddr_in starts with its length; Linux's and Winsock's have no such field.
func setSockaddrLength(_ addr: inout sockaddr_in) {
#if !os(Linux) && !os(Windows)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
#endif
}

/// A copy-on-write clone of `src` at `dst` (APFS clonefile); -1 with errno
/// set when the filesystem can't, and the caller copies instead. Linux:
/// ENOTSUP, always (a FICLONE reflink could come later).
func cloneFile(_ src: String, _ dst: String) -> Int32 {
#if canImport(Darwin)
    clonefile(src, dst, 0)
#else
    errno = ENOTSUP
    return -1
#endif
}

/// A file's modification time from stat(2): `st_mtimespec` in Darwin,
/// `st_mtim` in Glibc.
func statModificationTime(_ st: stat) -> timespec {
#if canImport(Darwin)
    st.st_mtimespec
#else
    st.st_mtim
#endif
}

/// read(2), write(2), close(2) and a write-side shutdown(2), for a type whose
/// own `read`/`write`/`close` members shadow the C ones (Darwin.close in
/// Darwin, Glibc.close in Glibc).
func fdRead(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int) -> Int {
#if canImport(Darwin)
    Darwin.read(fd, buf, count)
#else
    Glibc.read(fd, buf, count)
#endif
}

func fdWrite(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
#if canImport(Darwin)
    Darwin.write(fd, buf, count)
#else
    Glibc.write(fd, buf, count)
#endif
}

@discardableResult
func fdClose(_ fd: Int32) -> Int32 {
#if canImport(Darwin)
    Darwin.close(fd)
#else
    Glibc.close(fd)
#endif
}

/// A send that never blocks (and never raises SIGPIPE: MSG_NOSIGNAL on
/// Linux, fdNoSigPipe's SO_NOSIGPIPE on Darwin): EAGAIN when the socket's
/// buffer is full.
func fdSendNonBlocking(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
#if canImport(Darwin)
    send(fd, buf, count, MSG_DONTWAIT)
#else
    send(fd, buf, count, Int32(MSG_DONTWAIT | MSG_NOSIGNAL))
#endif
}

/// O_NONBLOCK on `fd` (a send on a full macOS socketpair blocks even with
/// MSG_DONTWAIT unless the descriptor itself is non-blocking).
func fdSetNonBlocking(_ fd: Int32) {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
}

/// A send to a closed peer fails with EPIPE instead of raising SIGPIPE
/// (Darwin's SO_NOSIGPIPE; Linux sends with MSG_NOSIGNAL instead). Not every
/// host ignores SIGPIPE: a test runner doesn't.
func fdNoSigPipe(_ fd: Int32) {
#if canImport(Darwin)
    var on: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
#endif
}

/// SO_SNDBUF raised to at least `bytes` (as far as the system allows).
func fdRaiseSendBuffer(_ fd: Int32, _ bytes: Int32) {
    var have: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    if getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &have, &len) == 0, have >= bytes { return }
    var want = bytes
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &want, socklen_t(MemoryLayout<Int32>.size))
}

/// Half-close: no more writes on `fd` (SHUT_WR is an Int32 in Darwin, an Int
/// in Glibc).
@discardableResult
func fdShutdownWrite(_ fd: Int32) -> Int32 {
#if canImport(Darwin)
    shutdown(fd, SHUT_WR)
#else
    shutdown(fd, Int32(SHUT_WR))
#endif
}

/// Both directions shut: a thread blocked reading `fd` wakes (with an EOF),
/// as a bare close(2) only guarantees on Darwin.
@discardableResult
func fdShutdownBoth(_ fd: Int32) -> Int32 {
#if canImport(Darwin)
    shutdown(fd, SHUT_RDWR)
#else
    shutdown(fd, Int32(SHUT_RDWR))
#endif
}

/// State behind a lock, with OSAllocatedUnfairLock's `withLock` shape, for
/// code that also builds where Apple's `os` module isn't there.
final class LockedState<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(initialState: State) { state = initialState }

    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&state)
    }
}

/// `n` bytes from the system's secure random source (a WebSocket frame's
/// mask key): Security's on Darwin, getrandom(2) through
/// SystemRandomNumberGenerator elsewhere.
func secureRandomBytes(_ n: Int) -> [UInt8] {
#if canImport(Darwin)
    var key = [UInt8](repeating: 0, count: n)
    if SecRandomCopyBytes(kSecRandomDefault, n, &key) == errSecSuccess { return key }
    return (0..<n).map { _ in UInt8.random(in: 0...255) }
#else
    var g = SystemRandomNumberGenerator()
    return (0..<n).map { _ in UInt8.random(in: 0...255, using: &g) }
#endif
}

/// The performance cores (all of them where there's no such distinction):
/// how many threads a dense model pass may use.
func performanceCoreCount() -> Int32 {
#if canImport(Darwin)
    var perf: Int32 = 0
    var size = MemoryLayout<Int32>.size
    sysctlbyname("hw.perflevel0.physicalcpu", &perf, &size, nil, 0)
    return perf
#else
    return Int32(ProcessInfo.processInfo.activeProcessorCount)
#endif
}

/// A test run, which must never write the user's own files (their Security
/// Timeline, chat queue, keys): XCTest's bundle or configuration; Swift
/// Testing under `swift test` on Apple platforms, which runs in
/// swiftpm-testing-helper with no XCTest configuration and the .xctest
/// bundle loaded but not listed as a bundle (only as an image path); or
/// SwiftPM's test runner elsewhere (`<Package>-test-runner`, or an `.xctest`
/// executable), which loads no bundle.
func isTestRun() -> Bool {
    if Bundle.allBundles.contains(where: { $0.bundlePath.hasSuffix(".xctest") || $0.bundlePath.contains(".xctest/") })
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return true }
    let name = ProcessInfo.processInfo.processName
    if name == "swiftpm-testing-helper" || name.hasSuffix("-test-runner") || name.hasSuffix(".xctest") { return true }
    // The test bundle's image (swiftpm-testing-helper loads it with dlopen).
    return ProcessInfo.processInfo.arguments.contains { $0.contains(".xctest/") || $0.hasSuffix(".xctest") }
}

private let testRunDirectories = LockedTestRunDirectories()

/// A test run's own folder for `name` (its profiles, its keys): created once
/// per process with mkdtemp(3), so its path isn't predictable and nothing
/// else can have made it first.
func testRunDirectory(_ name: String) -> URL {
    testRunDirectories.directory(name)
}

private final class LockedTestRunDirectories: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [String: URL] = [:]

    func directory(_ name: String) -> URL {
        lock.lock(); defer { lock.unlock() }
        if let u = made[name] { return u }
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("bromure-test-\(name)-XXXXXX").path.utf8CString)
        let url: URL = template.withUnsafeMutableBufferPointer { buf in
            guard let p = mkdtemp(buf.baseAddress!) else {
                // No unique folder: one under a fresh UUID instead.
                return FileManager.default.temporaryDirectory.appendingPathComponent("bromure-test-\(name)-\(UUID().uuidString)")
            }
            return URL(fileURLWithPath: String(cString: p), isDirectory: true)
        }
        made[name] = url
        return url
    }
}

/// `body` inside an autorelease pool where there is one (Darwin's
/// Objective-C runtime); elsewhere nothing is autoreleased, so it just runs.
func withAutoreleasePool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}
