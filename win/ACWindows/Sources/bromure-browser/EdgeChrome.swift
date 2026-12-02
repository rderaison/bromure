import CVirtioGPU
import CWinPlatform
import Foundation
import WinSDK

/// The browser window's native chrome, drawn after Microsoft Edge (macOS
/// draws Safari's): tabs in the title bar (a custom frame that keeps Windows'
/// resize borders, shadow, snap layouts and caption-button behaviour), Edge's
/// caption buttons, rounded tabs whose feet flow into the toolbar, a toolbar
/// with back, forward, refresh, a pill-shaped address field and the "..."
/// menu, Segoe Fluent Icons, light or dark with the system.
///
/// Owned by BrowserWindow, on its thread: it lays out the guest's view and
/// the address field and handles the frame's chrome messages.
final class EdgeChrome {
    // Geometry, in DIPs (Edge's).
    static let stripHeight = 40.0, toolbarHeight = 44.0
    static var height: Double { stripHeight + toolbarHeight }
    /// The page card's inset from the window's edges and its corners (DIPs).
    static let cardInset = 4.0, cardRadius = 8.0

    struct Palette {
        let frame, frameInactive, tab, hoverTab, text, textInactive, secondary, separator, pill, pillBorder, pillFocused,
            focusRing, buttonHover, closeHover, toolbarLine, tabActions: UInt32
        // Sampled from Edge (light: its current neutral frame; dark: its dark theme).
        static let light = Palette(frame: 0xFFE3E3E3, frameInactive: 0xFFF0F0F0, tab: 0xFFFFFFFF, hoverTab: 0xFFEDEDED,
                                   text: 0xFF262320, textInactive: 0xFF3B3B3B, secondary: 0xFF5C5957, separator: 0xFFB8B8B8,
                                   pill: 0xFFFFFFFF, pillBorder: 0xFFE0E0E0, pillFocused: 0xFFFFFFFF, focusRing: 0xFF0F6CBD,
                                   buttonHover: 0xFFF0F0F0, closeHover: 0xFFC42B1C, toolbarLine: 0xFFDEDEDE,
                                   tabActions: 0xFFFFFFFF)
        static let dark = Palette(frame: 0xFF1C1C1C, frameInactive: 0xFF202020, tab: 0xFF2F2F2F, hoverTab: 0xFF292929,
                                  text: 0xFFFFFFFF, textInactive: 0xFFD0D0D0, secondary: 0xFFC5C5C5, separator: 0xFF4A4A4A,
                                  pill: 0xFF1F1F1F, pillBorder: 0xFF474747, pillFocused: 0xFF1F1F1F, focusRing: 0xFF4CC2FF,
                                  buttonHover: 0xFF3B3B3B, closeHover: 0xFFC42B1C, toolbarLine: 0xFF3A3A3A,
                                  tabActions: 0xFF2B2B2B)
    }

    enum Part: Equatable {
        case none, profile, favorites, star, siteInfo, vpn, tab(Int), tabClose(Int), newTab, tabActions, back, forward, refresh, more, minimize, maximize, close, caption
    }

    /// An item of a menu the app fills (a disabled one is a heading; an
    /// empty title, a separator).
    struct MenuItem {
        var title: String
        var checked = false
        var enabled = true
        static let separator = MenuItem(title: "")
    }

    /// The window's profile, as Edge shows it: an avatar at the far left
    /// of the title bar, and its name in the window's title.
    struct ProfileBadge { var name: String; var color: UInt32 }

    private let frame: HWND
    /// The window (an owner for the app's prompts).
    var window: HWND { frame }
    private let view: HWND
    let edit: HWND
    private weak var link: TabLink?
    private var scale: Double
    private var palette = Palette.light
    private var dark = false
    private var active = true
    private var font: HFONT?, iconFont: HFONT?, smallIconFont: HFONT?
    private(set) var tabs: [GuestTab] = []
    private var hadTabs = false
    private var tabRects: [(id: String, tab: RECT, close: RECT)] = []
    private var tabActionsRect = RECT(), profileRect = RECT(), favoritesRect = RECT(), starRect = RECT()
    /// The guest's bookmarked URLs (the star), refreshed as pages change.
    private var bookmarked = Set<String>()
    private var bookmarksFetching = false
    private var newTabRect = RECT(), backRect = RECT(), forwardRect = RECT(), refreshRect = RECT(), moreRect = RECT()
    private var pillRect = RECT(), minRect = RECT(), maxRect = RECT(), closeRect = RECT(), siteRect = RECT()
    private var hover: Part = .none
    private var pressed: Part = .none
    private var editFocused = false
    private var icons: [String: (data: Data, bitmap: HBITMAP)] = [:]
    private var tracking = false

    // What the window does for the chrome.
    var onNewWindow: (() -> Void)?
    var onCloseWindow: (() -> Void)?
    var onFocusView: (() -> Void)?
    var onTitle: ((String) -> Void)?
    /// The "..." menu's settings part, and the profile button's menu
    /// (filled by the app; the choice comes back by index).
    var settingsMenu: (() -> [MenuItem])?
    var onSettingsItem: ((Int) -> Void)?
    var profileMenu: (() -> [MenuItem])?
    var onProfileItem: ((Int) -> Void)?
    private var popupAction: ((Int) -> Void)?

    /// Edge's VPN button (a WARP profile's): the state warp-agent reports
    /// (nil: no button), and its click (WARP on or off).
    var vpnState: String? {
        didSet { guard vpnState != oldValue else { return }; layout() }
    }
    var onVPN: (() -> Void)?
    private var vpnRect = RECT()

    /// Edge's suggestions under the address field (history, favorites).
    private lazy var suggestions: Suggestions = {
        let s = Suggestions(owner: frame, palette: { [unowned self] in self.palette }, font: { [unowned self] in self.font },
                            iconFont: { [unowned self] in self.smallIconFont }, scale: { [unowned self] in self.scale })
        s.onChoose = { [weak self] row in
            guard let self else { return }
            if row.kind == .typed { self.go() } else { self.setAddress(row.url); self.open(row.url) }
        }
        return s
    }()
    /// setAddress's own change: not the user typing.
    private var settingAddress = false

    /// The address field's keys (from the window's message loop): the
    /// suggestions' first, then Enter and Escape. True when handled.
    func addressKey(_ vk: WPARAM) -> Bool {
        if suggestions.key(vk) { return true }
        switch Int32(vk) {
        case VK_RETURN: suggestions.hide(); go(); return true
        case VK_ESCAPE: suggestions.hide(); cancelEdit(); return true
        default: return false
        }
    }

