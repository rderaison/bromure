import CACLinuxShims
import CWinPlatform
import Foundation
import Glibc
import NIOConcurrencyHelpers
import WinSDK

/// A child process with stdin/stdout/stderr redirected to descriptors or
/// a log file, and an awaitable exit status: Linux's ChildProcess
/// (linux/ACLinux/Sources/ACLinux/ChildProcess.swift), on CreateProcessW.
///
/// The child inherits exactly its three standard handles
/// (PROC_THREAD_ATTRIBUTE_HANDLE_LIST), as posix_spawn there closes every
/// other descriptor. A thread waits on the process handle and records the
/// exit code. Windows has no descriptor numbers to hand a child beyond its
/// stdio, so `inheritedFDs` must be empty (Firecracker's NIC socket was the
/// only user; HCS VMs aren't child processes).
///
/// `signal`: SIGKILL, SIGTERM (and SIGINT, SIGHUP, SIGQUIT) end the process
/// with exit code 128 + the signal, as a shell would report it; signal 0
/// tests it's running.
// @port-skip linux-only: windows-only: process supervision (Linux: posix_spawn + waitpid)
final class ChildProcess: Sendable {
    let name: String
    private let executable: String
    private let arguments: [String]
    private let logPath: String?
    private let stdinFD: Int32?
    private let stdoutFD: Int32?
    /// Variables set on top of the daemon's environment (none: its own).
    private let environment: [String: String]
    private let state = NIOLockedValueBox<(pid: Int32, status: Int32?, process: UInt, waiters: [CheckedContinuation<Int32, Never>])>(
        (0, nil, 0, []))

    // @port-skip linux-only: windows-only: process supervision
    init(name: String, executable: String, arguments: [String], logPath: String?,
         standardInput: Int32? = nil, standardOutput: Int32? = nil, inheritedFDs: [Int32] = [],
         environment: [String: String] = [:]) throws {
        guard inheritedFDs.isEmpty else {
            throw MachineError.invalidConfig("\(name): a Windows child can't inherit descriptors beyond its stdio")
        }
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.logPath = logPath
        self.stdinFD = standardInput
        self.stdoutFD = standardOutput
        self.environment = environment
    }

    /// CreateProcessW's environment block for `environment` over ours
    /// (nil: inherit ours as is). Names compare without case, as Windows'.
    // @port-skip linux-only: windows-only: process supervision
    private static func environmentBlock(_ extra: [String: String]) -> [UInt16]? {
        guard !extra.isEmpty else { return nil }
        var merged: [String: (name: String, value: String)] = [:]
        for (k, v) in ProcessInfo.processInfo.environment { merged[k.uppercased()] = (k, v) }
        for (k, v) in extra { merged[k.uppercased()] = (k, v) }
        // Sorted by name, as Windows expects the block.
        var block: [UInt16] = []
        for key in merged.keys.sorted() {
            let e = merged[key]!
            block += Array("\(e.name)=\(e.value)".utf16) + [0]
        }
        return block + [0]
    }

    /// A command line from argv, quoted as the CRT parses it back
    /// (CommandLineToArgvW's rules).
    // @port-skip linux-only: windows-only: command-line quoting
    static func commandLine(_ argv: [String]) -> String {
        argv.map { a -> String in
            if !a.isEmpty && !a.contains(where: { $0 == " " || $0 == "\t" || $0 == "\"" || $0 == "\n" }) { return a }
            var out = "\""
            var slashes = 0
            for c in a {
                if c == "\\" { slashes += 1; continue }
                if c == "\"" { out += String(repeating: "\\", count: slashes * 2 + 1) + "\""; slashes = 0; continue }
                out += String(repeating: "\\", count: slashes) + String(c)
                slashes = 0
            }
            return out + String(repeating: "\\", count: slashes * 2) + "\""
        }.joined(separator: " ")
    }

