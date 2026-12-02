import CWinPlatform
import Foundation
import SandboxEngine
import WinSDK

/// macOS's webcam effects drawn for the guest's camera: a lower third with
/// the name and title, the city and its local time, the logo; premultiplied
/// BGRA the size of the frames (webcam.c blends it into each). Face swap is
/// macOS's alone (its Vision/ONNX pipeline).
enum CameraOverlay {
    /// The overlay, or nil when the effects draw nothing.
    static func render(_ e: WebcamEffects, width: Int, height: Int, now: Date = Date()) -> [UInt8]? {
        let hasText = !e.displayName.isEmpty || !e.displayTitle.isEmpty || !e.cityName.isEmpty || !e.timeZoneIdentifier.isEmpty
        guard hasText || e.logoPNGData != nil, width > 0, height > 0 else { return nil }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let size = Int(Double(height) * max(1, min(12, e.fontSizePercent)) / 100)  // the name's height
        let margin = height / 24

        // A panel: black at 60% (premultiplied: color 0, alpha 153).
        func panel(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
            for yy in max(0, y)..<min(height, y + h) {
                for xx in max(0, x)..<min(width, x + w) { out[(yy * width + xx) * 4 + 3] = 153 }
            }
        }
        // White text over what's there: the text's coverage (drawn white on
        // black by GDI, anti-aliased) is its alpha.
        func text(_ s: String, _ x: Int, _ y: Int, height th: Int, bold: Bool, right: Bool = false) -> (w: Int, h: Int) {
            guard !s.isEmpty else { return (0, 0) }
            var bi = BITMAPINFO()
            bi.bmiHeader.biSize = DWORD(MemoryLayout<BITMAPINFOHEADER>.size)
            bi.bmiHeader.biWidth = Int32(width)
            bi.bmiHeader.biHeight = -Int32(th * 2)
            bi.bmiHeader.biPlanes = 1
            bi.bmiHeader.biBitCount = 32
            var bits: UnsafeMutableRawPointer?
            let screen = GetDC(nil)
            defer { ReleaseDC(nil, screen) }
            guard let dib = CreateDIBSection(screen, &bi, UINT(DIB_RGB_COLORS), &bits, nil, 0), let bits else { return (0, 0) }
            defer { DeleteObject(dib) }
            let dc = CreateCompatibleDC(screen)
            defer { DeleteDC(dc) }
            let old = SelectObject(dc, dib)
            defer { SelectObject(dc, old) }
            let face = Array((e.fontFamily == "Helvetica Neue" || e.fontFamily.isEmpty ? "Segoe UI" : e.fontFamily).utf16) + [0]
            let font = CreateFontW(-Int32(th), 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0, DWORD(DEFAULT_CHARSET),
                                   DWORD(OUT_DEFAULT_PRECIS), DWORD(CLIP_DEFAULT_PRECIS), DWORD(ANTIALIASED_QUALITY),
                                   DWORD(DEFAULT_PITCH), face)
            defer { if let font { DeleteObject(font) } }
            let of = SelectObject(dc, font)
            defer { SelectObject(dc, of) }
            SetBkMode(dc, TRANSPARENT)
            SetTextColor(dc, 0x00FFFFFF)
            var w = Array(s.utf16) + [0]
            var r = RECT()
            DrawTextW(dc, &w, -1, &r, UINT(DT_SINGLELINE | DT_CALCRECT | DT_NOPREFIX))
            let tw = min(Int(r.right), width - 2 * margin), tht = Int(r.bottom)
            var dr = RECT(left: 0, top: 0, right: Int32(tw), bottom: Int32(th * 2))
            DrawTextW(dc, &w, -1, &dr, UINT(DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS))
            GdiFlush()
            let src = bits.bindMemory(to: UInt8.self, capacity: width * th * 2 * 4)
            let x0 = right ? x - tw : x
            for yy in 0..<min(th * 2, tht) where y + yy >= 0 && y + yy < height {
                for xx in 0..<tw where x0 + xx >= 0 && x0 + xx < width {
                    let cov = Int(src[(yy * width + xx) * 4 + 1])  // green: white text's coverage
                    guard cov > 0 else { continue }
                    let i = ((y + yy) * width + x0 + xx) * 4
                    let a = Int(out[i + 3])
                    // White over (premultiplied): c = 255*cov + c*(1-cov).
                    for k in 0..<3 { out[i + k] = UInt8((255 * cov + Int(out[i + k]) * (255 - cov)) / 255) }
                    out[i + 3] = UInt8(cov + a * (255 - cov) / 255)
                }
            }
            return (tw, tht)
        }

        // The lower third: name (larger) over title.
        if !e.displayName.isEmpty || !e.displayTitle.isEmpty {
            let small = size * 2 / 3
            let lines = (e.displayName.isEmpty ? 0 : size * 13 / 10) + (e.displayTitle.isEmpty ? 0 : small * 13 / 10)
            let ph = lines + margin
            let py = height - margin - ph
            // The panel's width: the longer line (measured by drawing on a scratch pass).
            let probe = [UInt8](out)
            let nw = text(e.displayName, 0, -10_000, height: size, bold: true).w
            let tw = text(e.displayTitle, 0, -10_000, height: small, bold: false).w
            out = probe
            panel(margin, py, max(nw, tw) + margin, ph)
            var y = py + margin / 2
            if !e.displayName.isEmpty { _ = text(e.displayName, margin + margin / 2, y, height: size, bold: true); y += size * 13 / 10 }
            if !e.displayTitle.isEmpty { _ = text(e.displayTitle, margin + margin / 2, y, height: small, bold: false) }
        }
        // The city and its local time, top right.
        if !e.cityName.isEmpty || !e.timeZoneIdentifier.isEmpty {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            if let tz = TimeZone(identifier: e.timeZoneIdentifier) { f.timeZone = tz }
            let line = [e.cityName, f.string(from: now)].filter { !$0.isEmpty }.joined(separator: "  ")
            let th = size * 3 / 4
            let probe = [UInt8](out)
            let w = text(line, 0, -10_000, height: th, bold: false).w
            out = probe
            panel(width - margin - w - margin, margin, w + margin, th * 13 / 10 + margin / 2)
            _ = text(line, width - margin - margin / 2, margin + margin / 4, height: th, bold: false, right: true)
        }
        // The logo, top left (square, a fifth of the height).
        if let logo = e.logoPNGData, logo.count < 8 << 20 {
            let s = height / 5
            let bmp = logo.withUnsafeBytes { p -> HBITMAP? in
                bromure_decode_icon(p.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(p.count), Int32(s))
            }
            if let bmp {
                defer { DeleteObject(bmp) }
                var bm = BITMAP()
                GetObjectW(bmp, Int32(MemoryLayout<BITMAP>.size), &bm)
                if let px = bm.bmBits?.bindMemory(to: UInt8.self, capacity: s * s * 4) {
                    for yy in 0..<s where margin + yy < height {
                        for xx in 0..<s where margin + xx < width {
                            let sp = (yy * s + xx) * 4, dp = ((margin + yy) * width + margin + xx) * 4
                            let a = Int(px[sp + 3])
                            guard a > 0 else { continue }
                            for k in 0..<4 { out[dp + k] = UInt8(Int(px[sp + k]) + Int(out[dp + k]) * (255 - a) / 255) }
                        }
                    }
                }
            }
        }
        return out
    }
}
