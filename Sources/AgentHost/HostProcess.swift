import Foundation

/// Runs a process to completion with a timeout, capturing both streams.
enum HostProcess {
    struct Result {
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut = false
    }

    /// How long the streams of a command that has ended may stay open: a
    /// child it left behind holds them, for as long as it lives.
    static let leftoverGrace: TimeInterval = 2

    /// Runs on the calling thread: it waits, reads both streams and stops
    /// the command at its time. (The shared pool's threads did that, 64 at
    /// most: with a client's streams and slow commands on it, none was left
    /// to read a new command's output or to stop it.)
    /// `onOutput` gets both streams' data as it comes.
    static func run(executable: String, args: [String], env: [String: String], cwd: String? = nil,
                    stdin: Data? = nil, timeout: TimeInterval, onOutput: ((Data) -> Void)? = nil) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.environment = env
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipes = [Pipe(), Pipe()]
        p.standardOutput = pipes[0]
        p.standardError = pipes[1]
        let inPipe = stdin == nil ? nil : Pipe()
        p.standardInput = inPipe ?? FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        // Every descriptor is closed by hand before returning, not when the
        // Process happens to go: a few tmux calls a second add up to the
        // 256 limit, past which every dial fails (EMFILE). (stdin's writing
        // end belongs to its writer below once the child runs: closing it
        // from two threads could close a reused number.)
        defer { for pipe in pipes { try? pipe.fileHandleForReading.close() } }
        do { try p.run() } catch {
            for pipe in pipes { try? pipe.fileHandleForWriting.close() }
            try? inPipe?.fileHandleForReading.close()
            try? inPipe?.fileHandleForWriting.close()
            return Result(status: 127, stdout: "", stderr: "\(executable): \(error.localizedDescription)")
        }
        // Ours: open here, they would keep the streams from ever ending.
        for pipe in pipes { try? pipe.fileHandleForWriting.close() }
        try? inPipe?.fileHandleForReading.close()
        if let stdin, let inPipe {
            let h = inPipe.fileHandleForWriting
            // The command may end without reading it all.
            _ = fcntl(h.fileDescriptor, F_SETNOSIGPIPE, 1)
            Thread.detachNewThread {
                try? h.write(contentsOf: stdin)
                try? h.close()
            }
        }

        var data = [Data(), Data()]
        var fds = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var buf = [UInt8](repeating: 0, count: 65536)
        var stopAt = Date().addingTimeInterval(max(1, timeout))
        var signals = [SIGTERM, SIGKILL]
        var timedOut = false, over = false
        while true {
            let reading = fds.contains { $0.fd >= 0 }
            if over && !reading { break }
            let now = Date()
            if now >= stopAt {
                if over { break }                 // a leftover child still holds the streams
                timedOut = true
                if signals.isEmpty { break }      // not even SIGKILL: stuck in the kernel
                stop(p.processIdentifier, signals.removeFirst())
                stopAt = now.addingTimeInterval(2)
            }
            guard reading else {
                if ended.wait(timeout: .now() + max(0, stopAt.timeIntervalSinceNow)) == .success { over = true }
                continue
            }
            for i in fds.indices { fds[i].revents = 0 }
            let ready = poll(&fds, nfds_t(fds.count), 50)
            if ready > 0 {
                for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                    let n = read(fds[i].fd, &buf, buf.count)
                    if n > 0 {
                        data[i].append(contentsOf: buf[0..<n])
                        onOutput?(Data(buf[0..<n]))
                    } else if n == 0 || (errno != EINTR && errno != EAGAIN) {
                        fds[i].fd = -1
                    }
                }
            }
            if !over, ended.wait(timeout: .now()) == .success {
                over = true
                stopAt = Date().addingTimeInterval(leftoverGrace)
            }
        }
        return Result(status: over ? p.terminationStatus : SIGKILL,
                      stdout: String(decoding: data[0], as: UTF8.self),
                      stderr: String(decoding: data[1], as: UTF8.self),
                      timedOut: timedOut)
    }

    /// The command and what it started, when they are a process group of
    /// their own.
    private static func stop(_ pid: pid_t, _ sig: Int32) {
        guard pid > 0 else { return }
        if getpgid(pid) == pid { kill(-pid, sig) } else { kill(pid, sig) }
    }

    /// Lift the open-file limit from launchd's 256 to the hard limit (capped):
    /// links, agent streams, the SSH server and every command's pipes share
    /// it, and running out is not survivable — nothing can be dialed.
    static func raiseFileLimit() {
        var lim = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &lim) == 0 else { return }
        let want = min(lim.rlim_max, rlim_t(OPEN_MAX), 8192)
        guard lim.rlim_cur < want else { return }
        lim.rlim_cur = want
        setrlimit(RLIMIT_NOFILE, &lim)
    }
}

/// Splits a stream's chunks into lines, at \n or \r (installers draw
/// progress bars with carriage returns). Empty lines are dropped.
struct LineSplitter {
    private var pending = Data()

    mutating func append(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let nl = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            if nl > pending.startIndex { lines.append(String(decoding: pending[..<nl], as: UTF8.self)) }
            pending = Data(pending[(nl + 1)...])
        }
        return lines
    }

    /// The last line, when nothing ended it.
    mutating func finish() -> String? {
        defer { pending = Data() }
        return pending.isEmpty ? nil : String(decoding: pending, as: UTF8.self)
    }
}

/// POSIX single-quote a word for /bin/sh.
func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
