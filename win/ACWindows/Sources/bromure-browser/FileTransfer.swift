import ACWindows
import Foundation
import Glibc
import WinSDK

/// A Unix socket in the session's run directory that the guest reaches as
/// host port P (HcsMachine relays a guest's connect to `<v.sock>_P`).
enum GuestPortListener {
    static func listen(path: String) throws -> Int32 {
        try? FileManager.default.removeItem(atPath: path)
        let fd = Glibc.socket(Glibc.AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw ValidationErrorText("socket: errno \(errno)") }
        var addr = Glibc.sockaddr_un()
        addr.sun_family = sa_family_t(Glibc.AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            Glibc.close(fd)
            throw ValidationErrorText("socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in p.copyBytes(from: bytes); p[bytes.count] = 0 }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<Glibc.sockaddr_un>.size))
            }
        }
        guard rc == 0, Glibc.listen(fd, 4) == 0 else {
            Glibc.close(fd)
            throw ValidationErrorText("bind \(path): errno \(errno)")
        }
        return fd
    }
}

/// File transfer with the guest's file-agent.py (vsock: the guest dials host
/// port 5100), macOS's FileTransferBridge: frames of [type u8][7 reserved]
/// [length u64 BE][payload]; META (name NUL size u64 BE), DATA, END, LIST_REQ,
/// LIST_RESP. Downloads (guest -> host) land in Downloads\Bromure, marked as
/// from the internet (Mark of the Web: SmartScreen and Defender check them);
/// uploads are files dropped on the window. Each direction only when the
/// settings allow it (macOS's canDownload / canUpload, both off by default).
final class FileTransfer: @unchecked Sendable {
    private enum Frame: UInt8 { case meta = 1, data = 2, end = 3, listReq = 4, listResp = 5 }
    private static let maxFile: UInt64 = 4 << 30

    let canUpload: Bool, canDownload: Bool
    private let log: (String) -> Void
    /// Downloads scanned before they're kept (macOS's file drawer): the
    /// claimed profile's VirusTotal settings, asked at each download.
    struct ScanPolicy {
        var scanner: VirusTotal
        var blockThreats: Bool
        var blockUnscannable: Bool
    }
    var scanPolicy: (() -> ScanPolicy?)?
    /// Something to tell the user (a download kept or blocked after its scan).
    var notice: ((String, String, Bool) -> Void)?
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var guestFD: Int32 = -1

    init(canUpload: Bool, canDownload: Bool, log: @escaping (String) -> Void) {
        self.canUpload = canUpload
        self.canDownload = canDownload
        self.log = log
    }

    /// Where downloads go when not Downloads\Bromure (the self-check).
    var downloadsOverride: String?