    /// An inheritable duplicate of a CRT descriptor's handle, or of NUL.
    // @port-skip linux-only: windows-only: stdio handles
    private static func inheritable(_ fd: Int32?, write: Bool) throws -> HANDLE {
        var source: HANDLE? = nil
        var opened: HANDLE? = nil
        if let fd, fd >= 0, isSocketDescriptor(fd) {
            // A socket is a handle too (the uplink's: passt's, gvproxy's stdin).
            source = HANDLE(bitPattern: UInt(socketHandle(fd)))
        } else if let fd, fd >= 0 {
            let h = _get_osfhandle(fd)
            guard h != -1 else { throw MachineError.io("descriptor \(fd)", EBADF) }
            source = HANDLE(bitPattern: h)
        } else {
            var nul = Array("NUL".utf16) + [0]
            opened = CreateFileW(&nul, write ? DWORD(GENERIC_WRITE) : DWORD(GENERIC_READ),
                                 DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil, DWORD(OPEN_EXISTING), 0, nil)
            source = opened
        }
        defer { if let opened { CloseHandle(opened) } }
        var dup: HANDLE? = nil
        guard let source, DuplicateHandle(GetCurrentProcess(), source, GetCurrentProcess(), &dup, 0, true,
                                          DWORD(DUPLICATE_SAME_ACCESS)), let dup else {
            throw MachineError.io("DuplicateHandle", EBADF)
        }
        return dup
    }

    // @port-skip linux-only: windows-only: process supervision
    func start() throws {
        var logFD: Int32 = -1
        if let logPath {
            logFD = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
            if logFD < 0 { throw MachineError.io("open \(logPath)", errno) }
        }
        defer { if logFD >= 0 { close(logFD) } }
        let hIn = try Self.inheritable(stdinFD, write: false)
        let hOut = try Self.inheritable(stdoutFD ?? (logFD >= 0 ? logFD : nil), write: true)
        let hErr = try Self.inheritable(logFD >= 0 ? logFD : nil, write: true)
        defer { CloseHandle(hIn); CloseHandle(hOut); CloseHandle(hErr) }

        // Only these three are inherited.
        var size: SIZE_T = 0
        _ = InitializeProcThreadAttributeList(nil, 1, 0, &size)
        let attrs = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { attrs.deallocate() }
        let list = LPPROC_THREAD_ATTRIBUTE_LIST(attrs)
        guard InitializeProcThreadAttributeList(list, 1, 0, &size) else { throw MachineError.io("attribute list", EIO) }
        defer { DeleteProcThreadAttributeList(list) }
        var handles: [HANDLE?] = [hIn, hOut, hErr]
        let ok = handles.withUnsafeMutableBufferPointer { b in
            UpdateProcThreadAttribute(list, 0, SIZE_T(0x0002_0002) /* PROC_THREAD_ATTRIBUTE_HANDLE_LIST */,
                                      b.baseAddress, SIZE_T(MemoryLayout<HANDLE?>.stride * 3), nil, nil)
        }
        guard ok else { throw MachineError.io("handle list", EIO) }

        var si = STARTUPINFOEXW()
        si.StartupInfo.cb = DWORD(MemoryLayout<STARTUPINFOEXW>.size)
        si.StartupInfo.dwFlags = DWORD(STARTF_USESTDHANDLES)
        si.StartupInfo.hStdInput = hIn
        si.StartupInfo.hStdOutput = hOut
        si.StartupInfo.hStdError = hErr
        si.lpAttributeList = list
        var pi = PROCESS_INFORMATION()
        var cmd = Array(Self.commandLine([executable] + arguments).utf16) + [0]
        // An explicit path is the program; a bare name is searched for (PATH).
        let explicit = executable.contains("/") || executable.contains("\\")
        var app = Array(executable.utf16) + [0]
        let flags = DWORD(EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT)
        var envBlock = Self.environmentBlock(environment)
        let created = withUnsafeMutablePointer(to: &si) { sip in
            sip.withMemoryRebound(to: STARTUPINFOW.self, capacity: 1) { s -> Bool in
                func create(_ env: UnsafeMutableRawPointer?) -> Bool {
                    if explicit {
                        return app.withUnsafeMutableBufferPointer { a in
                            CreateProcessW(a.baseAddress, &cmd, nil, nil, true, flags, env, nil, s, &pi)
                        }
                    }
                    return CreateProcessW(nil, &cmd, nil, nil, true, flags, env, nil, s, &pi)
                }
                guard envBlock != nil else { return create(nil) }
                return envBlock!.withUnsafeMutableBytes { create($0.baseAddress) }
            }
        }
        guard created else {
            let e = GetLastError()
            throw MachineError.io("spawn \(executable)", e == ERROR_FILE_NOT_FOUND || e == ERROR_PATH_NOT_FOUND ? ENOENT : EIO)
        }
        CloseHandle(pi.hThread)
        let process = pi.hProcess!
        state.withLockedValue { $0.pid = Int32(bitPattern: pi.dwProcessId); $0.process = UInt(bitPattern: process) }
        watch(process)
    }

