import CWinPlatform
import Foundation
import WinSDK

/// The app's notification-area icon (macOS: its Dock icon). The app keeps
/// running with no window, a VM warm for the next. A click opens a window
/// (the profile used last); its menu has every profile and Quit. A second
/// launch hands its request to the running one (WM_COPYDATA to the tray's
/// hidden window), as clicking the Dock icon does.
final class Tray: @unchecked Sendable {
    static let windowClass = "BromureBrowserTray"
    private static let callbackMessage = UINT(WM_APP + 1)
    private static let copyKind: ULONG_PTR = 0xB201

    /// Open a window of this profile (nil: the one used last).
    var onOpen: ((String?) -> Void)?
    var onQuit: (() -> Void)?
    /// The menu's profiles (names).
    var profiles: (() -> [String])?
    var onCheckUpdates: (() -> Void)?
    /// The automation server's switch (macOS: Settings > Automation).
    var automationOn: (() -> Bool)?
    var onToggleAutomation: (() -> Void)?

    private var hwnd: HWND?
    private var icon: HICON?
    private var taskbarCreated: UINT = 0
    private var thread: Thread?

    /// A running instance's tray window, if there's one.
    static func running() -> HWND? {
        let c = Array(windowClass.utf16) + [0]
        return FindWindowW(c, nil)
    }

    /// Asks the running instance to open a window (of `profile`).
    static func forward(to h: HWND, profile: String?) {
        // This launch may bring a window forward; let the running one do it.
        _ = AllowSetForegroundWindow(DWORD.max)  // ASFW_ANY
        var bytes = Array((profile ?? "").utf8)
        bytes.withUnsafeMutableBytes { p in
            var cds = COPYDATASTRUCT(dwData: copyKind, cbData: DWORD(p.count), lpData: p.baseAddress)
            _ = withUnsafeMutablePointer(to: &cds) {
                SendMessageW(h, UINT(WM_COPYDATA), 0, LPARAM(Int(bitPattern: UnsafeRawPointer($0))))
            }
        }
    }

    func start() {
        Self.lock.withLock { Self.current = self }
        let t = Thread { [self] in run() }
        t.name = "tray"
        t.start()
        thread = t
    }

