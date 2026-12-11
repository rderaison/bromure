import CWinPlatform
import Foundation
import WinSDK

/// Edge's address-bar suggestions: a list under the address field as you
/// type, from the guest's history and favorites (tab-agent), the typed text
/// first. A popup that never takes activation (the field keeps the focus and
/// the keys: Up/Down move, Enter opens, Escape closes); a click opens a row.
final class Suggestions {
    struct Row { let kind: Kind; let title: String; let url: String }
    enum Kind { case typed, history, favorite }

    private let owner: HWND
    private var popup: HWND?
    private(set) var rows: [Row] = []
    private var selected = -1
    private var hover = -1
    /// What's searched: history and favorites (title, URL), loaded when the
    /// field gets the focus.
    var source: [(Kind, String, String)] = []
    /// Draw with the chrome's palette, fonts and scale.
    var palette: () -> EdgeChrome.Palette
    var font: () -> HFONT?
    var iconFont: () -> HFONT?
    var scale: () -> Double
    /// A row was chosen (its URL, or the typed text for the first row).
    var onChoose: ((Row) -> Void)?

    init(owner: HWND, palette: @escaping () -> EdgeChrome.Palette, font: @escaping () -> HFONT?,
         iconFont: @escaping () -> HFONT?, scale: @escaping () -> Double) {
        self.owner = owner
        self.palette = palette
        self.font = font
        self.iconFont = iconFont
        self.scale = scale
    }

    deinit { if let popup { DestroyWindow(popup) } }

    var visible: Bool { popup.map { IsWindowVisible($0) } ?? false }

    private func px(_ v: Double) -> Int32 { Int32((v * scale()).rounded()) }

    /// The list for `text`, under `anchor` (the pill, in the owner's client
    /// coordinates); hidden when nothing matches.
    func update(text: String, anchor: RECT) {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { hide(); return }
        func plain(_ u: String) -> String {
            var s = u.lowercased()
            for p in ["https://", "http://"] where s.hasPrefix(p) { s.removeFirst(p.count) }
            if s.hasPrefix("www.") { s.removeFirst(4) }
            return s
        }
        var seen = Set<String>()
        var scored: [(Int, Row)] = []
        for (kind, title, url) in source where !url.isEmpty && !url.hasPrefix("about:") && !url.hasPrefix("chrome://") {
            let p = plain(url)
            guard seen.insert(p).inserted else { continue }
            let score: Int
            if p.hasPrefix(q) { score = 0 } else if p.contains(q) { score = 2 } else if title.lowercased().contains(q) { score = 3 } else { continue }
            scored.append((score + (kind == .favorite ? 0 : 1), Row(kind: kind, title: title, url: url)))
        }
        let matches = scored.sorted { $0.0 < $1.0 }.prefix(6).map(\.1)
        rows = [Row(kind: .typed, title: text, url: EdgeChrome.normalizedURL(text))] + matches
        selected = -1
        hover = -1
        show(anchor: anchor)
    }

    func hide() {
        if let popup { ShowWindow(popup, SW_HIDE) }
        rows = []
        selected = -1
    }

    /// The field's keys while the list shows. True when handled.
    func key(_ vk: WPARAM) -> Bool {
        guard visible, !rows.isEmpty else { return false }
        switch Int32(vk) {
        case VK_DOWN: selected = min(rows.count - 1, selected + 1)
        case VK_UP: selected = max(-1, selected - 1)
        case VK_RETURN:
            guard selected >= 0 else { return false }  // the field's text, as typed
            let r = rows[selected]
            hide()
            onChoose?(r)
            return true
        case VK_ESCAPE: hide()
        default: return false
        }
        if let popup { InvalidateRect(popup, nil, false) }
        return true
    }

    /// The selected row's URL, for the field to show while moving.
    var selectedURL: String? { selected > 0 ? rows[selected].url : nil }

    // MARK: The popup

