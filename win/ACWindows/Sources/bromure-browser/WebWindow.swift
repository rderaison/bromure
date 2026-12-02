import CWebView
import Foundation
import WinSDK

/// One of the app's own windows (the profile settings, the launch picker),
/// Windows 11 style: a native top-level window (Mica, the system caption,
/// snap) whose content is a page of `ui/` in a WebView2, on its own thread.
/// The page and the program talk in JSON objects: `onMessage` gets the
/// page's (on the window's thread, where file dialogs and message boxes
/// belong), `send` posts to it from anywhere.
final class WebWindow: @unchecked Sendable {
    struct Options {
        var title = "Bromure"
        var page: String
        /// Client size, in DIPs.
        var width: Int32 = 900
        var height: Int32 = 640
        var minWidth: Int32 = 0
        var minHeight: Int32 = 0
        var resizable = true
        /// Centered on this window (or the screen).
        var owner: HWND?
        /// No caption: the page draws its own (the launch picker's band).
        var captionless = false
    }

    let options: Options
    private(set) var hwnd: HWND?
    private var view: OpaquePointer?
    private let lock = NSLock()
    private var outbox: [String] = []
    private var ready = false
    private var pendingBeforeReady: [String] = []
    private var thread: Thread?
    var onMessage: ((WebWindow, [String: Any]) -> Void)?
    var onClose: (() -> Void)?
    private var closed = false

    private static let wmSend = UINT(WM_APP) + 41
    private static let wmClose = UINT(WM_APP) + 42
    private static let lock = NSLock()
    private static var windows: [Int: WebWindow] = [:]

    init(_ options: Options) { self.options = options }

    /// Where the pages are: ui\ beside the program (BROMURE_UI_DIR: another
    /// folder, while editing them).
    static var uiFolder: String {
        if let d = ProcessInfo.processInfo.environment["BROMURE_UI_DIR"], !d.isEmpty { return d }
        var buf = [WCHAR](repeating: 0, count: 4096)
        let n = GetModuleFileNameW(nil, &buf, DWORD(buf.count))
        let exe = String(decoding: buf[0..<Int(n)], as: UTF16.self)
        return (exe as NSString).deletingLastPathComponent + "\\ui"
    }

    func show() {
        let t = Thread { [self] in run() }
        t.name = "bromure-ui"
        t.stackSize = 1 << 20
        thread = t
        t.start()
    }

