import ACWindows
import Foundation
import Glibc
import WinSDK

/// macOS's FilePickerBridge: the guest's file-picker extension asks the
/// host for a file when a page's <input type=file> opens (guest dials host
/// port 5600; newline-delimited JSON), and the host answers with Windows'
/// Open dialog. The file itself goes by FileTransfer (port 5100); the
/// guest waits for it to reach the size given here. Drops on the window
/// are announced here too, with where they landed, so the page gets them.
///
///   guest -> host: {"type":"pick","accept":"image/*,.pdf","requestId":"..."}
///   host -> guest: {"type":"pick_result","requestId":"...","status":"ok",
///                   "filename":"photo.jpg","mimeType":"image/jpeg","size":123}
///              or: {"type":"pick_result","requestId":"...","status":"cancelled"}
///   host -> guest: {"type":"drop","files":[{"filename":..,"size":..}],"x":..,"y":..}
final class FilePicker: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var guestFD: Int32 = -1
    private var pending: [[String: Any]] = []
    private let log: (String) -> Void
    /// Sends a file to the guest (FileTransfer.upload), nil if uploads are off.
    var send: (([String]) -> Void)?
    /// Asks the window's thread to show the dialog (it calls runPending).
    var wake: (() -> Void)?

    init(log: @escaping (String) -> Void) { self.log = log }

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_5600")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                lock.withLock {
                    if guestFD >= 0 { Glibc.close(guestFD) }
                    guestFD = c
                }
                log("picker: the guest's agent connected")
                read(c)
                lock.withLock { if guestFD == c { guestFD = -1 } }
                Glibc.close(c)
            }
        }
        t.name = "file-picker"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { if guestFD >= 0 { Glibc.close(guestFD); guestFD = -1 } }
    }

    private func read(_ fd: Int32) {
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Glibc.read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            buf.append(contentsOf: chunk[0..<n])
            if buf.count > 1 << 20 { log("picker: an oversized message; disconnecting"); return }
            while let nl = buf.firstIndex(of: 10) {
                let line = buf[buf.startIndex..<nl]
                buf = Data(buf[(nl + 1)...])
                guard let msg = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      msg["type"] as? String == "pick" else { continue }
                lock.withLock { pending.append(msg) }
                wake?()
            }
        }
    }

    private func write(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(10)
        lock.withLock {
            guard guestFD >= 0 else { return }
            data.withUnsafeBytes { p in
                var off = 0
                while off < p.count {
                    let n = Glibc.write(guestFD, p.baseAddress! + off, p.count - off)
                    if n <= 0 { return }
                    off += n
                }
            }
        }
    }

    /// The pick requests waiting, answered one at a time with the Open
    /// dialog (on the window's thread, `owner` its window).
    func runPending(owner: HWND?) {
        while let req = lock.withLock({ pending.isEmpty ? nil : pending.removeFirst() }) {
            let id = req["requestId"] as? String ?? ""
            guard let send else {
                log("picker: uploads are off")
                write(["type": "pick_result", "requestId": id, "status": "cancelled"])
                continue
            }
            guard let path = Self.openDialog(owner: owner, accept: req["accept"] as? String ?? "") else {
                write(["type": "pick_result", "requestId": id, "status": "cancelled"])
                continue
            }
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
            let name = (path as NSString).lastPathComponent
            send([path])
            write(["type": "pick_result", "requestId": id, "status": "ok", "filename": name,
                   "mimeType": Self.mimeType(name), "size": size])
            log("picker: \(name) picked (\(size) bytes)")
        }
    }

    /// Files dropped at (x, y) of the guest's display: sent, and announced
    /// so the page under them gets the drop.
    func drop(_ paths: [String], x: Int, y: Int) {
        var files: [[String: Any]] = []
        for p in paths {
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &dir), !dir.boolValue,
                  let size = (try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber else { continue }
            files.append(["filename": (p as NSString).lastPathComponent, "size": size.intValue])
        }
        guard !files.isEmpty else { return }
        write(["type": "drop", "files": files, "x": x, "y": y])
    }

    // MARK: The dialog

    private static let mimeByExtension: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "bmp": "image/bmp", "svg": "image/svg+xml", "heic": "image/heic", "avif": "image/avif", "ico": "image/x-icon",
        "pdf": "application/pdf", "txt": "text/plain", "csv": "text/csv", "html": "text/html", "json": "application/json",
        "zip": "application/zip", "doc": "application/msword", "xml": "application/xml",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "mp4": "video/mp4", "webm": "video/webm", "mov": "video/quicktime", "mp3": "audio/mpeg", "wav": "audio/wav",
        "ogg": "audio/ogg", "m4a": "audio/mp4",
    ]

    static func mimeType(_ name: String) -> String {
        mimeByExtension[(name as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
    }

    /// The patterns an accept attribute allows ("*.png;*.pdf"), nil for any.
    static func patterns(_ accept: String) -> String? {
        var out: [String] = []
        for raw in accept.split(separator: ",") {
            let a = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if a.hasPrefix(".") {
                out.append("*" + a)
            } else if a.hasSuffix("/*") {
                let major = String(a.dropLast(2))
                out += mimeByExtension.filter { $0.value.hasPrefix(major + "/") }.keys.sorted().map { "*." + $0 }
            } else if !a.isEmpty {
                out += mimeByExtension.filter { $0.value == a }.keys.sorted().map { "*." + $0 }
            }
        }
        return out.isEmpty ? nil : Array(Set(out)).sorted().joined(separator: ";")
    }

    static func openDialog(owner: HWND?, accept: String) -> String? {
        // Filters: "name\0pattern\0...\0\0".
        var filter: [WCHAR] = []
        func add(_ s: String) { filter += Array(s.utf16) + [0] }
        if let p = patterns(accept) { add("Accepted files (\(p))"); add(p) }
        add("All files (*.*)"); add("*.*")
        filter.append(0)
        var file = [WCHAR](repeating: 0, count: 32768)
        let title = Array("Upload a file".utf16) + [0]
        return filter.withUnsafeBufferPointer { f in
            title.withUnsafeBufferPointer { t in
                file.withUnsafeMutableBufferPointer { b -> String? in
                    var ofn = OPENFILENAMEW()
                    ofn.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                    ofn.hwndOwner = owner
                    ofn.lpstrFilter = f.baseAddress
                    ofn.lpstrFile = b.baseAddress
                    ofn.nMaxFile = DWORD(b.count)
                    ofn.lpstrTitle = t.baseAddress
                    ofn.Flags = DWORD(OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR)
                    guard GetOpenFileNameW(&ofn) else { return nil }
                    return String(decodingCString: b.baseAddress!, as: UTF16.self).replacingOccurrences(of: "\\", with: "/")
                }
            }
        }
    }
}