    func stop() {
        if let hwnd { PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0) }
    }

    private static var instances: [Int: Tray] = [:]
    private static let lock = NSLock()

    private func run() {
        let cls = Array(Self.windowClass.utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.lpfnWndProc = { h, msg, wp, lp in
            let me = Tray.lock.withLock { Tray.instances[Int(bitPattern: UnsafeRawPointer(h))] }
            if let me, let r = me.handle(h!, msg, wp, lp) { return r }
            return DefWindowProcW(h, msg, wp, lp)
        }
        cls.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        let title = Array("Bromure".utf16) + [0]
        // A hidden top-level window (not message-only: a second instance finds it).
        guard let h = CreateWindowExW(DWORD(WS_EX_TOOLWINDOW), cls, title, DWORD(WS_POPUP), 0, 0, 0, 0, nil, nil,
                                      GetModuleHandleW(nil), nil) else { return }
        hwnd = h
        Self.lock.withLock { Self.instances[Int(bitPattern: UnsafeRawPointer(h))] = self }
        taskbarCreated = RegisterWindowMessageW(Array("TaskbarCreated".utf16) + [0])
        // Bromure's icon (the program's resource 1) at the tray's size; a
        // drawn one if the program has none.
        let s = GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForSystem())
        icon = LoadImageW(GetModuleHandleW(nil), UnsafePointer<WCHAR>(bitPattern: 1), UINT(IMAGE_ICON), s, s, 0)
            .map { HICON(OpaquePointer($0)) }
            ?? Self.makeIcon()
        addIcon()
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
    }

    private static weak var current: Tray?

    /// A Windows notification from the tray icon (a download blocked...); a
    /// message box without one.
    static func notify(title: String, text: String, warning: Bool) {
        guard let t = lock.withLock({ current }), let h = t.hwnd else {
            FirstRun.message(title + "\n\n" + text, icon: warning ? MB_ICONWARNING : MB_ICONINFORMATION)
            return
        }
        var nid = t.notifyData()
        nid.uFlags = UINT(NIF_INFO)
        nid.dwInfoFlags = DWORD(warning ? NIIF_WARNING : NIIF_INFO)
        withUnsafeMutableBytes(of: &nid.szInfoTitle) { p in
            for (i, c) in Array(title.utf16.prefix(63)).enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        withUnsafeMutableBytes(of: &nid.szInfo) { p in
            for (i, c) in Array(text.utf16.prefix(255)).enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        nid.hWnd = h
        Shell_NotifyIconW(DWORD(NIM_MODIFY), &nid)
    }

    private func notifyData() -> NOTIFYICONDATAW {
        var nid = NOTIFYICONDATAW()
        nid.cbSize = DWORD(MemoryLayout<NOTIFYICONDATAW>.size)
        nid.hWnd = hwnd
        nid.uID = 1
        nid.uFlags = UINT(NIF_MESSAGE | NIF_ICON | NIF_TIP)
        nid.uCallbackMessage = Self.callbackMessage
        nid.hIcon = icon
        withUnsafeMutableBytes(of: &nid.szTip) { p in
            let tip = Array("Bromure".utf16)
            for (i, c) in tip.enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        return nid
    }

    private func addIcon() {
        var nid = notifyData()
        Shell_NotifyIconW(DWORD(NIM_ADD), &nid)
    }

    private func handle(_ h: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch msg {
        case Self.callbackMessage:
            switch Int32(lp & 0xffff) {
            case WM_LBUTTONUP: onOpen?(nil)
            case WM_RBUTTONUP, WM_CONTEXTMENU: showMenu(h)
            default: break
            }
            return 0
        case UINT(WM_COPYDATA):
            guard let cds = UnsafePointer<COPYDATASTRUCT>(bitPattern: Int(lp))?.pointee, cds.dwData == Self.copyKind,
                  cds.cbData < 4096 else { return 0 }
            let name = cds.cbData == 0 || cds.lpData == nil ? "" :
                String(decoding: UnsafeRawBufferPointer(start: cds.lpData, count: Int(cds.cbData)), as: UTF8.self)
            onOpen?(name.isEmpty ? nil : name)
            return 1
        case UINT(WM_COMMAND) where lp == 0:
            let id = Int(wp & 0xffff)
            if id == 1 { onQuit?() } else if id == 2 { onOpen?(nil) } else if id == 3 { onCheckUpdates?() } else if id == 4 { onToggleAutomation?() } else if id >= 100, let names = profiles?(), id - 100 < names.count {
                onOpen?(names[id - 100])
            }
            return 0
        case UINT(WM_CLOSE):
            var nid = notifyData()
            Shell_NotifyIconW(DWORD(NIM_DELETE), &nid)
            DestroyWindow(h)
            return 0
        case UINT(WM_DESTROY):
            Self.lock.withLock { _ = Self.instances.removeValue(forKey: Int(bitPattern: UnsafeRawPointer(h))) }
            PostQuitMessage(0)
            return 0
        default:
            if msg == taskbarCreated { addIcon(); return 0 }  // Explorer restarted
            return nil
        }
    }

    private func showMenu(_ h: HWND) {
        guard let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        func item(_ id: Int, _ title: String, flags: Int32 = 0) {
            var t = Array(title.replacingOccurrences(of: "&", with: "&&").utf16) + [0]
            AppendMenuW(menu, UINT(MF_STRING) | UINT(flags), UINT_PTR(id), &t)
        }
        item(2, "New window", flags: MF_DEFAULT)
        let names = profiles?() ?? []
        if names.count > 1 {
            AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
            for (i, n) in names.enumerated().prefix(100) { item(100 + i, "New window as " + n) }
        }
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        item(4, "Automation server (127.0.0.1:9222)", flags: automationOn?() == true ? MF_CHECKED : 0)
        item(3, "Check for updates")
        item(1, "Quit Bromure")
        var pt = POINT()
        GetCursorPos(&pt)
        SetForegroundWindow(h)  // so the menu closes when clicking elsewhere
        TrackPopupMenu(menu, UINT(TPM_RIGHTBUTTON | TPM_BOTTOMALIGN), pt.x, pt.y, 0, h, nil)
        PostMessageW(h, UINT(WM_NULL), 0, 0)
    }

    /// Bromure's mark, drawn: a blue rounded square with a white "B".
    private static func makeIcon() -> HICON? {
        let size = Int32(GetSystemMetrics(SM_CXSMICON) * 2)
        var bi = BITMAPINFO()
        bi.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
        bi.bmiHeader.biWidth = size
        bi.bmiHeader.biHeight = -size
        bi.bmiHeader.biPlanes = 1
        bi.bmiHeader.biBitCount = 32
        var bits: UnsafeMutableRawPointer?
        let screen = GetDC(nil)
        defer { ReleaseDC(nil, screen) }
        guard let color = CreateDIBSection(screen, &bi, UINT(DIB_RGB_COLORS), &bits, nil, 0) else { return nil }
        defer { DeleteObject(color) }
        let dc = CreateCompatibleDC(screen)
        let old = SelectObject(dc, color)
        let s = Float(size)
        bromure_fill_round_rect(dc, 0, 0, s, s, s * 0.22, 0xFF0F6CBD, 0, 0)
        let face = Array("Segoe UI Semibold".utf16) + [0]
        let font = CreateFontW(-Int32(Double(size) * 0.7), 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DWORD(DEFAULT_CHARSET),
                               DWORD(OUT_DEFAULT_PRECIS), DWORD(CLIP_DEFAULT_PRECIS), DWORD(ANTIALIASED_QUALITY),
                               DWORD(DEFAULT_PITCH), face)
        let of = SelectObject(dc, font)
        SetBkMode(dc, TRANSPARENT)
        SetTextColor(dc, 0x00FFFFFF)
        var r = RECT(left: 0, top: 0, right: size, bottom: size)
        var b = Array("B".utf16) + [0]
        DrawTextW(dc, &b, -1, &r, UINT(DT_SINGLELINE | DT_CENTER | DT_VCENTER))
        SelectObject(dc, of)
        DeleteObject(font)
        SelectObject(dc, old)
        DeleteDC(dc)
        // GDI's text leaves alpha 0: the square's pixels are opaque.
        if let bits {
            let px = bits.bindMemory(to: UInt32.self, capacity: Int(size * size))
            // Inside the square (the fill wrote alpha), text pixels have alpha 0
            // but a colour: make every coloured pixel opaque.
            for i in 0..<Int(size * size) where px[i] & 0x00FF_FFFF != 0 && px[i] >> 24 == 0 { px[i] |= 0xFF00_0000 }
        }
        guard let mask = CreateBitmap(size, size, 1, 1, nil) else { return nil }
        defer { DeleteObject(mask) }
        var ii = ICONINFO(fIcon: true, xHotspot: 0, yHotspot: 0, hbmMask: mask, hbmColor: color)
        return CreateIconIndirect(&ii)
    }
}