    /// Waits for `process` on a thread of its own, then records the exit.
    // @port-skip linux-only: windows-only: process supervision
    private func watch(_ process: HANDLE, adopted: Bool = false) {
        let state = self.state
        let raw = UInt(bitPattern: process)
        let t = Thread {
            let h = HANDLE(bitPattern: raw)!
            WaitForSingleObject(h, INFINITE)
            var code: DWORD = 0
            let status: Int32 = adopted ? -1 : (GetExitCodeProcess(h, &code) ? Int32(bitPattern: code) : -1)
            let waiters = state.withLockedValue { s -> [CheckedContinuation<Int32, Never>] in
                s.status = status
                defer { s.waiters = [] }
                return s.waiters
            }
            for w in waiters { w.resume(returning: status) }
        }
        t.name = "child-\(name)"
        t.start()
    }

    /// A process this one didn't spawn (a previous daemon's), watched
    /// through a process handle; its exit status reads as -1.
    // @port-skip linux-only: windows-only: process supervision
    static func adopt(name: String, pid: Int32) throws -> ChildProcess {
        let access = DWORD(SYNCHRONIZE) | DWORD(PROCESS_TERMINATE) | DWORD(PROCESS_QUERY_LIMITED_INFORMATION)
        guard let h = OpenProcess(access, false, DWORD(bitPattern: pid)) else {
            throw MachineError.io("adopt \(name) (pid \(pid))", ESRCH)
        }
        let p = try ChildProcess(name: name, executable: "", arguments: [], logPath: nil)
        p.state.withLockedValue { $0.pid = pid; $0.process = UInt(bitPattern: h) }
        p.watch(h, adopted: true)
        return p
    }

    /// Linux hands a pidfd back from systemd's fd store; there's no store on
    /// Windows, so this is an adopt by pid.
    // @port-skip linux-only: windows-only: process supervision
    static func adopt(name: String, pidfd fd: Int32, pid: Int32) throws -> ChildProcess {
        try adopt(name: name, pid: pid)
    }

    // @port-skip linux-only: windows-only: process supervision
    var pid: Int32 { state.withLockedValue { $0.pid } }

    // @port-skip linux-only: windows-only: process supervision
    var exitStatus: Int32? { state.withLockedValue { $0.status } }

    // @port-skip linux-only: windows-only: process supervision
    var isRunning: Bool { state.withLockedValue { $0.pid != 0 && $0.status == nil } }

