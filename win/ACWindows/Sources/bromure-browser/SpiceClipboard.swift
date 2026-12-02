import ACWindows
import Foundation
import Glibc
import WinSDK

/// Clipboard sharing with the guest, as macOS's (VZ's SPICE agent port with
/// sharesClipboard): the host speaks the SPICE agent protocol to the guest's
/// spice-vdagentd, whose port BrowserBootAdapter relays over vsock 5823.
/// Text only (UTF-8, at most 1 MiB), both ways:
/// - host copy -> CLIPBOARD_GRAB; the guest pastes -> CLIPBOARD_REQUEST ->
///   CLIPBOARD with the text;
/// - guest copy -> its GRAB -> our REQUEST -> its CLIPBOARD -> the Windows
///   clipboard (set on the window's thread).
final class SpiceClipboard: @unchecked Sendable {
    // vd_agent.h
    private enum Msg: UInt32 {
        case clipboard = 4, announceCapabilities = 6, clipboardGrab = 7, clipboardRequest = 8, clipboardRelease = 9
    }
    private static let utf8Text: UInt32 = 1
    private static let capClipboardByDemand: UInt32 = 5
    private static let clientPort: UInt32 = 1
    private static let maxChunk = 2048
    private static let maxText = 1 << 20

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var hostText: String?
    /// Text from the guest for the window thread to put on the clipboard.
    private(set) var pendingGuestText: String?
    var onGuestText: (() -> Void)?
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) { self.log = log }

    /// Connects to the guest's relay (retrying while it boots), then reads.
    func connect(runDir: String) {
        let t = Thread { [self] in
            for attempt in 0..<600 {
                if let rid = (try? String(contentsOfFile: runDir + "/hcs.runtime-id", encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) {
                    let s = HvSocket.connect(vm: rid, port: 5823, timeoutMs: 1000)
                    if s >= 0 {
                        lock.withLock { fd = s }
                        log("clipboard: connected to the guest's SPICE agent")
                        send(.announceCapabilities, [1, 1 << Self.capClipboardByDemand])
                        if let text = lock.withLock({ hostText }) { _ = text; grabForGuest() }
                        readLoop(s)
                        lock.withLock { fd = -1 }
                        Glibc.close(s)
                        log("clipboard: the guest's agent went away")
                        continue
                    }
                }
                if attempt > 0 && attempt % 60 == 0 { log("clipboard: still waiting for the guest's agent") }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        t.name = "clipboard"
        t.start()
    }

    // MARK: Host side (window thread)

    /// The Windows clipboard changed (not by us): offer its text to the guest.
    func hostChanged(_ text: String?) {
        guard let text, !text.isEmpty, text.utf8.count <= Self.maxText else { return }
        lock.withLock { hostText = text.replacingOccurrences(of: "\r\n", with: "\n") }
        grabForGuest()
    }

    func takeGuestText() -> String? {
        lock.withLock {
            defer { pendingGuestText = nil }
            return pendingGuestText
        }
    }

    private func grabForGuest() {
        send(.clipboardGrab, [Self.utf8Text])
    }

    // MARK: Wire

    private func send(_ type: Msg, _ words: [UInt32], data: Data = Data()) {
        var body = Data()
        for w in words { withUnsafeBytes(of: w.littleEndian) { body.append(contentsOf: $0) } }
        body.append(data)
        var msg = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { msg.append(contentsOf: $0) } }
        u32(1)  // VD_AGENT_PROTOCOL
        u32(type.rawValue)
        msg.append(contentsOf: [UInt8](repeating: 0, count: 8))  // opaque
        u32(UInt32(body.count))
        msg.append(body)
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        var at = 0
        while at < msg.count {
            let n = min(Self.maxChunk, msg.count - at)
            var chunk = Data()
            withUnsafeBytes(of: Self.clientPort.littleEndian) { chunk.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(n).littleEndian) { chunk.append(contentsOf: $0) }
            chunk.append(msg[msg.startIndex + at ..< msg.startIndex + at + n])
            let ok = chunk.withUnsafeBytes { p -> Bool in
                var off = 0
                while off < p.count {
                    let w = Glibc.write(fd, p.baseAddress! + off, p.count - off)
                    if w <= 0 { return false }
                    off += w
                }
                return true
            }
            if !ok { return }
            at += n
        }
    }

    private func readExact(_ s: Int32, _ n: Int) -> Data? {
        var out = Data(count: n)
        var got = 0
        let ok = out.withUnsafeMutableBytes { p -> Bool in
            while got < n {
                let r = Glibc.read(s, p.baseAddress! + got, n - got)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? out : nil
    }

    /// Chunks (port, size, payload) carry agent messages (20-byte header,
    /// then the body), which may span several chunks.
    private func readLoop(_ s: Int32) {
        var pending = Data()
        while true {
            guard let head = readExact(s, 8) else { return }
            let size = Int(head.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) })
            guard size <= 65536, let chunk = readExact(s, size) else { return }
            pending.append(chunk)
            while pending.count >= 20 {
                let bodySize = Int(pending.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) })
                guard bodySize <= Self.maxText + 64 else { return }
                guard pending.count >= 20 + bodySize else { break }
                let type = pending.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
                let body = pending.subdata(in: pending.startIndex + 20 ..< pending.startIndex + 20 + bodySize)
                pending = pending.subdata(in: pending.startIndex + 20 + bodySize ..< pending.endIndex)
                handle(type, body)
            }
        }
    }

    private func word(_ d: Data, _ i: Int) -> UInt32? {
        guard d.count >= (i + 1) * 4 else { return nil }
        return d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) }
    }

    private func handle(_ type: UInt32, _ body: Data) {
        switch Msg(rawValue: type) {
        case .clipboardRequest:
            // The guest pastes what the host offered.
            guard word(body, 0) == Self.utf8Text, let text = lock.withLock({ hostText }) else { return }
            send(.clipboard, [Self.utf8Text], data: Data(text.utf8))
        case .clipboardGrab:
            // The guest copied: ask for its text if it has some.
            let types = (0..<body.count / 4).compactMap { word(body, $0) }
            if types.contains(Self.utf8Text) { send(.clipboardRequest, [Self.utf8Text]) }
        case .clipboard:
            guard word(body, 0) == Self.utf8Text, body.count > 4, body.count - 4 <= Self.maxText else { return }
            var text = String(decoding: body.subdata(in: body.startIndex + 4 ..< body.endIndex), as: UTF8.self)
            if text.hasSuffix("\0") { text.removeLast() }
            lock.withLock {
                pendingGuestText = text
                hostText = text
            }
            onGuestText?()
        default:
            break
        }
    }
}

/// The Windows clipboard's text, and setting it (window thread, `hwnd` its owner).
enum WindowsClipboard {
    static func text(owner hwnd: HWND?) -> String? {
        guard OpenClipboard(hwnd) else { return nil }
        defer { CloseClipboard() }
        guard let h = GetClipboardData(UINT(CF_UNICODETEXT)), let p = GlobalLock(h) else { return nil }
        defer { GlobalUnlock(h) }
        return String(decodingCString: p.assumingMemoryBound(to: UInt16.self), as: UTF16.self)
    }

    /// Returns the clipboard's sequence number after setting it.
    static func set(_ text: String, owner hwnd: HWND?) -> DWORD {
        let units = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf16) + [0]
        guard OpenClipboard(hwnd) else { return 0 }
        defer { CloseClipboard() }
        EmptyClipboard()
        guard let mem = GlobalAlloc(UINT(GMEM_MOVEABLE), SIZE_T(units.count * 2)), let p = GlobalLock(mem) else { return 0 }
        units.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        GlobalUnlock(mem)
        if SetClipboardData(UINT(CF_UNICODETEXT), mem) == nil { GlobalFree(mem) }
        return GetClipboardSequenceNumber()
    }
}