    /// What the suggestions search: the guest's history and favorites.
    private func loadSuggestions() {
        guard let link else { return }
        background({ () -> [(Suggestions.Kind, String, String)] in
            let h = link.history()
            var out = (h.visited + h.closed).map { (Suggestions.Kind.history, $0.0, $0.1) }
            func add(_ nodes: [TabLink.Bookmark]) {
                for n in nodes {
                    switch n {
                    case .url(let t, let u): out.append((.favorite, t, u))
                    case .folder(_, let kids): add(kids)
                    }
                }
            }
            add(link.bookmarks())
            return out
        }) { [weak self] src in self?.suggestions.source = src }
    }

    /// A menu of the app's items at the mouse pointer; the choice to `action`.
    func popupAtCursor(_ items: [MenuItem], action: @escaping (Int) -> Void) {
        var pt = POINT()
        GetCursorPos(&pt)
        ScreenToClient(frame, &pt)
        popupAction = action
        popup(items, base: 2000, x: pt.x, y: pt.y, right: false)
    }

    var profile: ProfileBadge? {
        didSet { var cr = RECT(); GetClientRect(frame, &cr); layoutTabs(width: cr.right); refreshTitle(); InvalidateRect(frame, nil, false) }
    }

    init(frame: HWND, view: HWND, link: TabLink?) {
        self.frame = frame
        self.view = view
        self.link = link
        scale = Double(GetDpiForWindow(frame)) / 96
        let ecls = Array("EDIT".utf16) + [0], empty: [WCHAR] = [0]
        edit = CreateWindowExW(0, ecls, empty, DWORD(WS_CHILD | WS_VISIBLE) | DWORD(ES_AUTOHSCROLL), 0, 0, 100, 20, frame,
                               nil, GetModuleHandleW(nil), nil)!
        readTheme()
        makeFonts()
    }

    /// Takes the title bar (the frame keeps its borders, DWM its shadow):
    /// once the window routes its messages here, as the frame change sends
    /// WM_NCCALCSIZE at once.
    func takeTitleBar() {
        var margins = MARGINS(cxLeftWidth: 0, cxRightWidth: 0, cyTopHeight: 1, cyBottomHeight: 0)
        DwmExtendFrameIntoClientArea(frame, &margins)
        SetWindowPos(frame, nil, 0, 0, 0, 0, UINT(SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE))
    }

    deinit {
        for f in [font, iconFont, smallIconFont] { if let f { DeleteObject(f) } }
        for (_, c) in icons { DeleteObject(c.bitmap) }
    }

    // MARK: Theme, fonts

    private func readTheme() {
        var value: DWORD = 1, size = DWORD(MemoryLayout<DWORD>.size)
        let key = Array("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize".utf16) + [0]
        let name = Array("AppsUseLightTheme".utf16) + [0]
        if RegGetValueW(HKEY_CURRENT_USER, key, name, DWORD(RRF_RT_REG_DWORD), nil, &value, &size) != ERROR_SUCCESS { value = 1 }
        dark = value == 0
        // BROMURE_THEME=dark|light: the system's choice overridden (tests).
        switch ProcessInfo.processInfo.environment["BROMURE_THEME"] {
        case "dark": dark = true
        case "light": dark = false
        default: break
        }
        palette = dark ? .dark : .light
        var on: Int32 = dark ? 1 : 0
        DwmSetWindowAttribute(frame, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &on, DWORD(MemoryLayout<Int32>.size))
    }

    func px(_ dip: Double) -> Int32 { Int32((dip * scale).rounded()) }
    var height: Int32 { px(Self.height) }

