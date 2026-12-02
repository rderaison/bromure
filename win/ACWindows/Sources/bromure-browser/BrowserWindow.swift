import CVirtioGPU
import CWinPlatform
import Foundation
import WinSDK

/// The session's window, on a thread of its own with its message loop.
///
/// With native chrome (macOS's native tabs, the default), the frame draws a
/// tab strip and a toolbar (back, forward, reload, the address field) fed by
/// the guest's tab-agent (TabLink), and the guest's view is a child window
/// below them; the guest's display is taller than that view by Chromium's own
/// tab strip and toolbar, which the presenter crops away. Without it the
/// frame is the guest's view.
///
/// The view presents the virtio-gpu's scanout (Direct3D, else a GDI blit)
/// and sends the mouse, keyboard and wheel to the guest.
final class BrowserWindow: @unchecked Sendable {
    private(set) weak var session: BrowserSession?
    private var hwnd: HWND?          // the frame
    private var surface: HWND?       // the guest's view (the frame itself without native chrome)
    private var edit: HWND?          // the address field
    private var thread: Thread?
    private var buttons = 0
    private var cursor: HCURSOR?
    private var pendingResize: (UInt32, UInt32)?
    private let title: String
    private let initialWidth: Int32, initialHeight: Int32
    private var closed: (() -> Void)?
    /// The app's "New window" (the system menu, Ctrl+Alt+Shift+N, or the
    /// guest's Ctrl+N with native chrome).
    var onNewWindow: (() -> Void)?
    private static let newWindowCommand: WPARAM = 0x0100
    private static let guestClipboardMessage = UINT(WM_APP + 1)
    private static let tabsChangedMessage = UINT(WM_APP + 2)
    private static let shortcutMessage = UINT(WM_APP + 3)
    private var ownClipboardSequence: DWORD = 0

    // Native chrome.
    private var nativeChrome: Bool { session?.options.nativeChrome == true }
    private var scale = 1.0
    private var font: HFONT?
    private var shownTabs: [GuestTab] = []
    private var hadTabs = false
    private var tabRects: [(id: String, tab: RECT, close: RECT)] = []
    private var plusRect = RECT(), backRect = RECT(), forwardRect = RECT(), reloadRect = RECT()
    private let shortcutsLock = NSLock()
    private var shortcuts: [String] = []
    private var trackingLeave = false
    /// Decoded favicons, by tab (the bytes they came from, to notice a change).
    private var icons: [String: (data: Data, bitmap: HBITMAP)] = [:]

    init(session: BrowserSession, title: String, width: UInt32, height: UInt32, onClose: @escaping () -> Void) {
        self.session = session
        self.title = title
        self.initialWidth = Int32(width)
        self.initialHeight = Int32(height)
        self.closed = onClose
    }

    func show() {
        let t = Thread { [self] in run() }
        t.name = "browser-window"
        t.start()
        thread = t
    }

    /// Tests: `text` typed in the address field and entered (window thread).
    private static let testAddressMessage = UINT(WM_APP + 4)
    private var testAddress = ""
    func testEnterAddress(_ text: String) {
        testAddress = text
        if let hwnd { PostMessageW(hwnd, Self.testAddressMessage, 0, 0) }
    }

    /// The guest copied text: put on the Windows clipboard by the window's thread.
    func guestClipboardArrived() {
        if let hwnd { PostMessageW(hwnd, Self.guestClipboardMessage, 0, 0) }
    }

