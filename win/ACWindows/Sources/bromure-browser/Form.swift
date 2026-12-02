import Foundation
import WinSDK

/// A small modal form (a profile's settings), on the owner's thread: labelled
/// one-line fields, multi-line fields and choices, OK / Cancel.
enum Form {
    enum Field {
        case text(String, String)
        case secret(String, String)
        case multiline(String, String)
        case choice(String, [String], Int)
        case note(String)
    }
    enum Value {
        case text(String)
        case choice(Int)
        case none
        var text: String { if case .text(let s) = self { return s } else { return "" } }
        var index: Int { if case .choice(let i) = self { return i } else { return 0 } }
    }

    private final class State {
        var done = false
        var ok = false
    }
    private static let lock = NSLock()
    private static var states: [Int: State] = [:]
    private static let className: [WCHAR] = {
        let name = Array("BromureForm".utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))
        wc.hbrBackground = GetSysColorBrush(COLOR_BTNFACE)
        wc.lpfnWndProc = { hwnd, msg, wp, lp in
            let st = Form.lock.withLock { Form.states[Int(bitPattern: UnsafeRawPointer(hwnd))] }
            switch Int32(msg) {
            case WM_COMMAND where st != nil:
                let id = Int32(wp & 0xffff)
                if id == IDOK { st!.ok = true; st!.done = true } else if id == IDCANCEL { st!.done = true }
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

    /// The fields' values (in order), or nil if cancelled.
    static func run(owner: HWND?, title: String, fields: [Field]) -> [Value]? {
        let dpi = owner.map { GetDpiForWindow($0) } ?? 96
        func px(_ v: Int32) -> Int32 { v * Int32(dpi) / 96 }
        // Layout (DIPs): a label column, a field column.
        let labelW: Int32 = 130, fieldW: Int32 = 330, rowH: Int32 = 30, multiH: Int32 = 96
        var height: Int32 = 16
        for f in fields {
            switch f {
            case .multiline: height += multiH + 8
            case .note: height += 22
            default: height += rowH
            }
        }
        height += 50
        let w = px(labelW + fieldW + 40)
        let h = px(height) + GetSystemMetricsForDpi(SM_CYCAPTION, dpi) + 2 * GetSystemMetricsForDpi(SM_CYFIXEDFRAME, dpi)
        var orect = RECT()
        if let owner { GetWindowRect(owner, &orect) }
        let x = owner == nil ? CW_USEDEFAULT : orect.left + (orect.right - orect.left - w) / 2
        let y = owner == nil ? CW_USEDEFAULT : orect.top + px(60)
        let t = Array(title.utf16) + [0]
        guard let dlg = CreateWindowExW(DWORD(WS_EX_DLGMODALFRAME), className, t,
                                        DWORD(WS_POPUP) | DWORD(WS_CAPTION) | DWORD(WS_SYSMENU), x, y, w, h, owner, nil,
                                        GetModuleHandleW(nil), nil) else { return nil }
        let st = State()
        let key = Int(bitPattern: UnsafeRawPointer(dlg))
        lock.withLock { states[key] = st }
        var ncm = NONCLIENTMETRICSW()
        ncm.cbSize = UINT(MemoryLayout<NONCLIENTMETRICSW>.size)
        _ = SystemParametersInfoForDpi(UINT(SPI_GETNONCLIENTMETRICS), ncm.cbSize, &ncm, 0, dpi)
        let font = CreateFontIndirectW(&ncm.lfMessageFont)
        defer {
            lock.withLock { states[key] = nil }
            if let owner { EnableWindow(owner, true); SetForegroundWindow(owner) }
            DestroyWindow(dlg)
            if let font { DeleteObject(font) }
        }
        func child(_ cls: String, _ text: String, _ style: Int32, _ id: Int32, _ r: (Int32, Int32, Int32, Int32), ex: Int32 = 0) -> HWND? {
            let c = Array(cls.utf16) + [0], tx = Array(text.replacingOccurrences(of: "\n", with: "\r\n").utf16) + [0]
            let hw = CreateWindowExW(DWORD(ex), c, tx, DWORD(WS_CHILD | WS_VISIBLE) | DWORD(bitPattern: style),
                                     px(r.0), px(r.1), px(r.2), px(r.3), dlg, HMENU(bitPattern: Int(id)), GetModuleHandleW(nil), nil)
            SendMessageW(hw, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: UnsafeRawPointer(font)))), 1)
            return hw
        }
        var controls: [HWND?] = []
        var top: Int32 = 16
        var first: HWND?
        for (i, f) in fields.enumerated() {
            let id = Int32(100 + i)
            switch f {
            case .text(let label, let v), .secret(let label, let v):
                _ = child("STATIC", label, 0, -1, (14, top + 4, labelW - 8, 20))
                var style = WS_TABSTOP | ES_AUTOHSCROLL
                if case .secret = f { style |= ES_PASSWORD }
                let e = child("EDIT", v, style, id, (labelW + 10, top, fieldW, 24), ex: WS_EX_CLIENTEDGE)
                controls.append(e)
                top += rowH
            case .multiline(let label, let v):
                _ = child("STATIC", label, 0, -1, (14, top + 4, labelW - 8, 40))
                let e = child("EDIT", v, WS_TABSTOP | ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN | WS_VSCROLL, id,
                              (labelW + 10, top, fieldW, multiH), ex: WS_EX_CLIENTEDGE)
                controls.append(e)
                top += multiH + 8
            case .choice(let label, let options, let index):
                _ = child("STATIC", label, 0, -1, (14, top + 4, labelW - 8, 20))
                let cb = child("COMBOBOX", "", WS_TABSTOP | CBS_DROPDOWNLIST | WS_VSCROLL, id, (labelW + 10, top, fieldW, 200))
                for o in options {
                    var w = Array(o.utf16) + [0]
                    SendMessageW(cb, UINT(CB_ADDSTRING), 0, LPARAM(Int(bitPattern: UnsafeRawPointer(&w))))
                }
                SendMessageW(cb, UINT(CB_SETCURSEL), WPARAM(max(0, index)), 0)
                controls.append(cb)
                top += rowH
            case .note(let text):
                _ = child("STATIC", text, 0, -1, (14, top, labelW + fieldW, 20))
                controls.append(nil)
                top += 22
            }
            if first == nil, let c = controls.last ?? nil { first = c }
        }
        top += 8
        _ = child("BUTTON", "Save", WS_TABSTOP | BS_DEFPUSHBUTTON, IDOK, (labelW + fieldW - 170, top, 80, 28))
        _ = child("BUTTON", "Cancel", WS_TABSTOP, IDCANCEL, (labelW + fieldW - 80, top, 80, 28))
        if let owner { EnableWindow(owner, false) }
        ShowWindow(dlg, SW_SHOW)
        if let first { SetFocus(first) }
        var msg = MSG()
        while !st.done, GetMessageW(&msg, nil, 0, 0) {
            if !IsDialogMessageW(dlg, &msg) {
                TranslateMessage(&msg)
                DispatchMessageW(&msg)
            }
        }
        guard st.ok else { return nil }
        return zip(fields, controls).map { f, c -> Value in
            guard let c else { return .none }
            if case .choice = f { return .choice(Int(SendMessageW(c, UINT(CB_GETCURSEL), 0, 0))) }
            let n = GetWindowTextLengthW(c)
            var buf = [WCHAR](repeating: 0, count: Int(n) + 1)
            GetWindowTextW(c, &buf, n + 1)
            return .text(String(decodingCString: buf, as: UTF16.self).replacingOccurrences(of: "\r\n", with: "\n"))
        }
    }
}