    private static var instances: [Int: Suggestions] = [:]
    private static let className: [WCHAR] = {
        let name = Array("BromureSuggestions".utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.style = UINT(CS_DROPSHADOW)
        wc.hInstance = GetModuleHandleW(nil)
        wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32512))
        wc.lpfnWndProc = { h, msg, wp, lp in
            if let me = Suggestions.instances[Int(bitPattern: UnsafeRawPointer(h))], let r = me.handle(h!, msg, wp, lp) { return r }
            return DefWindowProcW(h, msg, wp, lp)
        }
        name.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        return name
    }()

    private var rowHeight: Int32 { px(36) }

    private func show(anchor: RECT) {
        if popup == nil {
            popup = CreateWindowExW(DWORD(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE), Self.className, nil, DWORD(WS_POPUP),
                                    0, 0, 1, 1, owner, nil, GetModuleHandleW(nil), nil)
            if let popup { Self.instances[Int(bitPattern: UnsafeRawPointer(popup))] = self }
        }
        guard let popup else { return }
        var tl = POINT(x: anchor.left, y: anchor.bottom + px(4))
        ClientToScreen(owner, &tl)
        let w = anchor.right - anchor.left, h = rowHeight * Int32(rows.count) + px(8)
        SetWindowPos(popup, nil, tl.x, tl.y, w, h, UINT(SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOZORDER))
        // Rounded like Edge's (DWM's round corners for a popup).
        var pref: Int32 = 2  // DWMWCP_ROUND
        DwmSetWindowAttribute(popup, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &pref, DWORD(MemoryLayout<Int32>.size))
        InvalidateRect(popup, nil, false)
    }

    private func row(at y: Int32) -> Int {
        let i = Int((y - px(4)) / rowHeight)
        return i >= 0 && i < rows.count ? i : -1
    }

    private func handle(_ h: HWND, _ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_MOUSEACTIVATE:
            return LRESULT(MA_NOACTIVATE)
        case WM_MOUSEMOVE:
            let r = row(at: Int32(Int16(truncatingIfNeeded: (lp >> 16) & 0xffff)))
            if r != hover { hover = r; InvalidateRect(h, nil, false) }
            return 0
        case WM_LBUTTONDOWN:
            let r = row(at: Int32(Int16(truncatingIfNeeded: (lp >> 16) & 0xffff)))
            if r >= 0 { let row = rows[r]; hide(); onChoose?(row) }
            return 0
        case WM_PAINT:
            paint(h)
            return 0
        case WM_ERASEBKGND:
            return 1
        case WM_DESTROY:
            Self.instances[Int(bitPattern: UnsafeRawPointer(h))] = nil
            return 0
        default:
            return nil
        }
    }

    private func colorref(_ argb: UInt32) -> COLORREF {
        COLORREF((argb >> 16) & 0xff) | COLORREF((argb >> 8) & 0xff) << 8 | COLORREF(argb & 0xff) << 16
    }

    private func paint(_ h: HWND) {
        var ps = PAINTSTRUCT()
        let screen = BeginPaint(h, &ps)
        defer { EndPaint(h, &ps) }
        var cr = RECT()
        GetClientRect(h, &cr)
        let dc = CreateCompatibleDC(screen)
        let bmp = CreateCompatibleBitmap(screen, cr.right, cr.bottom)
        let old = SelectObject(dc, bmp)
        let p = palette()
        bromure_fill_round_rect(dc, 0, 0, Float(cr.right), Float(cr.bottom), 0, p.pill, 0, 0)
        SetBkMode(dc, TRANSPARENT)
        for (i, r) in rows.enumerated() {
            let top = px(4) + Int32(i) * rowHeight
            let rr = RECT(left: px(4), top: top, right: cr.right - px(4), bottom: top + rowHeight)
            if i == selected || (selected < 0 && i == hover) || i == hover {
                bromure_fill_round_rect(dc, Float(rr.left), Float(rr.top), Float(rr.right - rr.left), Float(rr.bottom - rr.top),
                                        Float(4 * scale()), p.buttonHover, 0, 0)
            }
            // Edge's glyphs: search for the typed text, a clock for history, a star for favorites.
            let glyph: UInt16 = r.kind == .typed ? (r.url.hasPrefix("https://duckduckgo.com/?q=") ? 0xE721 : 0xE774)
                : (r.kind == .favorite ? 0xE734 : 0xE81C)
            var g = [glyph, 0]
            var gr = RECT(left: rr.left + px(8), top: rr.top, right: rr.left + px(36), bottom: rr.bottom)
            var of = SelectObject(dc, iconFont())
            SetTextColor(dc, colorref(p.secondary))
            DrawTextW(dc, &g, -1, &gr, UINT(DT_SINGLELINE | DT_VCENTER | DT_CENTER))
            SelectObject(dc, of)
            of = SelectObject(dc, font())
            let title = r.kind == .typed ? r.title : (r.title.isEmpty ? r.url : r.title)
            let detail = r.kind == .typed ? "" : "  \u{2014}  " + r.url
            var tr = RECT(left: rr.left + px(44), top: rr.top, right: rr.right - px(8), bottom: rr.bottom)
            var t = Array(title.utf16) + [0]
            var tsize = RECT()
            DrawTextW(dc, &t, -1, &tsize, UINT(DT_SINGLELINE | DT_CALCRECT | DT_NOPREFIX))
            SetTextColor(dc, colorref(p.text))
            DrawTextW(dc, &t, -1, &tr, UINT(DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX))
            if !detail.isEmpty, tr.left + tsize.right < tr.right - px(40) {
                var dr = RECT(left: tr.left + tsize.right, top: rr.top, right: tr.right, bottom: rr.bottom)
                var d = Array(detail.utf16) + [0]
                SetTextColor(dc, colorref(p.secondary))
                DrawTextW(dc, &d, -1, &dr, UINT(DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX))
            }
            SelectObject(dc, of)
        }
        BitBlt(screen, 0, 0, cr.right, cr.bottom, dc, 0, 0, SRCCOPY)
        SelectObject(dc, old)
        DeleteObject(bmp)
        DeleteDC(dc)
    }
}
