import ACWindows
import CFaceSwap
import CVirtioGPU
import Foundation
import Glibc
import SandboxEngine

/// macOS's WebcamBridge (port 5400): the guest's webcam-agent dials the host
/// when Chrome opens its camera; the host captures (Media Foundation) only
/// while it's connected and sends a 12-byte header (width, height, fps:
/// u32 LE), then each frame as size (u32 LE) + YUYV. The size is fixed for
/// the session: it's in the guest's config (WEBCAM_WIDTH/HEIGHT).
final class Webcam: @unchecked Sendable {
    let width: UInt32, height: UInt32
    private let log: (String) -> Void
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var guestFD: Int32 = -1
    /// Whether the guest is using the camera (a tab shows it).
    var onStreaming: ((Bool) -> Void)?

    /// macOS's effects (name, title, city and time, logo), drawn over the frames.
    let effects: WebcamEffects
    /// The face swap's engine, once made (it lives as long as this).
    private var faceSwap: OpaquePointer?

    deinit { if let faceSwap { bromure_faceswap_destroy(faceSwap) } }

    /// The camera to open (bromure_cam_list's symbolic link); nil: the first.
    private var deviceID: String?
    func setDevice(_ id: String?) { lock.withLock { deviceID = (id?.isEmpty ?? true) ? nil : id } }

    init(width: UInt32 = 1280, height: UInt32 = 720, effects: WebcamEffects = WebcamEffects(), log: @escaping (String) -> Void) {
        self.width = width
        self.height = height
        self.effects = effects
        self.log = log
    }

    /// macOS's quality levels as the session's size.
    static func size(_ q: WebcamQuality) -> (width: Int, height: Int) {
        switch q {
        case .low: return (640, 480)
        case .medium: return (1280, 720)
        case .high: return (1920, 1080)
        }
    }

    static var available: Bool { bromure_cam_available() != 0 }

    func start(runDir: String) throws {
        let fd = try GuestPortListener.listen(path: runDir + "/v.sock_5400")
        listenFD = fd
        let t = Thread { [self] in
            while true {
                let c = Glibc.accept(fd, nil, nil)
                if c < 0 { return }
                stream(c)
                Glibc.close(c)
            }
        }
        t.name = "webcam"
        t.start()
    }

    func stop() {
        if listenFD >= 0 { Glibc.close(listenFD); listenFD = -1 }
        lock.withLock { if guestFD >= 0 { Glibc.shutdown(guestFD, Int32(SHUT_RDWR)) } }
    }

    private func write(_ fd: Int32, _ p: UnsafeRawPointer, _ n: Int) -> Bool {
        var off = 0
        while off < n {
            let w = Glibc.write(fd, p + off, n - off)
            if w <= 0 { return false }
            off += w
        }
        return true
    }

    /// One guest connection: capture until it goes.
    private func stream(_ fd: Int32) {
        var header = [width.littleEndian, height.littleEndian, UInt32(30).littleEndian]
        guard header.withUnsafeBytes({ write(fd, $0.baseAddress!, 12) }) else { return }
        lock.withLock { guestFD = fd }
        defer { lock.withLock { guestFD = -1 } }
        let done = DispatchSemaphore(value: 0)
        final class Ctx { let cam: Webcam; let fd: Int32; let done: DispatchSemaphore; var failed = false
            init(_ c: Webcam, _ f: Int32, _ d: DispatchSemaphore) { cam = c; fd = f; done = d } }
        let ctx = Ctx(self, fd, done)
        let me = Unmanaged.passRetained(ctx)
        defer { me.release() }
        // The profile's camera (its symbolic link), else the first one.
        let device = lock.withLock { deviceID }
        let wdev: [UInt16]? = device.map { Array($0.utf16) + [0] }
        guard let cam = (wdev ?? [0]).withUnsafeBufferPointer({ dp in bromure_cam_start(width, height, wdev == nil ? nil : dp.baseAddress, { p, data, size in
            let c = Unmanaged<Ctx>.fromOpaque(p!).takeUnretainedValue()
            guard !c.failed, let data else { return }
            var n = size.littleEndian
            if !withUnsafeBytes(of: &n, { c.cam.write(c.fd, $0.baseAddress!, 4) }) || !c.cam.write(c.fd, data, Int(size)) {
                c.failed = true
                c.done.signal()
            }
        }, me.toOpaque()) }) else {
            log("webcam: no camera could be opened")
            return
        }
        log("webcam: streaming \(width)x\(height) to the guest")
        onStreaming?(true)
        // Until the guest disconnects (it closes when Chrome lets go): a
        // read returns 0, or a write fails.
        let watcher = Thread {
            var b: UInt8 = 0
            while Glibc.read(fd, &b, 1) > 0 {}
            done.signal()
        }
        watcher.start()
        // Face swap (macOS's): the engine once (its models take seconds to load).
        if effects.faceSwapEnabled, let image = effects.faceSwapImageData {
            if faceSwap == nil, FaceSwapModels.ready {
                var err = [CChar](repeating: 0, count: 512)
                let dir = Array(FaceSwapModels.directory.replacingOccurrences(of: "/", with: "\\").utf16) + [0]
                faceSwap = image.withUnsafeBytes { p in
                    bromure_faceswap_create(dir, p.baseAddress?.assumingMemoryBound(to: UInt8.self), p.count, &err, Int32(err.count))
                }
                log(faceSwap != nil ? "webcam: face swap ready" : "webcam: no face swap: " + String(cString: err))
            }
            if let faceSwap { bromure_cam_set_filter(cam, bromure_faceswap_filter, UnsafeMutableRawPointer(faceSwap)) }
        }
        // The effects' overlay, redrawn every 30 s (the clock).
        func overlay() {
            let o = CameraOverlay.render(effects, width: Int(width & ~1), height: Int(height))
            o?.withUnsafeBufferPointer { bromure_cam_set_overlay(cam, $0.baseAddress, width & ~1, height) }
        }
        overlay()
        while done.wait(timeout: .now() + 30) == .timedOut { overlay() }
        bromure_cam_stop(cam)
        onStreaming?(false)
        log("webcam: the guest stopped")
    }
}
