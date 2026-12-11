import Foundation
import WinSDK

/// The running app's hidden window: a second launch hands its request to it
/// (WM_COPYDATA), and the installer waits for it to go. Nothing stays in the
/// notification area: an icon is there only while a notification shows.
final class AppInstance: @unchecked Sendable {
    /// Also in installer/BromureBrowser.nsi (and in installers already out).
    /// (BROMURE_TEST_INSTANCE: a test's own, next to a running Bromure.)
    static let windowClass = "BromureBrowserTray" + (ProcessInfo.processInfo.environment["BROMURE_TEST_INSTANCE"] ?? "")
    private static let callbackMessage = UINT(WM_APP + 1)
    private static let notifiedMessage = UINT(WM_APP + 2)
    private static let copyKind: ULONG_PTR = 0xB201

    /// Open a window of this profile (nil: the chooser). False: quitting.
    var onOpen: ((String?) -> Bool)?

    private var hwnd: HWND?
    private var icon: HICON?
    private var thread: Thread?

    /// A running instance's hidden window, if there's one.
    static func running() -> HWND? {
        let c = Array(windowClass.utf16) + [0]
        return FindWindowW(c, nil)
    }

    /// Asks the running instance to open a window (of `profile`). False: it
    /// has gone, or it's quitting (then this waits for it to end first).
    static func forward(to h: HWND, profile: String?) -> Bool {
        // This launch may bring a window forward; let the running one do it.
        _ = AllowSetForegroundWindow(DWORD.max)  // ASFW_ANY
        var bytes = Array((profile ?? "").utf8)
        let taken = bytes.withUnsafeMutableBytes { p -> LRESULT in
            var cds = COPYDATASTRUCT(dwData: copyKind, cbData: DWORD(p.count), lpData: p.baseAddress)
            return withUnsafeMutablePointer(to: &cds) {
                SendMessageW(h, UINT(WM_COPYDATA), 0, LPARAM(Int(bitPattern: UnsafeRawPointer($0))))
            }
        }
        if taken == 1 { return true }
        for _ in 0..<150 where running() != nil { Sleep(100) }
        return false
    }

    func start() {
        Self.lock.withLock { Self.current = self }
        let t = Thread { [self] in run() }
        t.name = "instance"
        t.start()
        thread = t
    }

    func stop() {
        if let hwnd { PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0) }
    }

    private static var instances: [Int: AppInstance] = [:]
    private static let lock = NSLock()

    private func run() {
        let cls = Array(Self.windowClass.utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.lpfnWndProc = { h, msg, wp, lp in
            let me = AppInstance.lock.withLock { AppInstance.instances[Int(bitPattern: UnsafeRawPointer(h))] }
            if let me, let r = me.handle(h!, msg, wp, lp) { return r }
            return DefWindowProcW(h, msg, wp, lp)
        }
        cls.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        let title = Array("Bromure Web".utf16) + [0]
        // A hidden top-level window (not message-only: a second instance finds it).
        guard let h = CreateWindowExW(DWORD(WS_EX_TOOLWINDOW), cls, title, DWORD(WS_POPUP), 0, 0, 0, 0, nil, nil,
                                      GetModuleHandleW(nil), nil) else { return }
        hwnd = h
        Self.lock.withLock { Self.instances[Int(bitPattern: UnsafeRawPointer(h))] = self }
        // Bromure's icon (the program's resource 1), for notifications.
        let s = GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForSystem())
        icon = LoadImageW(GetModuleHandleW(nil), UnsafePointer<WCHAR>(bitPattern: 1), UINT(IMAGE_ICON), s, s, 0)
            .map { HICON(OpaquePointer($0)) }
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
    }

    private static weak var current: AppInstance?

    /// A Windows notification (a download blocked...), from an icon that goes
    /// with it; a message box without the app's window.
    static func notify(title: String, text: String, warning: Bool) {
        guard let t = lock.withLock({ current }), let h = t.hwnd else {
            FirstRun.message(title + "\n\n" + text, icon: warning ? MB_ICONWARNING : MB_ICONINFORMATION)
            return
        }
        var nid = t.notifyData()
        nid.uFlags |= UINT(NIF_INFO)
        nid.dwInfoFlags = DWORD(warning ? NIIF_WARNING : NIIF_INFO)
        withUnsafeMutableBytes(of: &nid.szInfoTitle) { p in
            for (i, c) in Array(title.utf16.prefix(63)).enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        withUnsafeMutableBytes(of: &nid.szInfo) { p in
            for (i, c) in Array(text.utf16.prefix(255)).enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        nid.hWnd = h
        if !Shell_NotifyIconW(DWORD(NIM_ADD), &nid) { Shell_NotifyIconW(DWORD(NIM_MODIFY), &nid) }
        PostMessageW(h, notifiedMessage, 0, 0)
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
            let tip = Array("Bromure Web".utf16)
            for (i, c) in tip.enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        return nid
    }

    private func removeIcon() {
        var nid = notifyData()
        Shell_NotifyIconW(DWORD(NIM_DELETE), &nid)
    }

    private func handle(_ h: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch msg {
        case Self.callbackMessage:
            // NIN_BALLOONHIDE, NIN_BALLOONTIMEOUT, NIN_BALLOONUSERCLICK: over.
            if (Int32(WM_USER) + 3...Int32(WM_USER) + 5).contains(Int32(lp & 0xffff)) { removeIcon() }
            return 0
        case Self.notifiedMessage:
            SetTimer(h, 1, 20_000, nil)  // never shown (Do not disturb): no such message
            return 0
        case UINT(WM_TIMER):
            KillTimer(h, 1)
            removeIcon()
            return 0
        case UINT(WM_COPYDATA):
            guard let cds = UnsafePointer<COPYDATASTRUCT>(bitPattern: Int(lp))?.pointee, cds.dwData == Self.copyKind,
                  cds.cbData < 4096 else { return 0 }
            let name = cds.cbData == 0 || cds.lpData == nil ? "" :
                String(decoding: UnsafeRawBufferPointer(start: cds.lpData, count: Int(cds.cbData)), as: UTF8.self)
            return onOpen?(name.isEmpty ? nil : name) == true ? 1 : 0
        case UINT(WM_CLOSE):
            removeIcon()
            DestroyWindow(h)
            return 0
        case UINT(WM_DESTROY):
            Self.lock.withLock { _ = Self.instances.removeValue(forKey: Int(bitPattern: UnsafeRawPointer(h))) }
            PostQuitMessage(0)
            return 0
        default:
            return nil
        }
    }
}
