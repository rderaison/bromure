import Foundation
import WinSDK

/// A one-line text prompt (a profile's name), modal to its owner window, on
/// the owner's thread. Enter is OK, Escape cancels.
enum Prompt {
    private final class State {
        var edit: HWND?
        var result: String?
        var done = false
    }
    private static let lock = NSLock()
    private static var states: [Int: State] = [:]
    private static let className: [WCHAR] = {
        let name = Array("BromurePrompt".utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))  // IDC_ARROW
        wc.hbrBackground = GetSysColorBrush(COLOR_WINDOW)
        wc.lpfnWndProc = { hwnd, msg, wp, lp in
            let key = Int(bitPattern: UnsafeRawPointer(hwnd))
            let st = Prompt.lock.withLock { Prompt.states[key] }
            switch Int32(msg) {
            case WM_COMMAND where st != nil:
                let id = Int32(wp & 0xffff)
                if id == IDOK, let e = st!.edit {
                    let n = GetWindowTextLengthW(e)
                    var buf = [WCHAR](repeating: 0, count: Int(n) + 1)
                    GetWindowTextW(e, &buf, n + 1)
                    st!.result = String(decodingCString: buf, as: UTF16.self)
                    st!.done = true
                } else if id == IDCANCEL {
                    st!.done = true
                }
                return 0
            case WM_CLOSE:
                st?.done = true
                return 0
            default:
                return DefWindowProcW(hwnd, msg, wp, lp)
            }
        }
        name.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        return name
    }()

    /// The text entered, or nil if cancelled.
    static func ask(owner: HWND?, title: String, label: String, initial: String = "") -> String? {
        let dpi = owner.map { GetDpiForWindow($0) } ?? 96
        func px(_ v: Int32) -> Int32 { v * Int32(dpi) / 96 }
        let w = px(360), h = px(150)
        var orect = RECT()
        if let owner { GetWindowRect(owner, &orect) }
        let x = owner == nil ? CW_USEDEFAULT : orect.left + (orect.right - orect.left - w) / 2
        let y = owner == nil ? CW_USEDEFAULT : orect.top + px(80)
        let t = Array(title.utf16) + [0]
        guard let dlg = CreateWindowExW(DWORD(WS_EX_DLGMODALFRAME), className, t,
                                        DWORD(WS_POPUP) | DWORD(WS_CAPTION) | DWORD(WS_SYSMENU), x, y, w, h, owner, nil,
                                        GetModuleHandleW(nil), nil) else { return nil }
        let st = State()
        let key = Int(bitPattern: UnsafeRawPointer(dlg))
        lock.withLock { states[key] = st }
        defer {
            lock.withLock { states[key] = nil }
            if let owner { EnableWindow(owner, true); SetForegroundWindow(owner) }
            DestroyWindow(dlg)
        }
        var ncm = NONCLIENTMETRICSW()
        ncm.cbSize = UINT(MemoryLayout<NONCLIENTMETRICSW>.size)
        _ = SystemParametersInfoForDpi(UINT(SPI_GETNONCLIENTMETRICS), ncm.cbSize, &ncm, 0, dpi)
        let font = CreateFontIndirectW(&ncm.lfMessageFont)
        defer { if let font { DeleteObject(font) } }
        func child(_ cls: String, _ text: String, _ style: Int32, _ id: Int32, _ r: (Int32, Int32, Int32, Int32), ex: Int32 = 0) -> HWND? {
            let c = Array(cls.utf16) + [0], tx = Array(text.utf16) + [0]
            let hw = CreateWindowExW(DWORD(ex), c, tx, DWORD(WS_CHILD | WS_VISIBLE) | DWORD(style), px(r.0), px(r.1), px(r.2), px(r.3),
                                     dlg, HMENU(bitPattern: Int(id)), GetModuleHandleW(nil), nil)
            SendMessageW(hw, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: UnsafeRawPointer(font)))), 1)
            return hw
        }
        _ = child("STATIC", label, 0, -1, (14, 12, 320, 20))
        st.edit = child("EDIT", initial, WS_TABSTOP | ES_AUTOHSCROLL, 100, (14, 36, 316, 24), ex: WS_EX_CLIENTEDGE)
        _ = child("BUTTON", "OK", WS_TABSTOP | BS_DEFPUSHBUTTON, IDOK, (162, 74, 80, 28))
        _ = child("BUTTON", "Cancel", WS_TABSTOP, IDCANCEL, (250, 74, 80, 28))
        if let owner { EnableWindow(owner, false) }
        ShowWindow(dlg, SW_SHOW)
        SetFocus(st.edit)
        SendMessageW(st.edit, UINT(EM_SETSEL), 0, -1)
        var msg = MSG()
        while !st.done, GetMessageW(&msg, nil, 0, 0) {
            if !IsDialogMessageW(dlg, &msg) {
                TranslateMessage(&msg)
                DispatchMessageW(&msg)
            }
        }
        let r = st.result?.trimmingCharacters(in: .whitespacesAndNewlines)
        return r?.isEmpty == false ? r : nil
    }

    /// A yes/no question.
    static func confirm(owner: HWND?, title: String, text: String) -> Bool {
        let t = Array(title.utf16) + [0], x = Array(text.utf16) + [0]
        return MessageBoxW(owner, x, t, UINT(MB_OKCANCEL | MB_ICONWARNING)) == IDOK
    }
}
