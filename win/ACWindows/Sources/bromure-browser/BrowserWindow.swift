import CVirtioGPU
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
    /// The frame window (an owner for Windows' dialogs: Windows Hello's).
    var frame: HWND? { hwnd }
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
    private static let pickerMessage = UINT(WM_APP + 5)
    private static let performMessage = UINT(WM_APP + 6)
    private let performLock = NSLock()
    private var performQueue: [(EdgeChrome?) -> Void] = []

    /// Runs `block` on this window's thread, with its chrome (if it has one).
    func perform(_ block: @escaping (EdgeChrome?) -> Void) {
        performLock.withLock { performQueue.append(block) }
        if let hwnd { PostMessageW(hwnd, Self.performMessage, 0, 0) }
    }
    private var ownClipboardSequence: DWORD = 0

    // Native chrome (Edge's look): EdgeChrome draws it.
    private var nativeChrome: Bool { session?.options.nativeChrome == true }
    private var chrome: EdgeChrome?
    private let shortcutsLock = NSLock()
    private var shortcuts: [String] = []
    private var trackingLeave = false
    /// The app's part of the chrome (its menus, the profile), set up on
    /// the window's thread when the chrome is made.
    var configureChrome: ((EdgeChrome) -> Void)?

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
    /// The guest asks for a file: the Open dialog, on this window's thread.
    func pickerWaiting() { if let hwnd { PostMessageW(hwnd, Self.pickerMessage, 0, 0) } }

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
            // Bromure's icon (the program's resource 1).
            wc.hIcon = LoadIconW(GetModuleHandleW(nil), UnsafePointer<WCHAR>(bitPattern: 1))
            wc.lpszClassName = c.baseAddress
            RegisterClassExW(&wc)  // fails harmlessly for later windows
        }
    }

    private func wide(_ s: String) -> [WCHAR] { Array(s.utf16) + [0] }

    private var chromeHeight: Int32 { chrome?.height ?? 0 }

    private func run() {
        let instance = GetModuleHandleW(nil)
        Self.register("BromureBrowserWindow", style: UINT(CS_HREDRAW | CS_VREDRAW))
        Self.register("BromureBrowserView", style: UINT(CS_OWNDC))
        let scale = Double(GetDpiForSystem()) / 96
        let top = nativeChrome ? Int32((EdgeChrome.height * scale).rounded()) : 0
        // A view of the initial size, the chrome above it.
        var r = RECT(left: 0, top: 0, right: initialWidth, bottom: initialHeight + top)
        let style = DWORD(WS_OVERLAPPEDWINDOW) | DWORD(WS_CLIPCHILDREN)
        AdjustWindowRect(&r, style, false)
        let cls = wide("BromureBrowserWindow"), t = wide(title)
        hwnd = CreateWindowExW(0, cls, t, style, CW_USEDEFAULT, CW_USEDEFAULT, r.right - r.left,
                               r.bottom - r.top - (nativeChrome ? GetSystemMetrics(SM_CYCAPTION) : 0),
                               nil, nil, instance, nil)
        guard let hwnd else { return }
        let me = LONG_PTR(Int(bitPattern: Unmanaged.passRetained(self).toOpaque()))
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, me)
        if nativeChrome {
            let vcls = wide("BromureBrowserView"), empty = wide("")
            surface = CreateWindowExW(0, vcls, empty, DWORD(WS_CHILD | WS_VISIBLE), 0, top, initialWidth, initialHeight,
                                      hwnd, nil, instance, nil)
            if let surface { SetWindowLongPtrW(surface, GWLP_USERDATA, me) }
            if let surface {
                let c = EdgeChrome(frame: hwnd, view: surface, link: session?.tabs)
                c.onNewWindow = { [weak self] in self?.onNewWindow?() }
                c.onCloseWindow = { [weak self] in self?.close() }
                c.onFocusView = { [weak self] in if let s = self?.surface { SetFocus(s) } }
                c.onTitle = { [weak self] t in
                    if let h = self?.hwnd { var w = Array(t.utf16) + [0]; SetWindowTextW(h, &w) }
                }
                c.onWindowThread = { [weak self] block in self?.perform { _ in block() } }
                configureChrome?(c)
                chrome = c
                c.takeTitleBar()
                edit = c.edit
                session?.tabs?.onChange = { [weak self] in self?.tabsChanged() }
                session?.tabs?.onShortcut = { [weak self] in self?.shortcut($0) }
                c.layout()
                c.refresh()  // a warm VM's tabs may be known already
            }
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
        // BROMURE_TEST_KEYBOARD_LAYOUT=<KLID> (tests): that layout on this window's thread.
        if let klid = ProcessInfo.processInfo.environment["BROMURE_TEST_KEYBOARD_LAYOUT"] {
            let k = Array(klid.utf16) + [0]
            _ = LoadKeyboardLayoutW(k, UINT(KLF_ACTIVATE))
        }
        // Block Screen Capture (macOS: NSWindow.sharingType = .none): left out
        // of screenshots, recordings and screen sharing.
        if session?.options.profile?.settings.blockScreenCapture == true {
            SetWindowDisplayAffinity(hwnd, DWORD(0x11))  // WDA_EXCLUDEFROMCAPTURE
        }
        ShowWindow(hwnd, SW_SHOW)
        UpdateWindow(hwnd)
        if let surface { SetFocus(surface) }
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            // The address field's Enter and Escape.
            if let edit, msg.hwnd == edit, msg.message == UINT(WM_KEYDOWN), chrome?.addressKey(msg.wParam) == true {
                continue
            }
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
        chrome = nil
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
        if w == hwnd, w != surface, let chrome, let r = chrome.handle(msg, wp, lp) { return r }
        return DefWindowProcW(w, msg, wp, lp)
    }

    /// The guest's view: its picture and input.
    private func handleView(_ w: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_SETFOCUS, WM_INPUTLANGCHANGE:
            // Match Keyboard Layout: the guest's layout follows this one.
            session?.keyboardLayout(KeyboardLayout.current())
            return msg == UINT(WM_INPUTLANGCHANGE) ? DefWindowProcW(w, msg, wp, lp) : nil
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

    /// The frame: the window's life, the clipboard and drops (the chrome's
    /// own messages go to EdgeChrome).
    private func handleFrame(_ w: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_SETFOCUS where nativeChrome:
            if let surface { SetFocus(surface) }
            return 0
        case Int32(BrowserWindow.testAddressMessage):
            chrome?.focusAddress()
            chrome?.setAddress(testAddress)
            chrome?.go()
            return 0
        case Int32(BrowserWindow.tabsChangedMessage):
            chrome?.refresh()
            return 0
        case Int32(BrowserWindow.shortcutMessage):
            let keys = shortcutsLock.withLock { () -> [String] in defer { shortcuts = [] }; return shortcuts }
            for k in keys where chrome?.shortcut(k) != true { session?.log("tabs: shortcut \(k) not handled on Windows") }
            return 0
        case WM_SYSCOMMAND where (wp & 0xfff0) == Self.newWindowCommand:
            onNewWindow?()
            return 0
        case Int32(BrowserWindow.performMessage):
            let blocks = performLock.withLock { () -> [(EdgeChrome?) -> Void] in defer { performQueue = [] }; return performQueue }
            for b in blocks { b(chrome) }
            return 0
        case Int32(BrowserWindow.pickerMessage):
            session?.picker?.runPending(owner: w)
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
            // Where it landed, on the guest's display (the page under it gets the drop).
            var pt = POINT()
            DragQueryPoint(drop, &pt)
            DragFinish(drop)
            session?.files?.upload(paths)
            let top = chrome?.height ?? 0
            if pt.y >= top {
                session?.picker?.drop(paths, x: Int(pt.x), y: Int(pt.y - top) + Int(session?.options.chromeInset ?? 0))
            }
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
            _ = chrome?.handle(msg, wp, lp)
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