    var downloadsDir: String {
        if let downloadsOverride { return downloadsOverride }
        let profile = ProcessInfo.processInfo.environment["USERPROFILE"].map { $0.replacingOccurrences(of: "\\", with: "/") }
            ?? NSHomeDirectory()
        return profile + "/Downloads/Bromure"
    }

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_5100")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                lock.withLock {
                    if guestFD >= 0 { Glibc.close(guestFD) }
                    guestFD = c
                }
                log("files: the guest's agent connected")
                receive(c)
                lock.withLock { if guestFD == c { guestFD = -1 } }
                Glibc.close(c)
            }
        }
        t.name = "file-transfer"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { if guestFD >= 0 { Glibc.close(guestFD); guestFD = -1 } }
    }

    // MARK: Guest -> host

    private func readExact(_ fd: Int32, _ n: Int) -> Data? {
        var out = Data(count: n)
        var got = 0
        let ok = out.withUnsafeMutableBytes { p -> Bool in
            while got < n {
                let r = Glibc.read(fd, p.baseAddress! + got, n - got)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? out : nil
    }

    private func receive(_ fd: Int32) {
        var current: (name: String, size: UInt64, handle: FileHandle, temp: String, got: UInt64)?
        // The file being received, unfinished, goes: its .part file with it.
        func drop() {
            guard let c = current else { return }
            try? c.handle.close()
            try? FileManager.default.removeItem(atPath: c.temp)
            current = nil
        }
        defer { drop() }
        while true {
            guard let head = readExact(fd, 16) else { return }
            let type = head[head.startIndex]
            let len = head.subdata(in: head.startIndex + 8 ..< head.startIndex + 16).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard len <= 64 << 20, let payload = readExact(fd, Int(len)) else { return }
            switch Frame(rawValue: type) {
            case .meta:
                // A file at a time: one that wasn't ended is dropped, whatever this frame is.
                if let c = current { log("files: \(c.name) not finished before the next file; dropped") }
                drop()
                guard canDownload, let nul = payload.firstIndex(of: 0), payload.endIndex - nul == 9 else {
                    if !canDownload { log("files: a download from the guest refused (downloads are off)") }
                    continue
                }
                let name = Self.safeName(String(decoding: payload[payload.startIndex ..< nul], as: UTF8.self))
                let size = payload[(nul + 1)...].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard size <= Self.maxFile else { log("files: \(name) too large"); continue }
                try? FileManager.default.createDirectory(atPath: downloadsDir, withIntermediateDirectories: true)
                let temp = downloadsDir + "/." + name + ".part-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
                guard FileManager.default.createFile(atPath: temp, contents: nil),
                      let h = FileHandle(forWritingAtPath: temp) else { log("files: can't write \(temp)"); continue }
                current = (name, size, h, temp, 0)
            case .data:
                guard var c = current else { continue }
                c.got += UInt64(payload.count)
                if c.got > c.size { log("files: \(c.name) longer than announced; dropped"); drop(); continue }
                c.handle.write(payload)
                current = c
            case .end:
                guard let c = current else { continue }
                // Shorter than announced (the guest's file changed, or its agent
                // stopped early): not a download to keep.
                if c.got != c.size {
                    log("files: \(c.name) ended at \(c.got) of \(c.size) bytes; dropped")
                    drop()
                    notice?("Download failed", "\(c.name) arrived incomplete (\(c.got) of \(c.size) bytes) and was deleted.", true)
                    continue
                }
                try? c.handle.close()
                current = nil
                if let policy = scanPolicy?() {
                    // Kept hidden (its .part name) until VirusTotal answers.
                    let (name, temp, size) = (c.name, c.temp, c.got)
                    log("files: \(name) (\(size) bytes): scanning with VirusTotal")
                    Task { await self.scanned(name: name, temp: temp, size: size, policy: policy) }
                } else {
                    keep(name: c.name, temp: c.temp, size: c.got)
                }
            default:
                break  // file lists aren't used here
            }
        }
    }

    /// The receiver against a made-up guest (`bromure-browser ui files`), in a
    /// scratch folder: an unfinished file goes when the next one starts, or
    /// when a malformed one is announced; one shorter than announced isn't
    /// kept. "ok", or what went wrong.
    static func selfCheck() -> String {
        let dir = NSTemporaryDirectory().replacingOccurrences(of: "\\", with: "/") + "/bromure-files-check-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var fds: [Int32] = [-1, -1]
        guard Glibc.socketpair(Glibc.AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds) == 0 else { return "socketpair: errno \(errno)" }
        let ft = FileTransfer(canUpload: false, canDownload: true, log: { _ in })
        ft.downloadsOverride = dir
        let ended = DispatchSemaphore(value: 0)
        Thread { ft.receive(fds[1]); Glibc.close(fds[1]); ended.signal() }.start()
        func meta(_ name: String, _ size: UInt64) -> Data {
            var d = Data(name.utf8)
            d.append(0)
            withUnsafeBytes(of: size.bigEndian) { d.append(contentsOf: $0) }
            return d
        }
        func parts() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.contains(".part-") }.sorted()
        }
        // The receiver works in its own thread: what it should come to, in time.
        func expect(_ what: String, _ ok: () -> Bool) -> String? {
            for _ in 0..<100 where !ok() { Thread.sleep(forTimeInterval: 0.05) }
            return ok() ? nil : "\(what) (left: \(parts()))"
        }
        defer { Glibc.close(fds[0]) }
        let steps: [(Frame, Data, String, () -> Bool)] = [
            (.meta, meta("a.txt", 10), "a's .part", { parts().count == 1 }),
            (.data, Data("abcd".utf8), "a's .part", { parts().count == 1 }),
            (.meta, meta("b.txt", 3), "only b's .part after b's META", { let p = parts(); return p.count == 1 && p[0].hasPrefix(".b.txt.part-") }),
            (.meta, Data("bad".utf8), "no .part after a malformed META", { parts().isEmpty }),
            (.meta, meta("c.txt", 2), "c's .part", { parts().count == 1 }),
            (.data, Data("hi".utf8), "c's .part", { parts().count == 1 }),
            (.end, Data(), "c.txt kept, no .part", { parts().isEmpty && FileManager.default.fileExists(atPath: dir + "/c.txt") }),
            (.meta, meta("short.txt", 5), "short's .part", { parts().count == 1 }),
            (.data, Data("hi".utf8), "short's .part", { parts().count == 1 }),
            (.end, Data(), "short.txt (2 of 5 bytes) not kept, no .part",
             { parts().isEmpty && !FileManager.default.fileExists(atPath: dir + "/short.txt") }),
            (.meta, meta("d.txt", 5), "d's .part", { parts().count == 1 }),
        ]
        for (type, payload, what, ok) in steps {
            guard ft.send(fds[0], type, payload) else { return "sending failed" }
            if let failed = expect(what, ok) { return failed }
        }
        // The guest goes: its unfinished file with it.
        Glibc.shutdown(fds[0], Int32(SD_SEND))
        guard ended.wait(timeout: .now() + 5) == .success else { return "the receiver didn't end" }
        return expect("no .part once the guest is gone", { parts().isEmpty }) ?? "ok"
    }

    private func keep(name: String, temp: String, size: UInt64) {
        let dest = Self.unique(downloadsDir + "/" + name)
        do {
            try FileManager.default.moveItem(atPath: temp, toPath: dest)
            Self.markOfTheWeb(dest)
            log("files: \(name) (\(size) bytes) saved to \(dest)")
        } catch {
            log("files: \(name): \(error)")
            try? FileManager.default.removeItem(atPath: temp)
        }
    }

    /// macOS's rules: a threat is deleted when Block Threats is on; a file
    /// that couldn't be scanned (too large, rate-limited, unknown) when Block
    /// Unscannable is; anything else is kept.
    private func scanned(name: String, temp: String, size: UInt64, policy: ScanPolicy) async {
        do {
            switch try await policy.scanner.scan(temp, name: name) {
            case .threat(let positives, let total):
                log("files: \(name): VirusTotal: \(positives)/\(total) engines flag it")
                if policy.blockThreats {
                    try? FileManager.default.removeItem(atPath: temp)
                    notice?("Download blocked", "\(name) was flagged by \(positives) of \(total) VirusTotal engines and was deleted.", true)
                    return
                }
                notice?("Threat downloaded", "\(name) was flagged by \(positives) of \(total) VirusTotal engines.", true)
            case .clean:
                log("files: \(name): VirusTotal: clean")
            case .pending:
                log("files: \(name): VirusTotal: still analysing")
                if policy.blockUnscannable {
                    try? FileManager.default.removeItem(atPath: temp)
                    notice?("Download blocked", "\(name) couldn't be scanned in time and was deleted (Block Unscannable Files).", true)
                    return
                }
            }
        } catch {
            log("files: \(name): VirusTotal: \(error)")
            if policy.blockUnscannable {
                try? FileManager.default.removeItem(atPath: temp)
                notice?("Download blocked", "\(name) couldn't be scanned (\(error)) and was deleted (Block Unscannable Files).", true)
                return
            }
        }
        keep(name: name, temp: temp, size: size)
    }

    /// A file name for the host: no directories, no reserved characters or
    /// names, not hidden, not empty.
    static func safeName(_ raw: String) -> String {
        var s = String(raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? "")
        s = String(s.map { "<>:\"|?*".contains($0) || $0.asciiValue.map { $0 < 32 } == true ? "_" : $0 })
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let stem = (s as NSString).deletingPathExtension.uppercased()
        let reserved = Set(["CON", "PRN", "AUX", "NUL"] + (1...9).flatMap { ["COM\($0)", "LPT\($0)"] })
        if reserved.contains(stem) { s = "_" + s }
        if s.isEmpty { s = "download" }
        return String(s.prefix(200))
    }

    static func unique(_ path: String) -> String {
        guard FileManager.default.fileExists(atPath: path) else { return path }
        let ext = (path as NSString).pathExtension, base = (path as NSString).deletingPathExtension
        for i in 2..<10000 {
            let p = base + " (\(i))" + (ext.isEmpty ? "" : "." + ext)
            if !FileManager.default.fileExists(atPath: p) { return p }
        }
        return base + "-" + UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
    }

    /// Zone.Identifier: from the internet (zone 3).
    static func markOfTheWeb(_ path: String) {
        let stream = path.replacingOccurrences(of: "/", with: "\\") + ":Zone.Identifier"
        let text = "[ZoneTransfer]\r\nZoneId=3\r\nReferrerUrl=bromure://session\r\n"
        let h = Array(stream.utf16 + [0]).withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(GENERIC_WRITE), 0, nil, DWORD(CREATE_ALWAYS), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        }
        guard let h, h != INVALID_HANDLE_VALUE else { return }
        var written: DWORD = 0
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { WriteFile(h, $0.baseAddress, DWORD($0.count), &written, nil) }
        CloseHandle(h)
    }

    // MARK: Host -> guest

    /// Sends files dropped on the window (in the background).
    func upload(_ paths: [String]) {
        guard canUpload else { log("files: uploads are off"); return }
        let t = Thread { [self] in
            for path in paths {
                guard let fd = lock.withLock({ guestFD >= 0 ? guestFD : nil }) else { log("files: the guest's agent isn't connected"); return }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
                      let h = FileHandle(forReadingAtPath: path),
                      let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber else { continue }
                let name = (path as NSString).lastPathComponent
                var meta = Data(name.utf8)
                meta.append(0)
                withUnsafeBytes(of: size.uint64Value.bigEndian) { meta.append(contentsOf: $0) }
                var ok = send(fd, .meta, meta)
                while ok, let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { ok = send(fd, .data, chunk) }
                try? h.close()
                if ok { ok = send(fd, .end, Data()) }
                log(ok ? "files: \(name) sent to the guest (its home folder)" : "files: sending \(name) failed")
            }
        }
        t.name = "file-upload"
        t.start()
    }

    private func send(_ fd: Int32, _ type: Frame, _ payload: Data) -> Bool {
        var frame = Data([type.rawValue, 0, 0, 0, 0, 0, 0, 0])
        withUnsafeBytes(of: UInt64(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return lock.withLock {
            frame.withUnsafeBytes { p -> Bool in
                var off = 0
                while off < p.count {
                    let w = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                    if w <= 0 { return false }
                    off += w
                }
                return true
            }
        }
    }
}