    /// To the page (queued until it's loaded).
    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8) else { return }
        let h: HWND? = lock.withLock {
            if !ready { pendingBeforeReady.append(json); return nil }
            outbox.append(json)
            return hwnd
        }
        if let h { PostMessageW(h, Self.wmSend, 0, 0) }
    }

    func close() {
        if let h = lock.withLock({ hwnd }) { PostMessageW(h, Self.wmClose, 0, 0) }
    }

    /// The client area this many DIPs high (the page's own height).
    func setClientHeight(_ dips: Int32) {
        guard let h = lock.withLock({ hwnd }) else { return }
        let dpi = Int32(GetDpiForWindow(h))
        var c = RECT(), w = RECT()
        GetClientRect(h, &c)
        GetWindowRect(h, &w)
        let extra = (w.bottom - w.top) - (c.bottom - c.top)
        let height = dips * dpi / 96 + extra
        guard height != w.bottom - w.top else { return }
        SetWindowPos(h, nil, 0, 0, w.right - w.left, height, UINT(SWP_NOZORDER | SWP_NOMOVE | SWP_NOACTIVATE))
    }

    func bringToFront() {
        guard let h = lock.withLock({ hwnd }) else { return }
        if IsIconic(h) { ShowWindow(h, SW_RESTORE) }
        SetForegroundWindow(h)
    }

    private static let className: [WCHAR] = {
        let name = Array("BromureWebWindow".utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))
        wc.hIcon = LoadIconW(GetModuleHandleW(nil), UnsafePointer<WCHAR>(bitPattern: 1))
        // Black: what Mica draws over where the frame extends.
        wc.hbrBackground = GetStockObject(BLACK_BRUSH)?.assumingMemoryBound(to: HBRUSH__.self)
        wc.lpfnWndProc = { hwnd, msg, wp, lp in
            let w = WebWindow.lock.withLock { WebWindow.windows[Int(bitPattern: UnsafeRawPointer(hwnd))] }
            return w?.proc(hwnd!, msg, wp, lp) ?? DefWindowProcW(hwnd, msg, wp, lp)
        }
        name.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        return name
    }()

    private func proc(_ h: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT {
        switch Int32(msg) {
        case WM_SIZE:
            bromure_webview_resize(view)
            return 0
        case WM_NCCALCSIZE where options.captionless && wp != 0:
            // No frame or caption (the page draws its own band), the
            // window's shadow and snap kept.
            return 0
        case WM_SETFOCUS:
            bromure_webview_focus(view)
            return 0
        case WM_GETMINMAXINFO:
            let dpi = Int32(GetDpiForWindow(h))
            if let mm = UnsafeMutablePointer<MINMAXINFO>(bitPattern: Int(lp)), options.minWidth > 0 {
                var r = RECT(left: 0, top: 0, right: options.minWidth * dpi / 96, bottom: options.minHeight * dpi / 96)
                AdjustWindowRectExForDpi(&r, style, false, 0, UINT(dpi))
                mm.pointee.ptMinTrackSize = POINT(x: r.right - r.left, y: r.bottom - r.top)
            }
            return 0
        case WM_DPICHANGED:
            if let r = UnsafePointer<RECT>(bitPattern: Int(lp))?.pointee {
                SetWindowPos(h, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, UINT(SWP_NOZORDER | SWP_NOACTIVATE))
            }
            return 0
        case WM_SETTINGCHANGE:
            // Light or dark changed: the frame, and the page.
            let dark = bromure_system_dark() != 0
            bromure_window_backdrop(h, dark ? 1 : 0, options.captionless ? 0 : 1)
            send(["type": "theme", "dark": dark, "accent": Self.accentHex])
            return DefWindowProcW(h, msg, wp, lp)
        case Int32(Self.wmSend):
            let out = lock.withLock { () -> [String] in defer { outbox.removeAll() }; return outbox }
            for j in out { _ = j.withCString(encodedAs: UTF16.self) { bromure_webview_post(view, $0) } }
            return 0
        case Int32(Self.wmClose):
            DestroyWindow(h)
            return 0
        case WM_CLOSE:
            // The page decides (an unsaved settings window cancels).
            if lock.withLock({ ready }) {
                send(["type": "closeRequested"])
            } else {
                DestroyWindow(h)
            }
            return 0
        case WM_DESTROY:
            bromure_webview_destroy(view)
            view = nil
            PostQuitMessage(0)
            return 0
        default:
            return DefWindowProcW(h, msg, wp, lp)
        }
    }

    private var style: DWORD {
        var s = DWORD(WS_OVERLAPPED) | DWORD(WS_CAPTION) | DWORD(WS_SYSMENU) | DWORD(WS_MINIMIZEBOX)
        if options.resizable { s |= DWORD(WS_THICKFRAME) | DWORD(WS_MAXIMIZEBOX) }
        return s
    }

    static var accentHex: String { String(format: "#%06X", bromure_system_accent()) }

    private func run() {
        CoInitializeEx(nil, DWORD(COINIT_APARTMENTTHREADED.rawValue))
        defer { CoUninitialize() }
        _ = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
        let o = options
        // Size and place on the owner's (or the cursor's) monitor.
        var anchor = RECT()
        var pt = POINT()
        if let owner = o.owner { GetWindowRect(owner, &anchor) } else { GetCursorPos(&pt) }
        let mon = o.owner.map { MonitorFromWindow($0, DWORD(MONITOR_DEFAULTTONEAREST)) }
            ?? MonitorFromPoint(pt, DWORD(MONITOR_DEFAULTTONEAREST))
        var mi = MONITORINFO()
        mi.cbSize = DWORD(MemoryLayout<MONITORINFO>.size)
        GetMonitorInfoW(mon, &mi)
        let exStyle = DWORD(WS_EX_NOREDIRECTIONBITMAP)
        var st = style
        if o.captionless { st = DWORD(WS_OVERLAPPED) | DWORD(WS_CAPTION) | DWORD(WS_SYSMENU) | DWORD(WS_MINIMIZEBOX) }
        let title = Array(o.title.utf16) + [0]
        // Made hidden on its monitor, then sized for that monitor's DPI.
        guard let hwnd = CreateWindowExW(exStyle, Self.className, title, st, mi.rcWork.left, mi.rcWork.top, 100, 100,
                                         nil, nil, GetModuleHandleW(nil), nil) else { return }
        Self.lock.withLock { Self.windows[Int(bitPattern: UnsafeRawPointer(hwnd))] = self }
        lock.withLock { self.hwnd = hwnd }
        let dpi = Int32(GetDpiForWindow(hwnd))
        var r = RECT(left: 0, top: 0, right: o.width * dpi / 96, bottom: o.height * dpi / 96)
        if !o.captionless { AdjustWindowRectExForDpi(&r, st, false, exStyle, UINT(dpi)) }
        let w = r.right - r.left, h = r.bottom - r.top
        let area = o.owner != nil ? anchor : mi.rcWork
        let x = area.left + (area.right - area.left - w) / 2
        let y = max(mi.rcWork.top, area.top + (area.bottom - area.top - h) / 2)
        SetWindowPos(hwnd, nil, x, y, w, h, UINT(SWP_NOZORDER | SWP_NOACTIVATE))
        let dark = bromure_system_dark() != 0
        bromure_window_backdrop(hwnd, dark ? 1 : 0, o.captionless ? 0 : 1)

        let data = BrowserPaths.localAppData + "\\bromure\\webview"
        let me = Unmanaged.passUnretained(self).toOpaque()
        let devtools: Int32 = ProcessInfo.processInfo.environment["BROMURE_UI_DEVTOOLS"] != nil ? 1 : 0
        view = data.withCString(encodedAs: UTF16.self) { d in
            Self.uiFolder.withCString(encodedAs: UTF16.self) { f in
                o.page.withCString(encodedAs: UTF16.self) { p in
                    bromure_webview_create(hwnd, d, f, p, { ctx, json in
                        let me = Unmanaged<WebWindow>.fromOpaque(ctx!).takeUnretainedValue()
                        me.received(String(decodingCString: json!, as: UTF16.self))
                    }, { ctx, hr in
                        let me = Unmanaged<WebWindow>.fromOpaque(ctx!).takeUnretainedValue()
                        if hr < 0 { me.failed(hr) }
                    }, me, devtools)
                }
            }
        }
        if view == nil {
            failed(-1)
            DestroyWindow(hwnd)
        } else {
            ShowWindow(hwnd, SW_SHOW)
            SetForegroundWindow(hwnd)
        }
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
        Self.lock.withLock { _ = Self.windows.removeValue(forKey: Int(bitPattern: UnsafeRawPointer(hwnd))) }
        let notify = lock.withLock { () -> Bool in
            defer { closed = true; self.hwnd = nil }
            return !closed
        }
        if notify { onClose?() }
    }

    private func failed(_ hr: Int32) {
        FirstRun.message(String(format: "This window needs Microsoft Edge WebView2, which didn't start (0x%08X). It comes with Windows 11; on Windows 10, install it from https://go.microsoft.com/fwlink/p/?LinkId=2124703", UInt32(bitPattern: hr)))
    }

    private func received(_ json: String) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if type == "loaded" {
            // The page is listening: what was sent before, then the theme.
            let (h, pending) = lock.withLock { () -> (HWND?, [String]) in
                ready = true
                outbox.append(contentsOf: pendingBeforeReady)
                pendingBeforeReady.removeAll()
                return (hwnd, outbox)
            }
            send(["type": "theme", "dark": bromure_system_dark() != 0, "accent": Self.accentHex])
            if let h, !pending.isEmpty { PostMessageW(h, Self.wmSend, 0, 0) }
            return
        }
        if type == "close" { if let h = lock.withLock({ hwnd }) { DestroyWindow(h) }; return }
        onMessage?(self, obj)
    }
}