    func close() { if let hwnd { PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0) } }

    func repaint() { if let surface { InvalidateRect(surface, nil, false) } }

    /// The guest's tabs changed (TabLink's thread).
    func tabsChanged() { if let hwnd { PostMessageW(hwnd, Self.tabsChangedMessage, 0, 0) } }

    /// A browser shortcut the guest's window manager bounced to the host.
    func shortcut(_ key: String) {
        shortcutsLock.withLock { shortcuts.append(key) }
        if let hwnd { PostMessageW(hwnd, Self.shortcutMessage, 0, 0) }
    }

    // MARK: From the device (worker thread)

    func scanoutChanged(scanout: UInt32, damage: bvgpu_rect) {
        guard scanout == 0, let surface else { return }
        InvalidateRect(surface, nil, false)
    }

    func cursorChanged(image: UnsafePointer<UInt8>?, hotX: UInt32, hotY: UInt32) {
        guard let image, let surface else { return }
        // A 64x64 BGRA cursor: an icon from a 32-bit DIB with alpha.
        var bi = BITMAPV5HEADER()
        bi.bV5Size = DWORD(MemoryLayout<BITMAPV5HEADER>.size)
        bi.bV5Width = 64
        bi.bV5Height = -64
        bi.bV5Planes = 1
        bi.bV5BitCount = 32
        bi.bV5Compression = DWORD(BI_BITFIELDS)
        bi.bV5RedMask = 0x00ff_0000
        bi.bV5GreenMask = 0x0000_ff00
        bi.bV5BlueMask = 0x0000_00ff
        bi.bV5AlphaMask = 0xff00_0000
        var bits: UnsafeMutableRawPointer?
        let dc = GetDC(nil)
        let color = withUnsafePointer(to: &bi) {
            $0.withMemoryRebound(to: BITMAPINFO.self, capacity: 1) { CreateDIBSection(dc, $0, UINT(DIB_RGB_COLORS), &bits, nil, 0) }
        }
        ReleaseDC(nil, dc)
        guard let color, let bits else { return }
        memcpy(bits, image, 64 * 64 * 4)
        let mask = CreateBitmap(64, 64, 1, 1, nil)
        var info = ICONINFO(fIcon: false, xHotspot: DWORD(hotX), yHotspot: DWORD(hotY), hbmMask: mask, hbmColor: color)
        let icon = CreateIconIndirect(&info)
        DeleteObject(color)
        DeleteObject(mask)
        let old = cursor
        cursor = icon
        if old != nil { DestroyIcon(old) }
        // Applied by the window's thread on its next WM_SETCURSOR.
        PostMessageW(surface, UINT(WM_SETCURSOR), WPARAM(UInt(bitPattern: Int(bitPattern: surface))), LPARAM(HTCLIENT))
    }

    // MARK: Window thread

    private static let wndProc: WNDPROC = { hwnd, msg, wp, lp in
        let p = GetWindowLongPtrW(hwnd, GWLP_USERDATA)
        guard p != 0, let raw = UnsafeRawPointer(bitPattern: Int(p)) else { return DefWindowProcW(hwnd, msg, wp, lp) }
        return Unmanaged<BrowserWindow>.fromOpaque(raw).takeUnretainedValue().handle(hwnd!, msg, wp, lp)
    }

    private static func register(_ name: String, style: UINT) {
        let instance = GetModuleHandleW(nil)
        let cls = Array(name.utf16) + [0]
        cls.withUnsafeBufferPointer { c in
            var wc = WNDCLASSEXW()
            wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
            wc.style = style
            wc.lpfnWndProc = wndProc
            wc.hInstance = instance
            wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))  // IDC_ARROW
            wc.lpszClassName = c.baseAddress
            RegisterClassExW(&wc)  // fails harmlessly for later windows
        }
    }

    private func wide(_ s: String) -> [WCHAR] { Array(s.utf16) + [0] }

    private var chromeHeight: Int32 { nativeChrome ? Int32((76 * scale).rounded()) : 0 }

    private func run() {
        let instance = GetModuleHandleW(nil)
        Self.register("BromureBrowserWindow", style: UINT(CS_HREDRAW | CS_VREDRAW))
        Self.register("BromureBrowserView", style: UINT(CS_OWNDC))
        scale = Double(GetDpiForSystem()) / 96
        // A view of the initial size, the chrome above it.
        var r = RECT(left: 0, top: 0, right: initialWidth, bottom: initialHeight + chromeHeight)
        let style = DWORD(WS_OVERLAPPEDWINDOW) | DWORD(WS_CLIPCHILDREN)
        AdjustWindowRect(&r, style, false)
        let cls = wide("BromureBrowserWindow"), t = wide(title)
        hwnd = CreateWindowExW(0, cls, t, style, CW_USEDEFAULT, CW_USEDEFAULT, r.right - r.left, r.bottom - r.top,
                               nil, nil, instance, nil)
        guard let hwnd else { return }
        let me = LONG_PTR(Int(bitPattern: Unmanaged.passRetained(self).toOpaque()))
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, me)
        scale = Double(GetDpiForWindow(hwnd)) / 96
        if nativeChrome {
            let vcls = wide("BromureBrowserView"), empty = wide("")
            surface = CreateWindowExW(0, vcls, empty, DWORD(WS_CHILD | WS_VISIBLE), 0, chromeHeight, initialWidth,
                                      initialHeight, hwnd, nil, instance, nil)
            if let surface { SetWindowLongPtrW(surface, GWLP_USERDATA, me) }
            let ecls = wide("EDIT")
            edit = CreateWindowExW(0, ecls, empty, DWORD(WS_CHILD | WS_VISIBLE) | DWORD(ES_AUTOHSCROLL), 0, 0, 100, 20,
                                   hwnd, nil, instance, nil)
            makeFont()
            session?.tabs?.onChange = { [weak self] in self?.tabsChanged() }
            session?.tabs?.onShortcut = { [weak self] in self?.shortcut($0) }
            layout()
            refreshTabs()  // a warm VM's tabs may be known already
        } else {
            surface = hwnd
        }
        if onNewWindow != nil, let menu = GetSystemMenu(hwnd, false) {
            AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
            let label = wide("New window\tCtrl+Alt+Shift+N")
            AppendMenuW(menu, UINT(MF_STRING), UINT_PTR(Self.newWindowCommand), label)
        }
        if session?.files?.canUpload == true { DragAcceptFiles(hwnd, true) }
        if let clipboard = session?.clipboard {
            AddClipboardFormatListener(hwnd)
            clipboard.hostChanged(WindowsClipboard.text(owner: hwnd))
        }
        ShowWindow(hwnd, SW_SHOW)
        UpdateWindow(hwnd)
        if let surface { SetFocus(surface) }
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            // The address field's Enter and Escape.
            if let edit, msg.hwnd == edit, msg.message == UINT(WM_KEYDOWN) {
                if msg.wParam == WPARAM(VK_RETURN) { go(); continue }
                if msg.wParam == WPARAM(VK_ESCAPE) { showActiveURL(force: true); SetFocus(surface); continue }
            }
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
        if let font { DeleteObject(font) }
        Unmanaged.passUnretained(self).release()  // the user data's reference
    }

    private func size(of w: HWND?) -> (Int32, Int32) {
        var r = RECT()
        GetClientRect(w, &r)
        return (r.right - r.left, r.bottom - r.top)
    }

    // MARK: Messages

    private func handle(_ w: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT {
        if w == surface, let r = handleView(w, msg, wp, lp) { return r }
        if w == hwnd, let r = handleFrame(w, msg, wp, lp) { return r }
        return DefWindowProcW(w, msg, wp, lp)
    }

    /// The guest's view: its picture and input.
    private func handleView(_ w: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_PAINT:
            paintView(w)
            return 0
        case WM_ERASEBKGND:
            return 1
        case WM_SIZE:
            let width = UInt32(lp & 0xffff), height = UInt32((lp >> 16) & 0xffff)
            if width > 0 && height > 0 {
                pendingResize = (width, height)
                SetTimer(w, 1, 250, nil)
            }
            if !nativeChrome { return nil }
            return 0
        case WM_TIMER where wp == 1:
            KillTimer(w, 1)
            if let (width, height) = pendingResize { session?.resize(width: width, height: height) }
            pendingResize = nil
            return 0
        case WM_SETCURSOR:
            if (lp & 0xffff) == HTCLIENT, let cursor {
                SetCursor(cursor)
                return 1
            }
            return nil
        case WM_MOUSEMOVE, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_MBUTTONDOWN, WM_MBUTTONUP:
            if msg == UINT(WM_LBUTTONDOWN) || msg == UINT(WM_RBUTTONDOWN) { SetFocus(w) }
            if nativeChrome, !trackingLeave {
                var tme = TRACKMOUSEEVENT(cbSize: DWORD(MemoryLayout<TRACKMOUSEEVENT>.size), dwFlags: DWORD(TME_LEAVE),
                                          hwndTrack: w, dwHoverTime: 0)
                trackingLeave = TrackMouseEvent(&tme)
            }
            var b = 0
            if wp & WPARAM(MK_LBUTTON) != 0 { b |= 1 }
            if wp & WPARAM(MK_RBUTTON) != 0 { b |= 2 }
            if wp & WPARAM(MK_MBUTTON) != 0 { b |= 4 }
            if b != 0 && buttons == 0 { SetCapture(w) }
            if b == 0 && buttons != 0 { ReleaseCapture() }
            buttons = b
            let x = Int16(truncatingIfNeeded: lp & 0xffff), y = Int16(truncatingIfNeeded: (lp >> 16) & 0xffff)
            let (vw, vh) = size(of: w)
            // Over the guest's whole display: the hidden chrome rows are above.
            let inset = Double(session?.options.chromeInset ?? 0)
            if vw > 0 && vh > 0 {
                session?.pointer(x: Double(x) / Double(max(1, vw - 1)),
                                 y: (Double(y) + inset) / max(1, Double(vh) + inset - 1), buttons: b)
            }
            return 0
        case 0x02A3:  // WM_MOUSELEAVE
            trackingLeave = false
            session?.tabs?.parkMouse()
            return 0
        case WM_MOUSEWHEEL:
            session?.wheel(dy: Int(Int16(truncatingIfNeeded: (wp >> 16) & 0xffff)), dx: 0)
            return 0
        case WM_MOUSEHWHEEL:
            session?.wheel(dy: 0, dx: Int(Int16(truncatingIfNeeded: (wp >> 16) & 0xffff)))
            return 0
        case WM_KEYDOWN, WM_KEYUP, WM_SYSKEYDOWN, WM_SYSKEYUP:
            let down = msg == UINT(WM_KEYDOWN) || msg == UINT(WM_SYSKEYDOWN)
            // The app's own shortcut, not the guest's.
            if down, wp == WPARAM(UInt8(ascii: "N")), GetKeyState(VK_CONTROL) < 0, GetKeyState(VK_SHIFT) < 0,
               GetKeyState(VK_MENU) < 0, let onNewWindow {
                onNewWindow()
                return 0
            }
            let scan = Int((lp >> 16) & 0xff), extended = (lp >> 24) & 1 != 0
            if let code = Self.linuxKey(scan: scan, extended: extended, vk: Int(wp)) {
                session?.key(code, down: down)
            }
            return 0  // keep Alt/F10 from opening the window menu
        case WM_KILLFOCUS:
            session?.releaseKeys()
            return nativeChrome ? 0 : nil
        default:
            return nil
        }
    }

    /// The frame: the chrome, the window's life, the clipboard and drops.
    private func handleFrame(_ w: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_PAINT where nativeChrome:
            paintChrome(w)
            return 0
        case WM_ERASEBKGND where nativeChrome:
            return 1
        case WM_SIZE where nativeChrome:
            layout()
            return 0
        case WM_SETFOCUS where nativeChrome:
            if let surface { SetFocus(surface) }
            return 0
        case WM_LBUTTONDOWN where nativeChrome, WM_MBUTTONUP where nativeChrome:
            chromeClick(x: Int32(Int16(truncatingIfNeeded: lp & 0xffff)), y: Int32(Int16(truncatingIfNeeded: (lp >> 16) & 0xffff)),
                        middle: msg == UINT(WM_MBUTTONUP))
            return 0
        case WM_CTLCOLOREDIT where nativeChrome:
            let dc = HDC(OpaquePointer(bitPattern: UInt(wp)))
            SetBkColor(dc, Self.rgb(241, 243, 244))
            SetTextColor(dc, Self.rgb(32, 33, 36))
            return LRESULT(Int(bitPattern: UnsafeRawPointer(Self.brush(241, 243, 244))))
        case Int32(BrowserWindow.testAddressMessage):
            focusAddress()
            if let edit { var t = wide(testAddress); SetWindowTextW(edit, &t) }
            go()
            return 0
        case Int32(BrowserWindow.tabsChangedMessage):
            refreshTabs()
            return 0
        case Int32(BrowserWindow.shortcutMessage):
            let keys = shortcutsLock.withLock { () -> [String] in defer { shortcuts = [] }; return shortcuts }
            for k in keys { runShortcut(k) }
            return 0
        case WM_SYSCOMMAND where (wp & 0xfff0) == Self.newWindowCommand:
            onNewWindow?()
            return 0
        case WM_DROPFILES:
            // Files dropped on the window go to the guest (file-agent puts them in its home folder).
            let drop = HDROP(OpaquePointer(bitPattern: UInt(wp)))
            var paths: [String] = []
            let n = DragQueryFileW(drop, 0xffff_ffff, nil, 0)
            for i in 0..<n {
                let len = DragQueryFileW(drop, i, nil, 0)
                var buf = [WCHAR](repeating: 0, count: Int(len) + 1)
                DragQueryFileW(drop, i, &buf, len + 1)
                paths.append(String(decodingCString: buf, as: UTF16.self))
            }
            DragFinish(drop)
            session?.files?.upload(paths)
            return 0
        case WM_CLIPBOARDUPDATE:
            // Ours (the guest's text, just set) isn't offered back.
            if GetClipboardSequenceNumber() != ownClipboardSequence, let clipboard = session?.clipboard {
                clipboard.hostChanged(WindowsClipboard.text(owner: w))
            }
            return 0
        case Int32(BrowserWindow.guestClipboardMessage):
            if let text = session?.clipboard?.takeGuestText() {
                ownClipboardSequence = WindowsClipboard.set(text, owner: w)
            }
            return 0
        case WM_DPICHANGED:
            // Moved to a display of another scale: the size Windows suggests.
            scale = Double(Int(wp & 0xffff)) / 96
            makeFont()
            if let r = UnsafePointer<RECT>(bitPattern: Int(lp))?.pointee {
                SetWindowPos(w, nil, r.left, r.top, r.right - r.left, r.bottom - r.top, UINT(SWP_NOZORDER | SWP_NOACTIVATE))
            }
            return 0
        case WM_CLOSE:
            DestroyWindow(w)
            return 0
        case WM_DESTROY:
            closed?()
            closed = nil
            PostQuitMessage(0)
            return 0
        default:
            return nil
        }
    }

    // MARK: The guest's picture

    private func paintView(_ w: HWND) {
        var ps = PAINTSTRUCT()
        let dc = BeginPaint(w, &ps)
        defer { EndPaint(w, &ps) }
        let (cw, ch) = size(of: w)
        // On the GPU (Direct3D); else the BGRA copy.
        if let gpu = session?.gpu, bvgpu_present(gpu, UnsafeMutableRawPointer(w), UInt32(cw), UInt32(ch)) != 0 { return }
        guard let gpu = session?.gpu else {
            FillRect(dc, &ps.rcPaint, HBRUSH(OpaquePointer(GetStockObject(BLACK_BRUSH))))
            return
        }
        var pixels: UnsafePointer<UInt8>?
        var sw: UInt32 = 0, sh: UInt32 = 0, stride: UInt32 = 0
        let shown = bvgpu_lock_scanout(gpu, 0, &pixels, &sw, &sh, &stride) != 0
        defer { bvgpu_unlock_scanout(gpu, 0) }
        let crop = min(session?.options.chromeInset ?? 0, sh > 0 ? sh - 1 : 0)
        guard shown, let pixels, sw > 0, sh > crop else {
            FillRect(dc, &ps.rcPaint, HBRUSH(OpaquePointer(GetStockObject(BLACK_BRUSH))))
            return
        }
        let h = sh - crop
        var bi = BITMAPINFO()
        bi.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
        bi.bmiHeader.biWidth = LONG(stride / 4)
        bi.bmiHeader.biHeight = -LONG(h)
        bi.bmiHeader.biPlanes = 1
        bi.bmiHeader.biBitCount = 32
        bi.bmiHeader.biCompression = DWORD(BI_RGB)
        let start = pixels + Int(crop) * Int(stride)
        if Int32(sw) == cw && Int32(h) == ch {
            SetDIBitsToDevice(dc, 0, 0, sw, h, 0, 0, 0, h, start, &bi, UINT(DIB_RGB_COLORS))
        } else {
            SetStretchBltMode(dc, HALFTONE)
            StretchDIBits(dc, 0, 0, cw, ch, 0, 0, Int32(sw), Int32(h), start, &bi, UINT(DIB_RGB_COLORS), SRCCOPY)
        }
    }

    // MARK: Native chrome

    private static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> COLORREF {
        COLORREF(r) | COLORREF(g) << 8 | COLORREF(b) << 16
    }

    /// Solid brushes, kept for the process (a handful of colours).
    private static var brushes: [COLORREF: HBRUSH] = [:]
    private static let brushLock = NSLock()
    private static func brush(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> HBRUSH {
        let c = rgb(r, g, b)
        return brushLock.withLock {
            if let b = brushes[c] { return b }
            let b = CreateSolidBrush(c)!
            brushes[c] = b
            return b
        }
    }

    private func px(_ dip: Double) -> Int32 { Int32((dip * scale).rounded()) }

    private func makeFont() {
        if let font { DeleteObject(font) }
        let face = wide("Segoe UI")
        font = CreateFontW(-px(12), 0, 0, 0, FW_NORMAL, 0, 0, 0, DWORD(DEFAULT_CHARSET), DWORD(OUT_DEFAULT_PRECIS),
                           DWORD(CLIP_DEFAULT_PRECIS), DWORD(CLEARTYPE_QUALITY), DWORD(DEFAULT_PITCH), face)
        if let edit, let font { SendMessageW(edit, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: UnsafeRawPointer(font)))), 1) }
    }

    /// The chrome's geometry: tabs in the top row, the toolbar below.
    private func layout() {
        guard let hwnd, nativeChrome else { return }
        let (cw, ch) = size(of: hwnd)
        let top = chromeHeight, tabRow = px(36)
        if let surface { MoveWindow(surface, 0, top, cw, max(1, ch - top), true) }
        let row = RECT(left: 0, top: tabRow, right: cw, bottom: top)
        let b = px(28), gap = px(4), y0 = row.top + (row.bottom - row.top - b) / 2
        backRect = RECT(left: px(8), top: y0, right: px(8) + b, bottom: y0 + b)
        forwardRect = RECT(left: backRect.right + gap, top: y0, right: backRect.right + gap + b, bottom: y0 + b)
        reloadRect = RECT(left: forwardRect.right + gap, top: y0, right: forwardRect.right + gap + b, bottom: y0 + b)
        let fieldLeft = reloadRect.right + px(10), fieldH = px(22)
        if let edit {
            MoveWindow(edit, fieldLeft + px(10), row.top + (row.bottom - row.top - fieldH) / 2,
                       max(px(40), cw - fieldLeft - px(28)), fieldH, true)
        }
        layoutTabs(width: cw)
        InvalidateRect(hwnd, nil, false)
    }

    private func layoutTabs(width: Int32) {
        let n = Int32(max(shownTabs.count, 1)), plusW = px(32)
        let tabW = min(px(240), max(px(60), (width - px(8) - plusW - px(8)) / n))
        var x = px(8)
        let top = px(6), bottom = px(36)
        tabRects = shownTabs.map { t in
            let r = RECT(left: x, top: top, right: x + tabW, bottom: bottom)
            let c = RECT(left: r.right - px(26), top: r.top + (r.bottom - r.top - px(18)) / 2 + px(1),
                         right: r.right - px(8), bottom: r.top + (r.bottom - r.top - px(18)) / 2 + px(19))
            x += tabW
            return (t.id, r, c)
        }
        plusRect = RECT(left: x + px(4), top: top + px(3), right: x + px(4) + px(26), bottom: bottom - px(3))
    }

    private func paintChrome(_ w: HWND) {
        var ps = PAINTSTRUCT()
        let screen = BeginPaint(w, &ps)
        defer { EndPaint(w, &ps) }
        let (cw, _) = size(of: w)
        let h = chromeHeight
        // Drawn off-screen, then copied (no flicker).
        let dc = CreateCompatibleDC(screen)
        let bmp = CreateCompatibleBitmap(screen, cw, h)
        let oldBmp = SelectObject(dc, bmp)
        let oldFont = SelectObject(dc, font)
        SetBkMode(dc, TRANSPARENT)
        var all = RECT(left: 0, top: 0, right: cw, bottom: h)
        FillRect(dc, &all, Self.brush(222, 225, 230))
        var toolbar = RECT(left: 0, top: px(36), right: cw, bottom: h)
        FillRect(dc, &toolbar, Self.brush(255, 255, 255))
        var line = RECT(left: 0, top: h - 1, right: cw, bottom: h)
        FillRect(dc, &line, Self.brush(218, 220, 224))
        // Tabs.
        for (i, t) in shownTabs.enumerated() where i < tabRects.count {
            var r = tabRects[i].tab
            if t.active {
                FillRect(dc, &r, Self.brush(255, 255, 255))
            } else if i + 1 < shownTabs.count, !shownTabs[i + 1].active {
                var sep = RECT(left: r.right - 1, top: r.top + px(8), right: r.right, bottom: r.bottom - px(8))
                FillRect(dc, &sep, Self.brush(170, 174, 180))
            }
            var textLeft = r.left + px(12)
            if let icon = icon(for: t) {
                let s = px(16), iy = r.top + (r.bottom - r.top - s) / 2
                let mem = CreateCompatibleDC(dc)
                let old = SelectObject(mem, icon)
                let blend = BLENDFUNCTION(BlendOp: BYTE(AC_SRC_OVER), BlendFlags: 0, SourceConstantAlpha: 255,
                                          AlphaFormat: BYTE(AC_SRC_ALPHA))
                AlphaBlend(dc, textLeft, iy, s, s, mem, 0, 0, s, s, blend)
                SelectObject(mem, old)
                DeleteDC(mem)
                textLeft += s + px(8)
            }
            var text = RECT(left: textLeft, top: r.top, right: tabRects[i].close.left - px(4), bottom: r.bottom)
            var label = t.title.isEmpty ? (t.url.isEmpty || t.url == "about:blank" ? "New Tab" : t.url) : t.title
            if t.usingCamera || t.usingMicrophone { label = "\u{25CF} " + label }  // a recording dot
            SetTextColor(dc, t.active ? Self.rgb(32, 33, 36) : Self.rgb(70, 72, 76))
            var wl = wide(label)
            DrawTextW(dc, &wl, -1, &text, UINT(DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX))
            var close = tabRects[i].close
            var x = wide("\u{2715}")
            SetTextColor(dc, Self.rgb(95, 99, 104))
            DrawTextW(dc, &x, -1, &close, UINT(DT_SINGLELINE | DT_VCENTER | DT_CENTER))
        }
        var plus = plusRect
        var p = wide("+")
        SetTextColor(dc, Self.rgb(60, 64, 67))
        DrawTextW(dc, &p, -1, &plus, UINT(DT_SINGLELINE | DT_VCENTER | DT_CENTER))
        // Toolbar buttons and the address field's box.
        for (r, glyph) in [(backRect, "\u{2190}"), (forwardRect, "\u{2192}"), (reloadRect, "\u{21BB}")] {
            var rr = r
            var g = wide(glyph)
            DrawTextW(dc, &g, -1, &rr, UINT(DT_SINGLELINE | DT_VCENTER | DT_CENTER))
        }
        if let edit {
            var er = RECT()
            GetWindowRect(edit, &er)
            var tl = POINT(x: er.left, y: er.top)
            ScreenToClient(w, &tl)
            var field = RECT(left: tl.x - px(10), top: tl.y - px(3), right: cw - px(10), bottom: tl.y + (er.bottom - er.top) + px(3))
            let pen = SelectObject(dc, GetStockObject(NULL_PEN))
            let old = SelectObject(dc, Self.brush(241, 243, 244))
            RoundRect(dc, field.left, field.top, field.right, field.bottom, px(28), px(28))
            SelectObject(dc, old)
            SelectObject(dc, pen)
            _ = field
        }
        BitBlt(screen, 0, 0, cw, h, dc, 0, 0, SRCCOPY)
        SelectObject(dc, oldFont)
        SelectObject(dc, oldBmp)
        DeleteObject(bmp)
        DeleteDC(dc)
    }

    /// The tab's favicon at 16 pt, decoded (WIC) when its bytes change.
    private func icon(for t: GuestTab) -> HBITMAP? {
        guard let data = t.favicon else { return nil }
        if let c = icons[t.id], c.data == data { return c.bitmap }
        if let old = icons[t.id] { DeleteObject(old.bitmap) }
        icons[t.id] = nil
        let bmp = data.withUnsafeBytes { p -> HBITMAP? in
            bromure_decode_icon(p.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(p.count), px(16))
        }
        if let bmp { icons[t.id] = (data, bmp) }
        return bmp
    }

    private func inside(_ r: RECT, _ x: Int32, _ y: Int32) -> Bool { x >= r.left && x < r.right && y >= r.top && y < r.bottom }

    private func chromeClick(x: Int32, y: Int32, middle: Bool) {
        guard let link = session?.tabs else { return }
        let active = shownTabs.first(where: \.active)?.id
        for (i, t) in tabRects.enumerated() where inside(t.tab, x, y) {
            if middle || inside(t.close, x, y) { link.close(t.id) }
            else if i < shownTabs.count { link.activate(t.id); if let surface { SetFocus(surface) } }
            return
        }
        if middle { return }
        if inside(plusRect, x, y) { newTab(); return }
        if let active {
            if inside(backRect, x, y) { link.back(active) }
            else if inside(forwardRect, x, y) { link.forward(active) }
            else if inside(reloadRect, x, y) { link.reload(active) }
        }
    }

    private func newTab() {
        session?.tabs?.newTab()
        focusAddress()
    }

    private func focusAddress() {
        guard let edit else { return }
        SetFocus(edit)
        SendMessageW(edit, UINT(EM_SETSEL), 0, -1)
    }

    private func editText() -> String {
        guard let edit else { return "" }
        let n = GetWindowTextLengthW(edit)
        var buf = [WCHAR](repeating: 0, count: Int(n) + 1)
        GetWindowTextW(edit, &buf, n + 1)
        return String(decodingCString: buf, as: UTF16.self)
    }

    /// The address field's text to the active tab (a new one if none).
    private func go() {
        guard let link = session?.tabs else { return }
        let url = Self.normalizedURL(editText())
        guard !url.isEmpty else { return }
        if let active = shownTabs.first(where: \.active)?.id { link.navigate(active, url: url) } else { link.newTab(url: url) }
        if let surface { SetFocus(surface) }
    }

    /// What was typed, as a URL: as it is with a scheme, https:// for what
    /// looks like a host, else a search.
    static func normalizedURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }
        let lower = s.lowercased()
        if ["http://", "https://", "about:", "chrome://", "file://", "data:"].contains(where: { lower.hasPrefix($0) }) { return s }
        let hostish = !s.contains(" ") && (s.contains(".") || lower.hasPrefix("localhost")) && !s.hasSuffix(".")
        if hostish { return "https://" + s }
        let q = s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
        return "https://duckduckgo.com/?q=" + q
    }

    private func showActiveURL(force: Bool) {
        guard let edit, force || GetFocus() != edit else { return }
        let url = shownTabs.first(where: \.active)?.url ?? ""
        var w = wide(url == "about:blank" ? "" : url)
        SetWindowTextW(edit, &w)
    }

    private func refreshTabs() {
        guard let link = session?.tabs, let hwnd else { return }
        shownTabs = link.snapshot
        for (id, c) in icons where !shownTabs.contains(where: { $0.id == id }) {
            DeleteObject(c.bitmap)
            icons[id] = nil
        }
        if !shownTabs.isEmpty { hadTabs = true }
        // Every tab closed: the window goes too (as on macOS).
        if hadTabs && shownTabs.isEmpty { close(); return }
        showActiveURL(force: false)
        let active = shownTabs.first(where: \.active)
        var t = wide(active.map { ($0.title.isEmpty ? $0.url : $0.title) + " - Bromure" } ?? title)
        SetWindowTextW(hwnd, &t)
        layoutTabs(width: size(of: hwnd).0)
        var r = RECT(left: 0, top: 0, right: size(of: hwnd).0, bottom: chromeHeight)
        InvalidateRect(hwnd, &r, false)
    }

    /// The guest's browser shortcuts (Openbox grabs them in native-chrome
    /// mode and tab-agent passes them on): the host's chrome answers them.
    private func runShortcut(_ key: String) {
        guard let link = session?.tabs else { return }
        let active = shownTabs.first(where: \.active)?.id
        switch key {
        case "t": newTab()
        case "w": link.closeActive()
        case "l": focusAddress()
        case "r": if let active { link.reload(active) }
        case "[": if let active { link.back(active) }
        case "]": if let active { link.forward(active) }
        case "n", "private-window": onNewWindow?()
        case "q": close()
        case "m": if let hwnd { ShowWindow(hwnd, SW_MINIMIZE) }
        default: session?.log("tabs: shortcut \(key) not handled on Windows")
        }
    }

    /// Windows' set-1 scan codes to Linux key codes (evdev): the same
    /// numbers for the main block, a table for the E0-prefixed keys.
    static func linuxKey(scan: Int, extended: Bool, vk: Int) -> Int? {
        if vk == Int(VK_PAUSE) { return 119 }
        if extended {
            switch scan {
            case 0x1c: return 96   // keypad Enter
            case 0x1d: return 97   // right Ctrl
            case 0x35: return 98   // keypad /
            case 0x37: return 99   // PrintScreen
            case 0x38: return 100  // right Alt (AltGr)
            case 0x47: return 102  // Home
            case 0x48: return 103  // Up
            case 0x49: return 104  // PageUp
            case 0x4b: return 105  // Left
            case 0x4d: return 106  // Right
            case 0x4f: return 107  // End
            case 0x50: return 108  // Down
            case 0x51: return 109  // PageDown
            case 0x52: return 110  // Insert
            case 0x53: return 111  // Delete
            case 0x5b: return 125  // left Windows (Meta)
            case 0x5c: return 126  // right Windows
            case 0x5d: return 127  // Menu
            default: return nil
            }
        }
        switch scan {
        case 0x01...0x58: return scan
        case 0x70: return 93   // Katakana/Hiragana
        case 0x73: return 89   // RO
        case 0x79: return 92   // Henkan
        case 0x7b: return 94   // Muhenkan
        case 0x7d: return 124  // Yen
        default: return nil
        }
    }
}
