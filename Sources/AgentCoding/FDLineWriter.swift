import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Writes to a guest's (or a client's) socket off the main thread.
///
/// The bridges read their connections on the main queue, and used to write
/// replies there too, with a blocking write(2): a guest that stopped reading
/// (a stalled shim, a paused VM, a full vsock buffer) froze the whole app in
/// that write. Here each connection gets a serial queue of its own; the main
/// thread only enqueues. A write that makes no progress for `stallTimeout`
/// gets the socket shut down, which ends it (and the connection: its reader
/// sees the EOF), and so does more than `maxQueued` bytes waiting.
///
/// The fd stays open while the queue may still write to it: `close(then:)`
/// shuts the socket (waking a blocked write), lets the queue drain, and only
/// then runs the caller's close on the main queue, so a later write can never
/// land on a reused descriptor.
final class FDLineWriter: @unchecked Sendable {
    static let defaultStallTimeout: TimeInterval = 30
    static let defaultMaxQueued = 64 << 20

    private let fd: Int32
    /// What closes the fd when it goes (a VZVirtioSocketConnection): kept
    /// until the writer is done with the fd.
    private var owner: AnyObject?
    private let queue: DispatchQueue
    private let stallTimeout: TimeInterval
    private let maxQueued: Int
    private let onFailure: @MainActor () -> Void

    private let lock = NSLock()
    /// Bytes enqueued and not yet written.
    private var queued = 0
    /// A write failed, stalled or overflowed: nothing more is written.
    private var failed = false
    /// `close` was called: nothing more is written, the fd is about to go.
    private var closing = false
    /// The fd is (about to be) closed: the watchdog must not touch it.
    private var released = false
    /// Bumped around every write(2), so the watchdog knows one is stuck.
    private var writeGeneration: UInt64 = 0
    private var inWrite = false

    /// `onFailure` runs once, on the main queue, when a write fails or
    /// stalls (the connection is dead: cancel it there). `owner`, if the fd
    /// belongs to an object that closes it as it deallocates, is kept alive
    /// until the writer has let go of the fd.
    init(fd: Int32, owner: AnyObject? = nil, label: String,
         stallTimeout: TimeInterval = FDLineWriter.defaultStallTimeout,
         maxQueued: Int = FDLineWriter.defaultMaxQueued,
         onFailure: @escaping @MainActor () -> Void) {
        self.fd = fd
        self.owner = owner
        self.queue = DispatchQueue(label: "io.bromure.fdwriter.\(label)")
        self.stallTimeout = stallTimeout
        self.maxQueued = maxQueued
        self.onFailure = onFailure
        fdNoSigPipe(fd)
    }

    /// `line` plus a newline.
    func sendLine(_ line: String, done: (@MainActor (Bool) -> Void)? = nil) {
        var data = Data(line.utf8); data.append(0x0A)
        send(data, done: done)
    }

    /// Queues `data`. `done` runs on the main queue: true once all of it was
    /// written, false if it wasn't (the connection failed or is closing).
    func send(_ data: Data, done: (@MainActor (Bool) -> Void)? = nil) {
        lock.lock()
        if failed || closing {
            lock.unlock()
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(false) } } }
            return
        }
        if queued + data.count > maxQueued {
            lock.unlock()
            fail()
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(false) } } }
            return
        }
        queued += data.count
        lock.unlock()
        queue.async { [self] in
            let ok = write(data)
            lock.lock(); queued -= data.count; lock.unlock()
            if !ok { fail() }
            if let done { DispatchQueue.main.async { MainActor.assumeIsolated { done(ok) } } }
        }
    }

    /// No more writes: the socket is shut (a blocked write wakes), what's
    /// queued is dropped, and `then` (closing the fd) runs on the main queue
    /// once the writer is done with the fd.
    func close(then: (@MainActor () -> Void)? = nil) {
        lock.lock()
        let first = !closing
        closing = true
        // Still open here: the caller closes it only in `then`.
        if first, !released { fdShutdownBoth(fd) }
        lock.unlock()
        queue.async { [self] in
            lock.lock(); released = true; lock.unlock()
            let owner = self.owner
            self.owner = nil
            DispatchQueue.main.async { withExtendedLifetime(owner) {} }
            if let then { DispatchQueue.main.async { MainActor.assumeIsolated { then() } } }
        }
    }

    private func fail() {
        lock.lock()
        let first = !failed
        failed = true
        lock.unlock()
        guard first else { return }
        let onFailure = self.onFailure
        DispatchQueue.main.async { MainActor.assumeIsolated { onFailure() } }
    }

    /// On `queue`. False if it couldn't all be written.
    private func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var off = 0
            while off < raw.count {
                lock.lock()
                if failed || closing { lock.unlock(); return false }
                writeGeneration &+= 1
                let gen = writeGeneration
                inWrite = true
                lock.unlock()
                armWatchdog(gen)
                let (w, err) = Self.writeSome(fd, base.advanced(by: off), min(raw.count - off, 256 * 1024))
                lock.lock(); inWrite = false; lock.unlock()
                if w > 0 { off += w; continue }
                if w < 0, err == EINTR { continue }
                // A non-blocking fd (the Linux daemon's): wait for room, as
                // long as a blocked write would be allowed to take.
                if w < 0, err == EAGAIN || err == EWOULDBLOCK, Self.waitWritable(fd, stallTimeout) { continue }
                return false
            }
            return true
        }
    }

    /// `fd` can take more within `timeout` (poll, POLLOUT).
    private static func waitWritable(_ fd: Int32, _ timeout: TimeInterval) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        while true {
            let r = poll(&p, 1, Int32(max(1, min(timeout * 1000, 600_000))))
            if r < 0, errno == EINTR { continue }
            return r > 0 && p.revents & Int16(POLLOUT) != 0
        }
    }

    /// One write(2), never raising SIGPIPE: Darwin has SO_NOSIGPIPE (set in
    /// init); elsewhere a socket is sent to with MSG_NOSIGNAL.
    private static func writeSome(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> (Int, Int32) {
#if canImport(Darwin)
        let w = fdWrite(fd, p, n)
        return (w, errno)
#else
        let w = Glibc.send(fd, p, n, Int32(MSG_NOSIGNAL))
        if w < 0, errno == ENOTSOCK {
            let w2 = fdWrite(fd, p, n)
            return (w2, errno)
        }
        return (w, errno)
#endif
    }

    /// The write numbered `gen` still in progress after the stall timeout:
    /// shut the socket, which ends it.
    private func armWatchdog(_ gen: UInt64) {
        DispatchQueue.global().asyncAfter(deadline: .now() + stallTimeout) { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.inWrite, self.writeGeneration == gen, !self.released else { return }
            // The write returns an error now, and fails the writer.
            fdShutdownBoth(self.fd)
        }
    }
}
