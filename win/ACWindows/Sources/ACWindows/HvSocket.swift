import CWinPlatform
import Foundation
import Glibc
import WinSDK

/// Hyper-V sockets (AF_HYPERV), the host side of the guest's AF_VSOCK.
///
/// A guest's vsock port P is the HvSocket service id
/// `P-facb-11e6-bd58-64006a7986d3`; a VM is addressed by its compute
/// system's RuntimeId. The VM document allows the host's binds and
/// connects (`HvSocketConfig`'s default security descriptors), so no
/// registry entry is needed.
// @port-skip linux-only: windows-only: HvSocket (Linux: AF_VSOCK / Firecracker's hybrid vsock)
public enum HvSocket {
    /// The service id for vsock port `port`.
    // @port-skip linux-only: windows-only: HvSocket addressing
    public static func serviceID(port: UInt32) -> GUID {
        var g = GUID()
        _ = bromure_guid_parse(String(format: "%08x-facb-11e6-bd58-64006a7986d3", port), &g)
        return g
    }

    // @port-skip linux-only: windows-only: HvSocket addressing
    public static func guid(_ text: String) -> GUID? {
        var g = GUID()
        return bromure_guid_parse(text, &g) == 0 ? g : nil
    }

    // @port-skip linux-only: windows-only: HvSocket addressing
    static func address(vm: GUID, port: UInt32) -> BROMURE_SOCKADDR_HV {
        BROMURE_SOCKADDR_HV(Family: ADDRESS_FAMILY(BROMURE_AF_HYPERV), Reserved: 0, VmId: vm, ServiceId: serviceID(port: port))
    }

    /// A connected stream to the guest's vsock `port`, as a descriptor of
    /// the POSIX layer (read/write/close/poll work on it). -errno on failure.
    /// HvSocket's connect waits for the guest to accept (up to its own
    /// timeout); `timeoutMs` bounds it.
    // @port-skip linux-only: windows-only: host -> guest HvSocket dial (Linux: acl_hybrid_vsock_connect)
    public static func connect(vm: String, port: UInt32, timeoutMs: Int32 = 3000) -> Int32 {
        guard let vmID = guid(vm) else { return -EINVAL }
        ensureWinsock()
        let s = WSASocketW(BROMURE_AF_HYPERV, WinSDK.SOCK_STREAM, BROMURE_HV_PROTOCOL_RAW, nil, 0,
                           DWORD(WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT))
        guard s != INVALID_SOCKET else { return -errnoOf(WSAGetLastError()) }
        // HV_CONNECT_TIMEOUT (ms) is HvSocket's own connect deadline.
        var t = DWORD(max(1, timeoutMs))
        _ = withUnsafeBytes(of: &t) {
            WinSDK.setsockopt(s, Int32(BROMURE_HV_PROTOCOL_RAW) /* HV_PROTOCOL_RAW level */, 1 /* HVSOCKET_CONNECT_TIMEOUT */,
                              $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(MemoryLayout<DWORD>.size))
        }
        var addr = address(vm: vmID, port: port)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: WinSDK.sockaddr.self, capacity: 1) {
                WinSDK.connect(s, $0, Int32(MemoryLayout<BROMURE_SOCKADDR_HV>.size))
            }
        }
        guard rc == 0 else {
            let e = WSAGetLastError()
            closesocket(s)
            return -errnoOf(e)
        }
        return adoptSocket(s, family: BROMURE_AF_HYPERV, type: 1)
    }

    /// Winsock's error as the errno Linux would give for the same failure.
    // @port-skip linux-only: windows-only: HvSocket errors
    static func errnoOf(_ w: Int32) -> Int32 {
        switch w {
        case WSAECONNREFUSED: return ECONNREFUSED
        case WSAETIMEDOUT: return ETIMEDOUT
        case WSAENETUNREACH, WSAEHOSTUNREACH: return EHOSTUNREACH
        case WSAEACCES: return EACCES
        case WSAEADDRINUSE: return EADDRINUSE
        case WSAEAFNOSUPPORT: return EAFNOSUPPORT
        default: return EIO
        }
    }

    /// A listening HvSocket for guest connections to host port `port`
    /// from VM `vm`.
    // @port-skip linux-only: windows-only: HvSocket listen
    static func listen(vm: String, port: UInt32) throws -> SOCKET {
        guard let vmID = guid(vm) else { throw MachineError.io("HvSocket listen \(vm):\(port)", EINVAL) }
        ensureWinsock()
        let s = WSASocketW(BROMURE_AF_HYPERV, WinSDK.SOCK_STREAM, BROMURE_HV_PROTOCOL_RAW, nil, 0,
                           DWORD(WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT))
        guard s != INVALID_SOCKET else { throw MachineError.io("HvSocket socket", errnoOf(WSAGetLastError())) }
        var addr = address(vm: vmID, port: port)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: WinSDK.sockaddr.self, capacity: 1) {
                WinSDK.bind(s, $0, Int32(MemoryLayout<BROMURE_SOCKADDR_HV>.size))
            }
        }
        guard rc == 0, WinSDK.listen(s, 128) == 0 else {
            let e = WSAGetLastError()
            closesocket(s)
            throw MachineError.io("HvSocket listen \(vm):\(port)", errnoOf(e))
        }
        return s
    }
}