    private func makeFonts() {
        for f in [font, iconFont, smallIconFont] { if let f { DeleteObject(f) } }
        func make(_ face: String, _ size: Double) -> HFONT? {
            let f = Array(face.utf16) + [0]
            return CreateFontW(-px(size), 0, 0, 0, FW_NORMAL, 0, 0, 0, DWORD(DEFAULT_CHARSET), DWORD(OUT_DEFAULT_PRECIS),
                               DWORD(CLIP_DEFAULT_PRECIS), DWORD(CLEARTYPE_QUALITY), DWORD(DEFAULT_PITCH), f)
        }
        let text = Self.fontExists("Segoe UI Variable Text") ? "Segoe UI Variable Text" : "Segoe UI"
        let icon = Self.fontExists("Segoe Fluent Icons") ? "Segoe Fluent Icons" : "Segoe MDL2 Assets"
        font = make(text, 12)
        iconFont = make(icon, 16)
        smallIconFont = make(icon, 10)
        SendMessageW(edit, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: UnsafeRawPointer(font)))), 1)
    }

    private static func fontExists(_ name: String) -> Bool {
        let dc = GetDC(nil)
        defer { ReleaseDC(nil, dc) }
        var lf = LOGFONTW()
        lf.lfCharSet = BYTE(DEFAULT_CHARSET)
        withUnsafeMutableBytes(of: &lf.lfFaceName) { p in
            let u = Array(name.utf16.prefix(31))
            for (i, c) in u.enumerated() { p.storeBytes(of: c, toByteOffset: i * 2, as: UInt16.self) }
        }
        var found = false
        withUnsafeMutablePointer(to: &found) { fp in
            _ = EnumFontFamiliesExW(dc, &lf, { _, _, _, lp in
                UnsafeMutablePointer<Bool>(bitPattern: Int(lp))?.pointee = true
                return 0
            }, LPARAM(Int(bitPattern: fp)), 0)
        }
        return found
    }

    // MARK: Layout

    func layout() {
        var r = RECT()
        GetClientRect(frame, &r)
        let cw = r.right, ch = r.bottom, top = height
        // Edge's page card: inset a little, round corners, a hairline around it.
        let m = px(Self.cardInset)
        let vw = max(1, cw - 2 * m), vh = max(1, ch - top - m)
        MoveWindow(view, m, top, vw, vh, true)
        let rr = px(Self.cardRadius) * 2
        SetWindowRgn(view, CreateRoundRectRgn(0, 0, vw + 1, vh + 1, rr, rr), true)
        let strip = px(Self.stripHeight)
        // Caption buttons: Edge's (46 x the strip).
        let bw = px(46)
        closeRect = RECT(left: cw - bw, top: 0, right: cw, bottom: strip)
        maxRect = RECT(left: cw - 2 * bw, top: 0, right: cw - bw, bottom: strip)
        minRect = RECT(left: cw - 3 * bw, top: 0, right: cw - 2 * bw, bottom: strip)
        // Toolbar.
        let b = px(36), y = strip + (px(Self.toolbarHeight) - b) / 2, g = px(4)
        backRect = RECT(left: px(8), top: y, right: px(8) + b, bottom: y + b)
        // Forward shows only when it leads somewhere (Edge's default).
        let showForward = tabs.first(where: \.active)?.canGoForward ?? true
        forwardRect = showForward ? RECT(left: backRect.right + g, top: y, right: backRect.right + g + b, bottom: y + b) : RECT()
        let afterNav = showForward ? forwardRect.right : backRect.right
        refreshRect = RECT(left: afterNav + g, top: y, right: afterNav + g + b, bottom: y + b)
        moreRect = RECT(left: cw - px(8) - b, top: y, right: cw - px(8), bottom: y + b)
        profileRect = profile == nil ? RECT() : RECT(left: moreRect.left - g - b, top: y, right: moreRect.left - g, bottom: y + b)
        let afterProfile = profile == nil ? moreRect.left : profileRect.left
        favoritesRect = RECT(left: afterProfile - g - b, top: y, right: afterProfile - g, bottom: y + b)
        vpnRect = vpnState == nil ? RECT() : RECT(left: favoritesRect.left - g - b, top: y, right: favoritesRect.left - g, bottom: y + b)
        let rightEdge = vpnState == nil ? favoritesRect.left : vpnRect.left
        let ph = px(32), py = strip + (px(Self.toolbarHeight) - ph) / 2
        pillRect = RECT(left: refreshRect.right + px(10), top: py, right: rightEdge - px(10), bottom: py + ph)
        siteRect = RECT(left: pillRect.left + px(6), top: pillRect.top + px(4), right: pillRect.left + px(32), bottom: pillRect.bottom - px(4))
        // Edge's star at the field's right end: this page in Favorites.
        starRect = RECT(left: pillRect.right - px(34), top: pillRect.top + px(2), right: pillRect.right - px(6), bottom: pillRect.bottom - px(2))
        let eh = px(18)
        MoveWindow(edit, pillRect.left + px(36), py + (ph - eh) / 2, max(px(40), starRect.left - pillRect.left - px(40)), eh, true)
        layoutTabs(width: cw)
        InvalidateRect(frame, nil, false)
    }

    private func layoutTabs(width: Int32) {
        let n = Int32(max(tabs.count, 1))
        // Edge's tab actions button, then the tabs (its profile button is
        // on the toolbar's right now).
        let ts = px(28), tsy = px(6)
        let x0 = px(8)
        tabActionsRect = RECT(left: x0, top: tsy, right: x0 + ts, bottom: tsy + ts)
        let left = tabActionsRect.right + px(8), right = minRect.left - px(40)  // room to drag the window
        let newW = px(36)
        let tabW = min(px(240), max(px(48), (right - left - newW) / n))
        var x = left
        let top = px(8), bottom = px(Self.stripHeight)
        tabRects = tabs.map { t in
            let r = RECT(left: x, top: top, right: x + tabW, bottom: bottom)
            let cs = px(24), cy = r.top + (r.bottom - r.top - cs) / 2
            let c = RECT(left: r.right - px(8) - cs, top: cy, right: r.right - px(8), bottom: cy + cs)
            x += tabW
            return (t.id, r, c)
        }
        let ns = px(28), ny = top + (bottom - top - ns) / 2
        newTabRect = RECT(left: x + px(6), top: ny, right: x + px(6) + ns, bottom: ny + ns)
    }

    // MARK: Painting

    private func colorref(_ argb: UInt32) -> COLORREF {
        COLORREF((argb >> 16) & 0xff) | COLORREF((argb >> 8) & 0xff) << 8 | COLORREF(argb & 0xff) << 16
    }

    private func fillRect(_ dc: HDC?, _ r: RECT, _ argb: UInt32) {
        bromure_fill_round_rect(dc, Float(r.left), Float(r.top), Float(r.right - r.left), Float(r.bottom - r.top), 0, argb, 0, 0)
    }

    private func round(_ dc: HDC?, _ r: RECT, _ radius: Double, _ argb: UInt32, border: UInt32 = 0, width: Double = 0) {
        bromure_fill_round_rect(dc, Float(r.left), Float(r.top), Float(r.right - r.left), Float(r.bottom - r.top),
                                Float(radius * scale), argb, border, Float(width * scale))
    }

    private func text(_ dc: HDC?, _ s: String, _ r: RECT, _ argb: UInt32, font f: HFONT?, flags: Int32) {
        let old = SelectObject(dc, f)
        SetTextColor(dc, colorref(argb))
        var rr = r
        var w = Array(s.utf16) + [0]
        DrawTextW(dc, &w, -1, &rr, UINT(flags))
        SelectObject(dc, old)
    }

    private func glyph(_ dc: HDC?, _ code: UInt16, _ r: RECT, _ argb: UInt32, small: Bool = false) {
        text(dc, String(utf16CodeUnits: [code], count: 1), r, argb, font: small ? smallIconFont : iconFont,
             flags: DT_SINGLELINE | DT_VCENTER | DT_CENTER | DT_NOPREFIX)
    }

    func paint() {
        var ps = PAINTSTRUCT()
        let screen = BeginPaint(frame, &ps)
        defer { EndPaint(frame, &ps) }
        var cr = RECT()
        GetClientRect(frame, &cr)
        let cw = cr.right, h = height, strip = px(Self.stripHeight)
        guard cw > 0 else { return }
        let dc = CreateCompatibleDC(screen)
        let bmp = CreateCompatibleBitmap(screen, cw, h)
        let oldBmp = SelectObject(dc, bmp)
        SetBkMode(dc, TRANSPARENT)
        let p = palette
        // The title bar (the tab strip), the toolbar under it.
        fillRect(dc, RECT(left: 0, top: 0, right: cw, bottom: strip), active ? p.frame : p.frameInactive)
        fillRect(dc, RECT(left: 0, top: strip, right: cw, bottom: h), p.tab)
        // Tabs: the active one joins the toolbar; hovered ones get a soft
        // background; separators between the others.
        let activeIndex = tabs.firstIndex(where: \.active)
        for (i, t) in tabs.enumerated() where i < tabRects.count {
            let r = tabRects[i].tab
            if i == activeIndex {
                bromure_fill_tab(dc, Float(r.left), Float(r.top), Float(r.right - r.left), Float(r.bottom - r.top),
                                 Float(8 * scale), p.tab)
            } else if hover == .tab(i) || hover == .tabClose(i) {
                round(dc, RECT(left: r.left + px(2), top: r.top + px(2), right: r.right - px(2), bottom: r.bottom - px(4)),
                      6, p.hoverTab)
            } else if i + 1 != activeIndex, i + 1 < tabs.count, hover != .tab(i + 1), hover != .tabClose(i + 1) {
                fillRect(dc, RECT(left: r.right - 1, top: r.top + px(9), right: r.right, bottom: r.bottom - px(9)), p.separator)
            }
            // Favicon (or a page glyph), title, close.
            var x = r.left + px(12)
            let s = px(16), iy = r.top + (r.bottom - r.top - s) / 2
            if let icon = icon(for: t) {
                let mem = CreateCompatibleDC(dc)
                let old = SelectObject(mem, icon)
                AlphaBlend(dc, x, iy, s, s, mem, 0, 0, s, s,
                           BLENDFUNCTION(BlendOp: BYTE(AC_SRC_OVER), BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: BYTE(AC_SRC_ALPHA)))
                SelectObject(mem, old)
                DeleteDC(mem)
            } else {
                glyph(dc, 0xE7C3 /* Page */, RECT(left: x, top: iy, right: x + s, bottom: iy + s), p.secondary, small: true)
            }
            x += s + px(8)
            let closeVisible = r.right - r.left > px(90) || i == activeIndex
            let titleRight = closeVisible ? tabRects[i].close.left - px(2) : r.right - px(8)
            var label = t.title.isEmpty ? (t.url.isEmpty || t.url == "about:blank" ? "New tab" : t.url) : t.title
            if t.usingCamera || t.usingMicrophone { label = "\u{25CF} " + label }
            text(dc, label, RECT(left: x, top: r.top, right: titleRight, bottom: r.bottom),
                 i == activeIndex ? p.text : p.textInactive, font: font,
                 flags: DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX)
            if closeVisible {
                let c = tabRects[i].close
                if hover == .tabClose(i) { round(dc, c, 4, p.buttonHover) }
                glyph(dc, 0xE8BB /* ChromeClose */, c, p.secondary, small: true)
            }
        }
        if let badge = profile {
            if hover == .profile { round(dc, profileRect, 4, p.buttonHover) }
            let d = px(20), r = profileRect
            let a = RECT(left: r.left + (r.right - r.left - d) / 2, top: r.top + (r.bottom - r.top - d) / 2,
                         right: r.left + (r.right - r.left - d) / 2 + d, bottom: r.top + (r.bottom - r.top - d) / 2 + d)
            round(dc, a, 10, badge.color)
            text(dc, String(badge.name.prefix(1)).uppercased(), a, 0xFFFFFFFF, font: font,
                 flags: DT_SINGLELINE | DT_VCENTER | DT_CENTER | DT_NOPREFIX)
        }
        round(dc, tabActionsRect, 6, hover == .tabActions ? p.hoverTab : p.tabActions)
        glyph(dc, 0xE70D /* ChevronDown */, tabActionsRect, p.text, small: true)
        if hover == .newTab { round(dc, newTabRect, 4, p.hoverTab) }
        glyph(dc, 0xE710 /* Add */, newTabRect, p.text)
        // Caption buttons.
        let zoomed = IsZoomed(frame)
        for (part, r, code) in [(Part.minimize, minRect, UInt16(0xE921)), (.maximize, maxRect, zoomed ? 0xE923 : 0xE922),
                                (.close, closeRect, 0xE8BB)] {
            let hot = hover == part
            if hot { fillRect(dc, r, part == .close ? p.closeHover : p.buttonHover) }
            glyph(dc, code, r, hot && part == .close ? 0xFFFFFFFF : (active ? p.text : p.textInactive), small: true)
        }
        // Toolbar buttons.
        let activeTab = activeIndex.map { tabs[$0] }
        let backOff = activeTab?.canGoBack == false
        for (part, r, code) in [(Part.back, backRect, UInt16(0xE72B)), (.forward, forwardRect, 0xE72A),
                                (.refresh, refreshRect, 0xE72C), (.favorites, favoritesRect, 0xE728), (.more, moreRect, 0xE712)]
            where r.right > r.left {
            let off = part == .back && backOff
            if hover == part && !off { round(dc, r, 4, p.buttonHover) }
            glyph(dc, code, r, off ? p.separator : p.text)
        }
        // Edge's VPN button: lit while WARP is connected.
        if let st = vpnState {
            if hover == .vpn { round(dc, vpnRect, 4, p.buttonHover) }
            if st == "connected" { round(dc, RECT(left: vpnRect.left + px(6), top: vpnRect.top + px(6), right: vpnRect.right - px(6),
                                                  bottom: vpnRect.bottom - px(6)), 6, p.focusRing) }
            glyph(dc, 0xE705 /* VPN */, vpnRect, st == "connected" ? 0xFFFFFFFF : (st == "connecting" ? p.secondary : p.text),
                  small: true)
        }
        // The address pill: a lock for https, an info mark otherwise.
        if editFocused {
            round(dc, pillRect, 16, p.pillFocused, border: p.focusRing, width: 2)
        } else {
            round(dc, pillRect, 16, p.pill, border: p.pillBorder, width: 1)
        }
        let secure = activeTab?.url.lowercased().hasPrefix("https://") == true
        if hover == .siteInfo && secure { round(dc, siteRect, 12, p.buttonHover) }
        let lockRect = RECT(left: pillRect.left + px(8), top: pillRect.top, right: pillRect.left + px(32), bottom: pillRect.bottom)
        glyph(dc, secure ? 0xE72E /* Lock */ : 0xE946 /* Info */, lockRect, p.secondary, small: true)
        // The star: filled (Edge's blue) when the page is a favorite.
        if let u = activeTab?.url, u.hasPrefix("http") {
            if hover == .star { round(dc, starRect, 12, p.buttonHover) }
            let starred = bookmarked.contains(u)
            glyph(dc, starred ? 0xE735 /* FavoriteStarFill */ : 0xE734 /* FavoriteStar */, starRect,
                  starred ? p.focusRing : p.secondary, small: true)
        }
        BitBlt(screen, 0, 0, cw, h, dc, 0, 0, SRCCOPY)
        // Around the page card: the toolbar's colour, and the card's hairline.
        let m = px(Self.cardInset)
        if cr.bottom > h {
            fillRect(screen, RECT(left: 0, top: h, right: m, bottom: cr.bottom), p.tab)
            fillRect(screen, RECT(left: cw - m, top: h, right: cw, bottom: cr.bottom), p.tab)
            fillRect(screen, RECT(left: 0, top: cr.bottom - m, right: cw, bottom: cr.bottom), p.tab)
            bromure_fill_round_rect(screen, Float(m - 1), Float(h - 1), Float(cw - 2 * m + 2), Float(cr.bottom - h - m + 2),
                                    Float(Self.cardRadius * scale), 0, p.toolbarLine, 1)
        }
        SelectObject(dc, oldBmp)
        DeleteObject(bmp)
        DeleteDC(dc)
    }

    /// The tab's favicon at 16 DIP, decoded (WIC) when its bytes change.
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

    // MARK: Hit testing

    private func inside(_ r: RECT, _ x: Int32, _ y: Int32) -> Bool { x >= r.left && x < r.right && y >= r.top && y < r.bottom }

    func part(at x: Int32, _ y: Int32) -> Part {
        if inside(closeRect, x, y) { return .close }
        if inside(maxRect, x, y) { return .maximize }
        if inside(minRect, x, y) { return .minimize }
        for (i, t) in tabRects.enumerated() where inside(t.tab, x, y) {
            let closeVisible = t.tab.right - t.tab.left > px(90) || (i < tabs.count && tabs[i].active)
            return closeVisible && inside(t.close, x, y) ? .tabClose(i) : .tab(i)
        }
        if inside(newTabRect, x, y) { return .newTab }
        if inside(tabActionsRect, x, y) { return .tabActions }
        if inside(profileRect, x, y) { return .profile }
        if inside(favoritesRect, x, y) { return .favorites }
        if inside(starRect, x, y) { return .star }
        if inside(backRect, x, y) { return .back }
        if inside(forwardRect, x, y) { return .forward }
        if inside(refreshRect, x, y) { return .refresh }
        if inside(moreRect, x, y) { return .more }
        if inside(vpnRect, x, y) { return .vpn }
        if inside(siteRect, x, y) { return .siteInfo }
        if y < px(Self.stripHeight) { return .caption }
        return .none
    }

    private func clientPoint(_ lp: LPARAM, screen: Bool) -> (Int32, Int32) {
        var pt = POINT(x: Int32(Int16(truncatingIfNeeded: lp & 0xffff)), y: Int32(Int16(truncatingIfNeeded: (lp >> 16) & 0xffff)))
        if screen { ScreenToClient(frame, &pt) }
        return (pt.x, pt.y)
    }

    private func setHover(_ p: Part) {
        guard p != hover else { return }
        hover = p
        var r = RECT(left: 0, top: 0, right: 0, bottom: height)
        var cr = RECT()
        GetClientRect(frame, &cr)
        r.right = cr.right
        InvalidateRect(frame, &r, false)
    }

    private func track(nonclient: Bool) {
        guard !tracking else { return }
        var tme = TRACKMOUSEEVENT(cbSize: DWORD(MemoryLayout<TRACKMOUSEEVENT>.size),
                                  dwFlags: DWORD(TME_LEAVE) | (nonclient ? DWORD(TME_NONCLIENT) : 0), hwndTrack: frame, dwHoverTime: 0)
        tracking = TrackMouseEvent(&tme)
    }

    // MARK: Messages

    func handle(_ msg: UINT, _ wp: WPARAM, _ lp: LPARAM) -> LRESULT? {
        switch Int32(msg) {
        case WM_NCCALCSIZE where wp != 0:
            // No system title bar; the borders stay (and, maximized, the
            // part of the frame Windows puts off-screen is taken back).
            guard let params = UnsafeMutablePointer<NCCALCSIZE_PARAMS>(bitPattern: Int(lp)) else { return nil }
            let top = params.pointee.rgrc.0.top
            _ = DefWindowProcW(frame, msg, wp, lp)
            params.pointee.rgrc.0.top = top
            if IsZoomed(frame) {
                let dpi = GetDpiForWindow(frame)
                params.pointee.rgrc.0.top += GetSystemMetricsForDpi(SM_CYFRAME, dpi) + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi)
            }
            return 0
        case WM_NCHITTEST:
            let hit = DefWindowProcW(frame, msg, wp, lp)
            guard hit == LRESULT(HTCLIENT) else { return hit }
            let (x, y) = clientPoint(lp, screen: true)
            if !IsZoomed(frame) && y < px(5) { return LRESULT(HTTOP) }
            switch part(at: x, y) {
            case .close: return LRESULT(HTCLOSE)
            case .maximize: return LRESULT(HTMAXBUTTON)  // Windows 11's snap layouts
            case .minimize: return LRESULT(HTMINBUTTON)
            case .caption: return LRESULT(HTCAPTION)
            default: return LRESULT(HTCLIENT)
            }
        case WM_NCMOUSEMOVE:
            let (x, y) = clientPoint(lp, screen: true)
            let p = part(at: x, y)
            setHover([.minimize, .maximize, .close].contains(p) ? p : .none)
            track(nonclient: true)
            return 0
        case WM_NCLBUTTONDOWN where [HTMINBUTTON, HTMAXBUTTON, HTCLOSE].contains(Int32(wp)):
            pressed = Int32(wp) == HTMINBUTTON ? .minimize : Int32(wp) == HTMAXBUTTON ? .maximize : .close
            return 0
        case WM_NCLBUTTONUP where [HTMINBUTTON, HTMAXBUTTON, HTCLOSE].contains(Int32(wp)):
            let p: Part = Int32(wp) == HTMINBUTTON ? .minimize : Int32(wp) == HTMAXBUTTON ? .maximize : .close
            defer { pressed = .none }
            guard p == pressed else { return 0 }
            switch p {
            case .minimize: ShowWindow(frame, SW_MINIMIZE)
            case .maximize: ShowWindow(frame, IsZoomed(frame) ? SW_RESTORE : SW_MAXIMIZE)
            default: PostMessageW(frame, UINT(WM_CLOSE), 0, 0)
            }
            return 0
        case WM_MOUSEMOVE:
            let (x, y) = clientPoint(lp, screen: false)
            setHover(part(at: x, y))
            track(nonclient: false)
            return 0
        case 0x02A3, 0x02A2:  // WM_MOUSELEAVE, WM_NCMOUSELEAVE
            tracking = false
            setHover(.none)
            return 0
        case WM_LBUTTONDOWN, WM_MBUTTONUP:
            let (x, y) = clientPoint(lp, screen: false)
            click(part(at: x, y), middle: msg == UINT(WM_MBUTTONUP))
            return 0
        case WM_PAINT:
            paint()
            return 0
        case WM_ERASEBKGND:
            return 1
        case WM_SIZE:
            suggestions.hide()
            layout()
            return 0
        case WM_MOVE:
            suggestions.hide()
            return nil
        case WM_ACTIVATE:
            active = (wp & 0xffff) != 0
            InvalidateRect(frame, nil, false)
            return nil
        case WM_COMMAND where lp == LPARAM(Int(bitPattern: UnsafeRawPointer(edit))):
            let code = Int32((wp >> 16) & 0xffff)
            if code == EN_CHANGE, editFocused, !settingAddress {
                suggestions.update(text: addressText(), anchor: pillRect)
            }
            if code == EN_SETFOCUS { loadSuggestions() }
            if code == EN_KILLFOCUS { suggestions.hide() }
            if code == EN_SETFOCUS || code == EN_KILLFOCUS {
                editFocused = code == EN_SETFOCUS
                if editFocused { PostMessageW(edit, UINT(EM_SETSEL), 0, -1) }
                InvalidateRect(frame, nil, false)
            }
            return 0
        case WM_COMMAND where lp == 0:
            menuCommand(Int(wp & 0xffff))
            return 0
        case WM_CTLCOLOREDIT:
            let dc = HDC(OpaquePointer(bitPattern: UInt(wp)))
            let bg = editFocused ? palette.pillFocused : palette.pill
            SetBkColor(dc, colorref(bg))
            SetTextColor(dc, colorref(palette.text))
            return LRESULT(Int(bitPattern: UnsafeRawPointer(Self.brush(colorref(bg)))))
        case WM_SETTINGCHANGE:
            readTheme()
            InvalidateRect(frame, nil, false)
            InvalidateRect(edit, nil, true)
            return nil
        case WM_DPICHANGED:
            scale = Double(Int(wp & 0xffff)) / 96
            makeFonts()
            return nil  // the window resizes itself
        default:
            return nil
        }
    }

    private static var brushes: [COLORREF: HBRUSH] = [:]
    private static func brush(_ c: COLORREF) -> HBRUSH {
        if let b = brushes[c] { return b }
        let b = CreateSolidBrush(c)!
        brushes[c] = b
        return b
    }

    // MARK: Actions

    private func click(_ p: Part, middle: Bool) {
        let activeID = tabs.first(where: \.active)?.id
        switch p {
        case .tab(let i) where i < tabs.count:
            if middle { link?.close(tabs[i].id) } else { link?.activate(tabs[i].id); onFocusView?() }
        case .tabClose(let i) where i < tabs.count:
            link?.close(tabs[i].id)
        case .newTab where !middle: newTab()
        case .back where !middle: if let activeID { link?.back(activeID) }
        case .forward where !middle: if let activeID { link?.forward(activeID) }
        case .refresh where !middle: if let activeID { link?.reload(activeID) }
        case .more where !middle: showMenu()
        case .vpn where !middle: onVPN?()
        case .siteInfo where !middle: showCertificate()
        case .tabActions where !middle: showTabsMenu()
        case .favorites where !middle: showFavorites()
        case .star where !middle:
            // Chromium's bookmark dialog (add, or edit/remove when it's one).
            link?.bookmarkPage()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshBookmarks() }
        case .profile where !middle:
            // Under the button, right-aligned (it's at the toolbar's right, as Edge's).
            popup(profileMenu?() ?? [], base: 1000, x: profileRect.right, y: profileRect.bottom, right: true)
        default: break
        }
    }

    func newTab() {
        link?.newTab()
        focusAddress()
    }

    func focusAddress() {
        SetFocus(edit)
        SendMessageW(edit, UINT(EM_SETSEL), 0, -1)
    }

    private func addressText() -> String {
        let n = GetWindowTextLengthW(edit)
        var buf = [WCHAR](repeating: 0, count: Int(n) + 1)
        GetWindowTextW(edit, &buf, n + 1)
        return String(decodingCString: buf, as: UTF16.self)
    }

    /// The address field's text to the active tab (a new one if none).
    func go() {
        let url = Self.normalizedURL(addressText())
        guard !url.isEmpty else { return }
        if let id = tabs.first(where: \.active)?.id { link?.navigate(id, url: url) } else { link?.newTab(url: url) }
        onFocusView?()
    }

    func cancelEdit() {
        showActiveURL(force: true)
        onFocusView?()
    }

    func setAddress(_ s: String) {
        var w = Array(s.utf16) + [0]
        settingAddress = true
        SetWindowTextW(edit, &w)
        settingAddress = false
    }

    /// A URL as Edge's address field shows it: a site's root without its slash.
    static func displayURL(_ url: String) -> String {
        guard let u = URL(string: url), u.path == "/", u.query == nil, u.fragment == nil, url.hasSuffix("/") else { return url }
        return String(url.dropLast())
    }

    /// What was typed, as a URL: as it is with a scheme, https:// for what
    /// looks like a host, else a search.
    static func normalizedURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }
        let lower = s.lowercased()
        if ["http://", "https://", "about:", "chrome://", "file://", "data:"].contains(where: { lower.hasPrefix($0) }) { return s }
        if !s.contains(" ") && (s.contains(".") || lower.hasPrefix("localhost")) && !s.hasSuffix(".") { return "https://" + s }
        return "https://duckduckgo.com/?q=" + (s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s)
    }

    private func showActiveURL(force: Bool) {
        guard force || GetFocus() != edit else { return }
        let url = tabs.first(where: \.active)?.url ?? ""
        setAddress(url == "about:blank" ? "" : Self.displayURL(url))
    }

    /// The guest's bookmarks (for the star), fetched off the window's thread.
    private func refreshBookmarks() {
        guard let link, !bookmarksFetching else { return }
        bookmarksFetching = true
        DispatchQueue.global().async { [weak self] in
            let set = link.bookmarkedURLs()
            self?.onWindowThread? { [weak self] in
                guard let self else { return }
                self.bookmarksFetching = false
                if set != self.bookmarked { self.bookmarked = set; InvalidateRect(self.frame, nil, false) }
            }
        }
    }

    /// The tabs from the guest changed.
    func refresh() {
        guard let link else { return }
        let before = tabs.first(where: \.active).map { ($0.url, $0.canGoForward) }
        tabs = link.snapshot
        let now = tabs.first(where: \.active).map { ($0.url, $0.canGoForward) }
        if before?.0 != now?.0 || before?.1 != now?.1 {
            layout()  // Forward comes and goes
            refreshBookmarks()
        }
        for (id, c) in icons where !tabs.contains(where: { $0.id == id }) {
            DeleteObject(c.bitmap)
            icons[id] = nil
        }
        if !tabs.isEmpty { hadTabs = true }
        // Every tab closed: the window goes too (as on macOS).
        if hadTabs && tabs.isEmpty { onCloseWindow?(); return }
        showActiveURL(force: false)
        refreshTitle()
        var cr = RECT()
        GetClientRect(frame, &cr)
        layoutTabs(width: cr.right)
        InvalidateRect(frame, nil, false)
    }

    // MARK: History, favorites, print, the certificate (tab-agent's replies)

    /// Runs `work` off the window's thread (it waits for the guest), then
    /// `ui` with its result on the window's thread (BrowserWindow.perform).
    var onWindowThread: ((@escaping () -> Void) -> Void)?
    private func background<T>(_ work: @escaping () -> T, then ui: @escaping (T) -> Void) {
        let main = onWindowThread
        Thread {
            let r = work()
            main? { ui(r) }
        }.start()
    }

    private func list(_ entries: [(MenuItem, (() -> Void)?)], under r: RECT) {
        popupAction = { i in if i < entries.count { entries[i].1?() } }
        popup(entries.map(\.0), base: 2000, x: r.right, y: r.bottom, right: true)
    }

    /// Edge's History: recently visited and recently closed, then the full history.
    func showHistory(atPointer: Bool) {
        guard let link else { return }
        background({ link.history() }) { [weak self] h in
            guard let self else { return }
            var e: [(MenuItem, (() -> Void)?)] = []
            if !h.closed.isEmpty {
                e.append((MenuItem(title: "Recently closed", enabled: false), nil))
                for (t, u) in h.closed.prefix(10) { e.append((MenuItem(title: t), { [weak self] in self?.open(u) })) }
                e.append((.separator, nil))
            }
            e.append((MenuItem(title: "Recently visited", enabled: false), nil))
            for (t, u) in h.visited.prefix(15) { e.append((MenuItem(title: t), { [weak self] in self?.open(u) })) }
            if h.visited.isEmpty { e.append((MenuItem(title: "(nothing yet)", enabled: false), nil)) }
            e.append((.separator, nil))
            e.append((MenuItem(title: "Full history"), { [weak self] in self?.link?.newTab(url: "chrome://history") }))
            self.list(e, under: self.moreRect)
        }
    }

    /// Edge's Favorites: the guest's bookmarks (folders as headings).
    func showFavorites() {
        guard let link else { return }
        background({ link.bookmarks() }) { [weak self] tree in
            guard let self else { return }
            var e: [(MenuItem, (() -> Void)?)] = []
            func add(_ nodes: [TabLink.Bookmark], indent: String) {
                for n in nodes where e.count < 300 {
                    switch n {
                    case .url(let t, let u): e.append((MenuItem(title: indent + t), { [weak self] in self?.open(u) }))
                    case .folder(let t, let kids):
                        e.append((MenuItem(title: indent + t, enabled: false), nil))
                        add(kids, indent: indent + "    ")
                    }
                }
            }
            add(tree, indent: "")
            if e.isEmpty { e.append((MenuItem(title: "(no favorites yet: Ctrl+D adds the page)", enabled: false), nil)) }
            e.append((.separator, nil))
            e.append((MenuItem(title: "Manage favorites"), { [weak self] in self?.link?.newTab(url: "chrome://bookmarks") }))
            self.list(e, under: self.moreRect)
        }
    }

    private func open(_ url: String) {
        if let id = tabs.first(where: \.active)?.id { link?.navigate(id, url: url) } else { link?.newTab(url: url) }
        onFocusView?()
    }

    /// The downloads' folder (Downloads\Bromure), in Explorer.
    func openDownloads() {
        let home = ProcessInfo.processInfo.environment["USERPROFILE"] ?? NSHomeDirectory()
        let dir = home + "\\Downloads\\Bromure"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let w = Array(dir.utf16) + [0], verb = Array("open".utf16) + [0]
        ShellExecuteW(frame, verb, w, nil, nil, SW_SHOWNORMAL)
    }

    /// The page as a PDF (the guest's Chromium prints it), opened in Windows'
    /// PDF handler to print. Refused by the guest unless the profile allows
    /// printing.
    func printPage() {
        guard let link, let tab = tabs.first(where: \.active) else { return }
        let window = frame
        background({ link.printPDF(tab.id) }) { pdf in
            guard let pdf else {
                let t = Array("Bromure".utf16) + [0]
                let m = Array("This page couldn't be printed (printing may be off for this profile).".utf16) + [0]
                MessageBoxW(window, m, t, UINT(MB_OK | MB_ICONINFORMATION))
                return
            }
            let dir = Self.printDirectory
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            var name = String(tab.title.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }.prefix(60))
                .trimmingCharacters(in: .whitespaces)
            if name.isEmpty { name = "Page" }
            let path = dir + "\\" + name + ".pdf"
            guard (try? pdf.write(to: URL(fileURLWithPath: path))) != nil else { return }
            let w = Array(path.utf16) + [0], verb = Array("open".utf16) + [0]
            ShellExecuteW(window, verb, w, nil, nil, SW_SHOWNORMAL)
        }
    }

    /// Printed pages wait here for the PDF viewer (emptied when the app starts).
    static var printDirectory: String {
        (ProcessInfo.processInfo.environment["TEMP"] ?? NSTemporaryDirectory()) + "\\Bromure-print"
    }

    /// The lock: the site's certificate, in Windows' certificate dialog.
    func showCertificate() {
        guard let link, let url = tabs.first(where: \.active)?.url, let u = URL(string: url), u.scheme == "https",
              let host = u.host else { return }
        let origin = "https://" + host + (u.port.map { ":\($0)" } ?? "")
        let window = frame
        background({ link.certificates(origin: origin) }) { certs in
            guard !certs.isEmpty else { return }
            let title = Array(host.utf16) + [0]
            // One buffer, each certificate at its offset.
            let all = [UInt8](certs.reduce(Data(), +))
            let lens = certs.map { UInt32($0.count) }
            all.withUnsafeBufferPointer { base in
                var off = 0
                let ptrs: [UnsafePointer<UInt8>?] = lens.map { l in defer { off += Int(l) }; return base.baseAddress.map { $0 + off } }
                _ = ptrs.withUnsafeBufferPointer { p in
                    lens.withUnsafeBufferPointer { l in
                        title.withUnsafeBufferPointer { t in
                            bromure_show_certificates(UnsafeMutableRawPointer(window), p.baseAddress, l.baseAddress, Int32(certs.count), t.baseAddress)
                        }
                    }
                }
            }
        }
    }

    /// Edge's: "page - profile - Bromure".
    private func refreshTitle() {
        let a = tabs.first(where: \.active)
        var parts = a.map { [$0.title.isEmpty ? $0.url : $0.title] } ?? []
        if let profile { parts.append(profile.name) }
        parts.append("Bromure")
        onTitle?(parts.joined(separator: " - "))
    }

    /// The guest's browser shortcuts (Openbox grabs them in native-chrome
    /// mode; tab-agent passes them on).
    func shortcut(_ key: String) -> Bool {
        let activeID = tabs.first(where: \.active)?.id
        switch key {
        case "t": newTab()
        case "w": link?.closeActive()
        case "l": focusAddress()
        case "r": if let activeID { link?.reload(activeID) }
        case "[": if let activeID { link?.back(activeID) }
        case "]": if let activeID { link?.forward(activeID) }
        case "n", "private-window": onNewWindow?()
        case "q": onCloseWindow?()
        case "m": ShowWindow(frame, SW_MINIMIZE)
        case "p": printPage()
        case "h", "history": showHistory(atPointer: false)
        case "bookmarks-manager": link?.newTab(url: "chrome://bookmarks")
        default: return false
        }
        return true
    }

    // MARK: The "..." menu (Edge's "Settings and more")

    private func showMenu() {
        guard let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        func item(_ id: UInt, _ title: String, checked: Bool = false, enabled: Bool = true) {
            var t = Array(title.utf16) + [0]
            AppendMenuW(menu, UINT(MF_STRING) | (checked ? UINT(MF_CHECKED) : 0) | (enabled ? 0 : UINT(MF_GRAYED)), UINT_PTR(id), &t)
        }
        item(1, "New tab\tCtrl+T")
        item(2, "New window\tCtrl+N")
        let extra = settingsMenu?() ?? []
        if !extra.isEmpty {
            AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
            Self.append(extra, to: menu, base: 100)
        }
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        item(5, "History\tCtrl+H")
        item(6, "Favorites")
        item(7, "Downloads")
        item(4, "Print...\tCtrl+P")
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        item(3, "Close window")
        var pt = POINT(x: moreRect.right, y: moreRect.bottom)
        ClientToScreen(frame, &pt)
        // The choice comes back as WM_COMMAND (menuCommand).
        TrackPopupMenu(menu, UINT(TPM_RIGHTALIGN | TPM_TOPALIGN), pt.x, pt.y, 0, frame, nil)
    }

    private static func append(_ items: [MenuItem], to menu: HMENU, base: Int) {
        for (i, it) in items.enumerated().prefix(800) {
            if it.title.isEmpty { AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil); continue }
            var t = Array(it.title.replacingOccurrences(of: "&", with: "&&").utf16) + [0]
            AppendMenuW(menu, UINT(MF_STRING) | (it.checked ? UINT(MF_CHECKED) : 0) | (it.enabled ? 0 : UINT(MF_GRAYED)),
                        UINT_PTR(base + i), &t)
        }
    }

    /// A menu of the app's items under (x, y), in client coordinates.
    private func popup(_ items: [MenuItem], base: Int, x: Int32, y: Int32, right: Bool) {
        guard !items.isEmpty, let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        Self.append(items, to: menu, base: base)
        var pt = POINT(x: x, y: y)
        ClientToScreen(frame, &pt)
        TrackPopupMenu(menu, UINT(right ? TPM_RIGHTALIGN : TPM_LEFTALIGN) | UINT(TPM_TOPALIGN), pt.x, pt.y, 0, frame, nil)
    }

    /// Edge's tab actions menu: the open tabs (and a new one).
    private func showTabsMenu() {
        guard let menu = CreatePopupMenu() else { return }
        defer { DestroyMenu(menu) }
        for (i, t) in tabs.enumerated().prefix(100) {
            let label = t.title.isEmpty ? (t.url.isEmpty ? "New tab" : t.url) : t.title
            var w = Array(String(label.prefix(80)).replacingOccurrences(of: "&", with: "&&").utf16) + [0]
            AppendMenuW(menu, UINT(MF_STRING) | (t.active ? UINT(MF_CHECKED) : 0), UINT_PTR(200 + i), &w)
        }
        AppendMenuW(menu, UINT(MF_SEPARATOR), 0, nil)
        var nt = Array("New tab\tCtrl+T".utf16) + [0]
        AppendMenuW(menu, UINT(MF_STRING), 1, &nt)
        var pt = POINT(x: tabActionsRect.left, y: tabActionsRect.bottom)
        ClientToScreen(frame, &pt)
        TrackPopupMenu(menu, UINT(TPM_LEFTALIGN | TPM_TOPALIGN), pt.x, pt.y, 0, frame, nil)
    }

    private func menuCommand(_ cmd: Int) {
        switch cmd {
        case 200..<300 where cmd - 200 < tabs.count:
            link?.activate(tabs[cmd - 200].id)
            onFocusView?()
        case 1: newTab()
        case 2: onNewWindow?()
        case 3: onCloseWindow?()
        case 4: printPage()
        case 5: showHistory(atPointer: false)
        case 6: showFavorites()
        case 7: openDownloads()
        case 100..<200: onSettingsItem?(cmd - 100)
        case 1000..<1800: onProfileItem?(cmd - 1000)
        case 2000..<2800: popupAction?(cmd - 2000)
        default: break
        }
    }
}