    // @port-skip linux-only: windows-only: process supervision
    func waitForExit() async -> Int32 {
        await withCheckedContinuation { c in
            let done = state.withLockedValue { s -> Int32? in
                if let st = s.status { return st }
                s.waiters.append(c)
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }

    /// The exit status, or nil if it's still running after `timeout`.
    // @port-skip linux-only: windows-only: process supervision
    func waitForExit(timeout: Duration) async -> Int32? {
        let pending = NIOLockedValueBox<CheckedContinuation<Int32?, Never>?>(nil)
        let take: @Sendable () -> CheckedContinuation<Int32?, Never>? = {
            pending.withLockedValue { c in defer { c = nil }; return c }
        }
        return await withCheckedContinuation { (c: CheckedContinuation<Int32?, Never>) in
            pending.withLockedValue { $0 = c }
            let timer = Task {
                try? await Task.sleep(for: timeout)
                take()?.resume(returning: nil)
            }
            Task { [weak self] in
                guard let self else { take()?.resume(returning: nil); return }
                let st = await self.waitForExit()
                timer.cancel()
                take()?.resume(returning: st)
            }
        }
    }

    /// Ends the process for SIGKILL/SIGTERM/SIGINT/SIGHUP/SIGQUIT while it
    /// can't have been reaped (the handle stays open until the waiter ran).
    /// Returns whether it was delivered.
    // @port-skip linux-only: windows-only: process supervision
    @discardableResult
    func signal(_ sig: Int32) -> Bool {
        state.withLockedValue { s in
            guard s.status == nil, s.process != 0, let h = HANDLE(bitPattern: s.process) else { return false }
            if sig == 0 { return true }
            guard [SIGKILL, SIGTERM, SIGINT, SIGHUP, SIGQUIT].contains(sig) else { return false }
            return TerminateProcess(h, UINT(128 + sig))
        }
    }

    /// Runs a short-lived tool synchronously with `input` on its stdin;
    /// returns its stdout (stderr goes to a temp log, included in the error).
    /// The same as Linux's (pipes, poll and the POSIX layer underneath).
    // @port-skip linux-only: windows-only: process supervision
    static func capture(_ executable: String, _ arguments: [String], input: Data?,
                        timeout: TimeInterval = 120, environment: [String: String] = [:]) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        var inP: [Int32] = [-1, -1], outP: [Int32] = [-1, -1]
        guard acl_pipe_cloexec(&inP) == 0 else { throw MachineError.io("pipe", errno) }
        guard acl_pipe_cloexec(&outP) == 0 else { close(inP[0]); close(inP[1]); throw MachineError.io("pipe", errno) }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("acl-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let p = try ChildProcess(name: (executable as NSString).lastPathComponent, executable: executable,
                                 arguments: arguments, logPath: log, standardInput: inP[0], standardOutput: outP[1],
                                 environment: environment)
        do { try p.start() } catch {
            for fd in inP + outP { close(fd) }
            throw error
        }
        close(inP[0]); close(outP[1])
        if let input {
            input.withUnsafeBytes { b in
                var off = 0
                while off < b.count {
                    let n = write(inP[1], b.baseAddress! + off, b.count - off)
                    if n <= 0 { if errno == EINTR { continue }; break }
                    off += n
                }
            }
        }
        close(inP[1])
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        var timedOut = false
        while true {
            let left = Int32(max(0, min(deadline.timeIntervalSinceNow * 1000, 60_000)))
            var pfd = pollfd(fd: outP[0], events: Int16(Glibc.POLLIN), revents: 0)
            let r = poll(&pfd, 1, left)
            if r < 0 { if errno == EINTR { continue }; break }
            if r == 0 { if Date() >= deadline { timedOut = true; break }; continue }
            let n = buf.withUnsafeMutableBytes { read(outP[0], $0.baseAddress, $0.count) }
            if n > 0 { out.append(contentsOf: buf[0..<n]) } else if n < 0 && errno == EINTR { continue } else { break }
        }
        close(outP[0])
        var killed = false
        if timedOut { p.signal(SIGKILL); killed = true }
        while p.exitStatus == nil {
            if !killed, Date() >= deadline { p.signal(SIGKILL); killed = true }
            usleep(1000)
        }
        if timedOut { throw MachineError.toolFailed(p.name, -1, "no end of output within \(Int(timeout)) s: killed") }
        if p.exitStatus != 0 {
            let err = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            throw MachineError.toolFailed(p.name, p.exitStatus ?? -1, err.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }

    /// Runs a short-lived tool to completion; throws with its output on failure.
    // @port-skip linux-only: windows-only: process supervision
    static func run(_ executable: String, _ arguments: [String]) async throws {
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("acl-\(UUID().uuidString).log").path
        defer { try? FileManager.default.removeItem(atPath: log) }
        let p = try ChildProcess(name: (executable as NSString).lastPathComponent,
                                 executable: executable, arguments: arguments, logPath: log)
        try p.start()
        let status = await p.waitForExit()
        if status != 0 {
            let out = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
            throw MachineError.toolFailed(p.name, status, out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
