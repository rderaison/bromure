import ACWindows
import Foundation
import SandboxEngine
import WinSDK

/// What the app does before its first window: the browser image's setup
/// (ui/setup.html, macOS's MainView: the welcome, the download with its
/// stages, what went wrong), or an error worth a message (a GUI program has
/// no console to print it to).
enum FirstRun {
    static func message(_ text: String, title: String = "Bromure Web", icon: Int32 = MB_ICONERROR) {
        let t = Array(title.utf16) + [0], m = Array(text.utf16) + [0]
        MessageBoxW(nil, m, t, UINT(MB_OK) | UINT(icon))
    }

    static func imageReady(_ dir: String) -> Bool {
        ["base.vhdx", "vmlinuz", "initrd.img"].allSatisfy { FileManager.default.fileExists(atPath: dir + "/" + $0) }
    }

    /// What the image's setup has done: there's an image, and it's personalized.
    static func state(_ dir: String) -> [Bool] { [imageReady(dir), ImagePersonalize.done(dir)] }

    /// The app again, in a new process, with the same arguments: true once it's
    /// started. Once only (BROMURE_AFTER_SETUP), whatever the image looks like then.
    static func restart() -> Bool {
        var env = ProcessInfo.processInfo.environment
        guard env["BROMURE_AFTER_SETUP"] == nil else { return false }
        env["BROMURE_AFTER_SETUP"] = "1"
        var buf = [WCHAR](repeating: 0, count: 4096)
        let n = GetModuleFileNameW(nil, &buf, DWORD(buf.count))
        guard n > 0 else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: String(decoding: buf[0..<Int(n)], as: UTF16.self))
        p.arguments = Array(CommandLine.arguments.dropFirst())
        p.environment = env
        do { try p.run() } catch {
            FileHandle.standardError.write(Data("setup: couldn't start again (\(error)); carrying on\n".utf8))
            return false
        }
        return true
    }

    /// True when there's an image to run (there was, or setup just got it).
    /// A published image without its personalization (Chrome, WARP) gets that first.
    static func ensureImage(_ dir: String) async -> Bool {
        if imageReady(dir) {
            if ImagePersonalize.done(dir) { return true }
            // Built by hand: left as it is. In use by a running Bromure: not now.
            if !FileManager.default.fileExists(atPath: dir + "/image-uuid") || AppInstance.running() != nil { return true }
        }
        // Opened again while it's setting up: the first one carries on.
        let name = Array("Local\\BromureBrowserSetup".utf16) + [0]
        let mutex = CreateMutexW(nil, true, name)
        if GetLastError() == DWORD(ERROR_ALREADY_EXISTS) {
            if let mutex { CloseHandle(mutex) }
            return false
        }
        defer { if let mutex { CloseHandle(mutex) } }
        return await Setup(dir).run()
    }

    /// The window on its own, at a made-up point (screenshots, tests).
    static func preview(_ what: String) async {
        // "live": the real setup, of this account's image directory, and no
        // browser window after it.
        if what == "live" {
            print(await Setup(BrowserPaths.imageDir).run() ? "ready" : "closed")
            return
        }
        _ = await Setup("", preview: what).run()
    }

    private final class Setup: @unchecked Sendable {
        let dir: String
        let preview: String?
        private let window = WebWindow(.init(title: "Bromure Web", page: "setup.html", width: 720, height: 460,
                                             resizable: false, captionless: true))
        private let lock = NSLock()
        private var finished = false
        private var working = false
        private var fraction = 0.0

        init(_ dir: String, preview: String? = nil) {
            self.dir = dir
            self.preview = preview
        }

        func run() async -> Bool {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                let finish: @Sendable (Bool) -> Void = { [self] ok in
                    let first = lock.withLock { () -> Bool in defer { finished = true }; return !finished }
                    if first { done.resume(returning: ok) }
                }
                window.onClose = { finish(false) }
                window.onMessage = { [self] w, m in
                    switch m["type"] as? String {
                    case "start": begin(finish)
                    case "skip":  // without Chrome and WARP, this time
                        finish(FirstRun.imageReady(dir))
                        w.close()
                    case "quit":
                        finish(false)
                        w.close()
                    case "minimize":
                        if let h = w.hwnd { ShowWindow(h, SW_MINIMIZE) }
                    default: break
                    }
                }
                switch preview {
                case "progress": send(0.21, stage: "download", "Downloading the browser image…", "312 MB of 894 MB")
                case "personalize": send(0.92, stage: "personalize", "Installing Google Chrome and Cloudflare WARP…", "")
                case "error": window.send(["type": "failed", "stage": "download", "canSkip": false,
                                           "message": "The Internet connection appears to be offline."])
                case "skip": window.send(["type": "failed", "stage": "personalize", "canSkip": true,
                                          "message": "Cloudflare WARP couldn't be downloaded."])
                case nil where FirstRun.imageReady(dir): begin(finish)
                default: window.send(["type": "welcome"])
                }
                window.show()
            }
        }

        private func send(_ f: Double?, stage: String, _ status: String, _ detail: String) {
            var m: [String: Any] = ["type": "progress", "stage": stage, "status": status, "detail": detail]
            if let f { m["fraction"] = f }
            window.send(m)
        }

        /// Forward only: a step's own percentage never moves the bar back.
        private func advance(_ f: Double, stage: String, _ status: String, _ detail: String = "") {
            let at = lock.withLock { () -> Double in fraction = max(fraction, min(1, f)); return fraction }
            send(at, stage: stage, status, detail)
        }

        private func begin(_ finish: @escaping @Sendable (Bool) -> Void) {
            guard preview == nil else { return }
            let go = lock.withLock { () -> Bool in
                if working || finished { return false }
                working = true
                fraction = 0
                return true
            }
            guard go else { return }
            Task { [self] in
                var stage = "download"
                do {
                    let had = FirstRun.imageReady(dir)
                    if !had {
                        send(nil, stage: stage, "Looking for the browser image…", "")
                        guard let img = await ImageDownload.available() else {
                            throw ValidationErrorText("The browser image couldn't be reached.")
                        }
                        let total = img.disk.compressedBytes
                        try await ImageDownload.download(img, to: dir) { [self] line in
                            let p = Self.place(line)
                            let detail = p.part > 0 ? "\(Self.size(Int64(Double(total) * p.part))) of \(Self.size(total))" : ""
                            advance(p.fraction, stage: p.stage, p.status, detail)
                        }
                    }
                    stage = "personalize"
                    if !ImagePersonalize.done(dir) {
                        let from = had ? 0.0 : 0.8
                        try await ImagePersonalize.run(dir) { [self] f, status in
                            advance(from + (1 - from) * f, stage: "personalize", status)
                        }
                    }
                    stage = "launch"
                    advance(1, stage: stage, "Starting Bromure Web…")
                    finish(true)
                    window.close()
                } catch {
                    lock.withLock { working = false }
                    FileHandle.standardError.write(Data("setup (\(stage)): \(error)\n".utf8))
                    window.send(["type": "failed", "stage": stage, "message": "\(error)",
                                 "canSkip": FirstRun.imageReady(dir)])
                }
            }
        }

        private static func size(_ n: Int64) -> String {
            n >= 1_000_000_000 ? String(format: "%.2f GB", Double(n) / 1e9) : "\(n / 1_000_000) MB"
        }

        /// Where a line of ImageFetch's progress is, in the whole setup
        /// (`part`: how much of the download is there).
        static func place(_ line: String) -> (stage: String, fraction: Double, status: String, part: Double) {
            var pct = 0.0
            if line.hasSuffix("%"), let n = line.split(whereSeparator: { !$0.isNumber }).last.flatMap({ Double($0) }) {
                pct = min(1, n / 100)
            }
            if line.contains("vmlinuz") || line.contains("initrd") { return ("install", 0.78, "Finishing the browser image…", 0) }
            if line.hasPrefix("Downloading") { return ("download", 0.6 * pct, "Downloading the browser image…", pct) }
            if line.hasPrefix("Verifying") { return ("install", 0.6, "Checking the download…", 0) }
            if line.hasPrefix("Expanding") { return ("install", 0.62 + 0.15 * pct, "Unpacking the browser image…", 0) }
            return ("install", 0.8, "Finishing the browser image…", 0)
        }
    }
}