/// Relays a VM's guest-initiated HvSocket connections on one port into a
/// Unix socket: what Firecracker's hybrid vsock does (a guest connect to
/// host port P becomes a connect to `<uds>_P`), so everything that listens
/// on those Unix sockets is shared with Linux unchanged.
///
/// One thread accepts; each connection is pumped by two threads (one per
/// direction) until either side closes, then both are shut.
// @port-skip linux-only: windows-only: the hybrid-vsock contract over HvSocket (Linux: Firecracker does this)
public final class HvSocketRelay: @unchecked Sendable {
    public let vm: String
    public let port: UInt32
    public let target: String
    private let listener: SOCKET
    private let lock = NSLock()
    private var closed = false
    private var accepted = 0

    /// Listens for VM `vm`'s connections to host port `port`, relaying each
    /// to the Unix socket `target`.
    // @port-skip linux-only: windows-only: HvSocket relay
    public init(vm: String, port: UInt32, target: String) throws {
        listener = try HvSocket.listen(vm: vm, port: port)
        self.vm = vm
        self.port = port
        self.target = target
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "hvsock-relay-\(port)"
        t.start()
    }

    // @port-skip linux-only: windows-only: HvSocket relay
    private func acceptLoop() {
        while true {
            let c = WinSDK.accept(listener, nil, nil)
            if c == INVALID_SOCKET {
                lock.lock(); let done = closed; lock.unlock()
                if done { return }
                Sleep(10)
                continue
            }
            let target = self.target
            lock.lock(); let first = accepted == 0; accepted += 1; lock.unlock()
            if first, ProcessInfo.processInfo.environment["BROMURE_HCS_DEBUG"] == "1" {
                FileHandle.standardError.write(Data("[hcs] \(vm): first guest connection to port \(port)\n".utf8))
            }
            Thread.detachNewThread { HvSocketRelay.pump(guest: c, to: target) }
        }
    }

