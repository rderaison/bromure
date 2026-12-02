import ACWindows
import Foundation
import WinSDK

/// What the app does before its first window when it can't open one: no
/// browser image yet (offered to be built here, from the agentic-coding
/// image, with a progress window), or an error worth a message (a GUI
/// program has no console to print it to).
enum FirstRun {
    static func message(_ text: String, title: String = "Bromure", icon: Int32 = MB_ICONERROR) {
        let t = Array(title.utf16) + [0], m = Array(text.utf16) + [0]
        MessageBoxW(nil, m, t, UINT(MB_OK) | UINT(icon))
    }

    static func imageReady(_ dir: String) -> Bool {
        ["base.vhdx", "vmlinuz", "initrd.img"].allSatisfy { FileManager.default.fileExists(atPath: dir + "/" + $0) }
    }

    /// True when there's an image to run (there was, or it was just built).
    static func ensureImage(_ dir: String) async -> Bool {
        if imageReady(dir) { return true }
        // The published image first (signed catalog, checked downloads).
        if let img = await ImageDownload.available() {
            let gb = String(format: "%.1f", Double(ImageDownload.bytes(img)) / 1e9)
            let t = Array("Bromure".utf16) + [0]
            let q = Array("Bromure needs its browser image (\(img.description), \(img.version)). Download it now?\n\nAbout \(gb) GB, once.".utf16) + [0]
            guard MessageBoxW(nil, q, t, UINT(MB_OKCANCEL | MB_ICONQUESTION)) == IDOK else { return false }
            let progress = ProgressWindow(title: "Bromure: downloading the browser image")
            do {
                try await ImageDownload.download(img, to: dir, progress: { progress.set($0) })
                progress.close()
                return imageReady(dir)
            } catch {
                progress.close()
                message("The browser image couldn't be downloaded:\n\n\(error)")
                return false
            }
        }
        let installer = BrowserPaths.acImageDir
        guard FileManager.default.fileExists(atPath: installer + "/base.img"), let setup = BrowserPaths.findVMSetup() else {
            message("Bromure has no browser image yet, and none can be built here: building one needs Bromure AC's "
                    + "image (in \(installer)).\n\nInstall Bromure AC, then open Bromure again.", icon: MB_ICONINFORMATION)
            return false
        }
        let t = Array("Bromure".utf16) + [0]
        let q = Array(("Bromure needs its browser image. Build it now?\n\nIt takes about 6 minutes, and about 4 GB in "
                       + dir.replacingOccurrences(of: "/", with: "\\") + ".").utf16) + [0]
        guard MessageBoxW(nil, q, t, UINT(MB_OKCANCEL | MB_ICONQUESTION)) == IDOK else { return false }
        let progress = ProgressWindow(title: "Bromure: building the browser image")
        var o = BrowserImageBake.Options(outputDir: dir, installerImageDir: installer, vmSetupDir: setup,
                                         imageVersion: LinuxImageVersion.current)
        o.diskGiB = 12
        do {
            try await BrowserImageBake.bake(o, progress: { progress.set($0) }, output: { _ in })
            progress.close()
            return imageReady(dir)
        } catch {
            progress.close()
            message("The browser image couldn't be built:\n\n\(error)")
            return false
        }
    }
}

/// A small window with a line of progress, on its own thread.
final class ProgressWindow: @unchecked Sendable {
    private var hwnd: HWND?
    private var label: HWND?
    private let ready = DispatchSemaphore(value: 0)

    init(title: String) {
        let t = Thread { [self] in run(title) }
        t.start()
        ready.wait()
    }

    func set(_ text: String) {
        guard let label else { return }
        var w = Array(text.utf16) + [0]
        SendMessageW(label, UINT(WM_SETTEXT), 0, LPARAM(Int(bitPattern: UnsafeRawPointer(&w))))
    }

    func close() {
        if let hwnd { PostMessageW(hwnd, UINT(WM_CLOSE), 0, 0) }
    }

    private func run(_ title: String) {
        let cls = Array("BromureProgress".utf16) + [0]
        var wc = WNDCLASSEXW()
        wc.cbSize = UINT(MemoryLayout<WNDCLASSEXW>.size)
        wc.hInstance = GetModuleHandleW(nil)
        wc.hbrBackground = GetSysColorBrush(COLOR_WINDOW)
        wc.hCursor = LoadCursorW(nil, UnsafePointer<WCHAR>(bitPattern: 32514))  // IDC_WAIT
        wc.lpfnWndProc = { h, msg, wp, lp in
            if msg == UINT(WM_CLOSE) { DestroyWindow(h); return 0 }
            if msg == UINT(WM_DESTROY) { PostQuitMessage(0); return 0 }
            return DefWindowProcW(h, msg, wp, lp)
        }
        cls.withUnsafeBufferPointer { wc.lpszClassName = $0.baseAddress; _ = RegisterClassExW(&wc) }
        let dpi = GetDpiForSystem()
        func px(_ v: Int32) -> Int32 { v * Int32(dpi) / 96 }
        let t = Array(title.utf16) + [0]
        let w = px(460), h = px(130)
        let x = (GetSystemMetrics(SM_CXSCREEN) - w) / 2, y = (GetSystemMetrics(SM_CYSCREEN) - h) / 3
        hwnd = CreateWindowExW(0, cls, t, DWORD(WS_OVERLAPPED) | DWORD(WS_CAPTION), x, y, w, h, nil, nil, GetModuleHandleW(nil), nil)
        var ncm = NONCLIENTMETRICSW()
        ncm.cbSize = UINT(MemoryLayout<NONCLIENTMETRICSW>.size)
        _ = SystemParametersInfoForDpi(UINT(SPI_GETNONCLIENTMETRICS), ncm.cbSize, &ncm, 0, dpi)
        let font = CreateFontIndirectW(&ncm.lfMessageFont)
        let st = Array("STATIC".utf16) + [0], start = Array("Starting...".utf16) + [0]
        label = CreateWindowExW(0, st, start, DWORD(WS_CHILD | WS_VISIBLE) | DWORD(SS_LEFT), px(16), px(24), px(420), px(40),
                                hwnd, nil, GetModuleHandleW(nil), nil)
        SendMessageW(label, UINT(WM_SETFONT), WPARAM(UInt(bitPattern: Int(bitPattern: UnsafeRawPointer(font)))), 1)
        ShowWindow(hwnd, SW_SHOW)
        ready.signal()
        var msg = MSG()
        while GetMessageW(&msg, nil, 0, 0) {
            TranslateMessage(&msg)
            DispatchMessageW(&msg)
        }
        if let font { DeleteObject(font) }
    }
}
