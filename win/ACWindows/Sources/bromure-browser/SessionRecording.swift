import Foundation
import WinSDK

/// Session Recording (macOS: TraceBridge, TraceStore, TraceView): the
/// guest's trace extension sends each HTTP request (vsock 5900, the
/// image's trace-agent.py: newline-delimited TraceEvent JSON, an event
/// replacing an earlier one with its id), kept in memory while recording;
/// the viewer (ui/trace.html) shows them live; when the session ends the
/// recording is saved (JSON, macOS's export) or discarded.
final class SessionRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [String] = []
    private var events: [String: [String: Any]] = [:]
    private var recording: Bool
    /// The claimed profile records (its Session Recording isn't Disabled).
    private(set) var enabled = false
    private var viewer: WebWindow?
    private let title: String
    private let log: (String) -> Void
    static let maxEvents = 50_000

    init(title: String, log: @escaping (String) -> Void) {
        recording = false
        self.title = title
        self.log = log
    }

    var isRecording: Bool { lock.withLock { recording } }

    /// The claimed profile's Session Recording (a warm VM gets it at claim).
    func configure(enabled on: Bool, autoStart: Bool) {
        lock.withLock { enabled = on; recording = on && autoStart }
    }
    var count: Int { lock.withLock { order.count } }

    func setRecording(_ on: Bool) {
        lock.withLock { recording = on }
        log("recording: \(on ? "on" : "paused")")
        viewer?.send(["type": "state", "recording": on])
    }

    func port() -> JSONLinePort {
        JSONLinePort(port: 5900, name: "trace", maxMessage: 4 << 20, log: log) { [weak self] msg, _ in
            self?.received(msg)
        }
    }

    private func received(_ e: [String: Any]) {
        guard let id = e["id"] as? String, e["url"] is String, e["method"] is String else { return }
        let v = lock.withLock { () -> WebWindow? in
            guard enabled, recording else { return nil }
            if events[id] == nil {
                guard order.count < Self.maxEvents else { return nil }
                order.append(id)
            }
            events[id] = e
            return viewer
        }
        v?.send(["type": "event", "event": e])
        let n = count
        if n == 1 || n % 100 == 0 { log("recording: \(n) request(s)") }
    }

    var all: [[String: Any]] { lock.withLock { order.compactMap { events[$0] } } }

    func clear() { lock.withLock { order.removeAll(); events.removeAll() } }

    // MARK: The viewer

    func showViewer(owner: HWND?) {
        if let v = lock.withLock({ viewer }) { v.bringToFront(); return }
        let w = WebWindow(.init(title: "Session recording \u{2014} " + title, page: "trace.html", width: 1180, height: 760,
                                minWidth: 760, minHeight: 480, owner: owner))
        w.onMessage = { [weak self] w, m in self?.handle(w, m) }
        w.onClose = { [weak self] in self?.lock.withLock { self?.viewer = nil } }
        lock.withLock { viewer = w }
        w.send(["type": "init", "events": all, "recording": isRecording, "session": title])
        w.show()
    }

    private func handle(_ w: WebWindow, _ m: [String: Any]) {
        switch m["type"] as? String {
        case "record": setRecording(m["on"] as? Bool ?? true)
        case "clear": clear(); w.send(["type": "init", "events": [] as [Any], "recording": isRecording, "session": title])
        case "export": save(owner: w.hwnd)
        default: break
        }
    }

    // MARK: Save

    /// Windows' Save dialog, then the events as JSON (macOS's exportAsJSON). True when saved.
    @discardableResult
    func save(owner: HWND?) -> Bool {
        let events = all
        guard !events.isEmpty, let data = try? JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys]) else { return false }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        var file = Array("Bromure recording \(stamp).json".utf16) + [WCHAR](repeating: 0, count: 1024)
        let filter = Array("JSON (*.json)".utf16) + [0] + Array("*.json".utf16) + [0, 0]
        let ext = Array("json".utf16) + [0]
        let ok = filter.withUnsafeBufferPointer { f in
            ext.withUnsafeBufferPointer { e in
                file.withUnsafeMutableBufferPointer { b -> Bool in
                    var ofn = OPENFILENAMEW()
                    ofn.lStructSize = DWORD(MemoryLayout<OPENFILENAMEW>.size)
                    ofn.hwndOwner = owner
                    ofn.lpstrFilter = f.baseAddress
                    ofn.lpstrFile = b.baseAddress
                    ofn.nMaxFile = DWORD(b.count)
                    ofn.lpstrDefExt = e.baseAddress
                    ofn.Flags = DWORD(OFN_EXPLORER | OFN_OVERWRITEPROMPT | OFN_NOCHANGEDIR)
                    return GetSaveFileNameW(&ofn)
                }
            }
        }
        guard ok else { return false }
        let path = String(decodingCString: file, as: UTF16.self)
        do {
            try data.write(to: URL(fileURLWithPath: path))
            log("recording: \(events.count) requests saved to \(path)")
            return true
        } catch {
            FirstRun.message("The recording couldn't be saved:\n\n\(error)")
            return false
        }
    }

    /// The session ended: save or discard what was recorded (macOS asks too).
    func finish() {
        viewer?.close()
        let n = count
        guard n > 0 else { return }
        let t = Array("Bromure".utf16) + [0]
        let q = Array("This session recorded \(n) request\(n == 1 ? "" : "s"). Save the recording?\n\nIt is discarded otherwise.".utf16) + [0]
        if MessageBoxW(nil, q, t, UINT(MB_YESNO | MB_ICONQUESTION)) == IDYES { save(owner: nil) }
        clear()
    }
}