    /// Connects `target` and copies both ways until one side ends.
    // @port-skip linux-only: windows-only: HvSocket relay
    static func pump(guest: SOCKET, to target: String) {
        let host = Glibc.socket(Glibc.AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        guard host >= 0 else { closesocket(guest); return }
        var addr = Glibc.sockaddr_un()
        addr.sun_family = ADDRESS_FAMILY(Glibc.AF_UNIX)
        let bytes = Array(target.utf8)
        guard bytes.count < Int(BROMURE_UNIX_PATH_MAX) else { closesocket(guest); _ = Glibc.close(host); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { b in
            b.copyBytes(from: bytes)
            b[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: Glibc.sockaddr.self, capacity: 1) {
                Glibc.connect(host, $0, Glibc.socklen_t(MemoryLayout<Glibc.sockaddr_un>.size)) == 0
            }
        }
        guard ok else { closesocket(guest); _ = Glibc.close(host); return }
        let hostSocket = socketHandle(host)
        let done = DispatchGroup()
        for (from, to) in [(guest, hostSocket), (hostSocket, guest)] {
            done.enter()
            Thread.detachNewThread {
                copy(from: from, to: to)
                done.leave()
            }
        }
        done.wait()
        closesocket(guest)
        _ = Glibc.close(host)
    }

    /// Copies `from` → `to` until end of stream or an error, then shuts
    /// `to`'s sending side (a half close, as a stream peer sees it).
    // @port-skip linux-only: windows-only: HvSocket relay
    static func copy(from: SOCKET, to: SOCKET) {
        var buf = [CChar](repeating: 0, count: 64 * 1024)
        while true {
            let n = WinSDK.recv(from, &buf, Int32(buf.count), 0)
            if n <= 0 { break }
            var off = 0
            while off < Int(n) {
                let w = buf.withUnsafeBufferPointer { WinSDK.send(to, $0.baseAddress! + off, Int32(Int(n) - off), 0) }
                if w <= 0 {
                    WinSDK.shutdown(from, SD_BOTH)
                    return
                }
                off += Int(w)
            }
        }
        WinSDK.shutdown(to, SD_SEND)
    }

    // @port-skip linux-only: windows-only: HvSocket relay
    public func close() {
        lock.lock()
        let first = !closed
        closed = true
        lock.unlock()
        if first { closesocket(listener) }
    }

    deinit { close() }
}

/// The VM's NIC, Hyper-V having no virtio-net here: the guest's bridge
/// (HyperVBootAdapter's bromure-hv-net, a TAP with the VM's MAC) streams
/// its frames over a Hyper-V socket to host port `port`, each a 4-byte
/// big-endian length then the frame (passt's framing). This copies them to
/// and from the VM's end of the daemon's switch port, a datagram socket
/// (one frame each), as Firecracker does with the same socket on Linux.
/// One guest connection at a time: a new one (the bridge restarted)
/// replaces the old. Frames from the switch with no guest attached are
/// dropped, as with a NIC whose link is down.
// @port-skip linux-only: windows-only: the guest NIC over HvSocket (Linux: Firecracker's virtio-net on the socket)
public final class HvNetBridge: @unchecked Sendable {
    private let listener: SOCKET
    private let datagram: Int32
    private let lock = NSLock()
    private var guest: SOCKET = INVALID_SOCKET
    private var closed = false

    // @port-skip linux-only: windows-only: see HvNetBridge
    public init(vm: String, port: UInt32, datagram: Int32) throws {
        listener = try HvSocket.listen(vm: vm, port: port)
        self.datagram = datagram
        let a = Thread { [weak self] in self?.acceptLoop() }
        a.name = "hvnet-accept"
        a.start()
        let d = Thread { [weak self] in self?.switchToGuest() }
        d.name = "hvnet-down"
        d.start()
    }

    // @port-skip linux-only: windows-only: see HvNetBridge
    private func acceptLoop() {
        while true {
            let c = WinSDK.accept(listener, nil, nil)
            if c == INVALID_SOCKET {
                lock.lock(); let done = closed; lock.unlock()
                if done { return }
                Sleep(10)
                continue
            }
            lock.lock()
            let old = guest
            guest = c
            lock.unlock()
            if old != INVALID_SOCKET { closesocket(old) }
            Thread.detachNewThread { [weak self] in self?.guestToSwitch(c) }
        }
    }

    /// Frames from the guest's stream, each sent as one datagram.
    // @port-skip linux-only: windows-only: see HvNetBridge
    private func guestToSwitch(_ c: SOCKET) {
        var frame = [UInt8](repeating: 0, count: 65_600)
        var header = [UInt8](repeating: 0, count: 4)
        while Self.readFull(c, &header, 4) {
            let n = Int(header[0]) << 24 | Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
            guard n > 0, n <= frame.count, Self.readFull(c, &frame, n) else { break }
            _ = frame.withUnsafeBytes { Glibc.send(datagram, $0.baseAddress, n, 0) }
        }
        lock.lock()
        if guest == c { guest = INVALID_SOCKET }
        lock.unlock()
        closesocket(c)
    }

    /// Datagrams from the switch, each written to the guest framed.
    // @port-skip linux-only: windows-only: see HvNetBridge
    private func switchToGuest() {
        var buf = [UInt8](repeating: 0, count: 4 + 65_600)
        while true {
            let n = buf.withUnsafeMutableBytes { Glibc.recv(datagram, $0.baseAddress! + 4, $0.count - 4, 0) }
            if n <= 0 {
                lock.lock(); let done = closed; lock.unlock()
                if done { return }
                if n < 0 && errno != EAGAIN && errno != EINTR { Sleep(10) }
                continue
            }
            buf[0] = UInt8(n >> 24 & 0xFF); buf[1] = UInt8(n >> 16 & 0xFF); buf[2] = UInt8(n >> 8 & 0xFF); buf[3] = UInt8(n & 0xFF)
            lock.lock(); let c = guest; lock.unlock()
            guard c != INVALID_SOCKET else { continue }
            if !Self.writeFull(c, buf, 4 + n) {
                lock.lock()
                if guest == c { guest = INVALID_SOCKET }
                lock.unlock()
                closesocket(c)
            }
        }
    }

    // @port-skip linux-only: windows-only: see HvNetBridge
    static func readFull(_ s: SOCKET, _ buf: inout [UInt8], _ n: Int) -> Bool {
        var got = 0
        while got < n {
            let r = buf.withUnsafeMutableBufferPointer { WinSDK.recv(s, UnsafeMutableRawPointer($0.baseAddress! + got).assumingMemoryBound(to: CChar.self), Int32(n - got), 0) }
            if r <= 0 { return false }
            got += Int(r)
        }
        return true
    }

    // @port-skip linux-only: windows-only: see HvNetBridge
    static func writeFull(_ s: SOCKET, _ buf: [UInt8], _ n: Int) -> Bool {
        var off = 0
        while off < n {
            let w = buf.withUnsafeBufferPointer { WinSDK.send(s, UnsafeRawPointer($0.baseAddress! + off).assumingMemoryBound(to: CChar.self), Int32(n - off), 0) }
            if w <= 0 { return false }
            off += Int(w)
        }
        return true
    }

    // @port-skip linux-only: windows-only: see HvNetBridge
    public func close() {
        lock.lock()
        let first = !closed
        closed = true
        let c = guest
        guest = INVALID_SOCKET
        lock.unlock()
        guard first else { return }
        closesocket(listener)
        if c != INVALID_SOCKET { closesocket(c) }
        _ = Glibc.close(datagram)
    }

    deinit { close() }
}
