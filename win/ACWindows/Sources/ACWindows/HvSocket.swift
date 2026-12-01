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
