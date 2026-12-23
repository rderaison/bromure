import ArgumentParser
import Foundation
import SandboxEngine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Fat-client network forwarding (Phase 4)

/// Userspace TCP forwarders that let a local process (and the local browser VM)
/// reach the REMOTE workspace subnet (192.168.x.y) over SSH. Each accepted
/// connection opens a `bromure-fatclient/1 forward <ip> <port>` channel to the
/// remote (which dials the guest and splices), so bytes flow end-to-end.
///
/// Two shapes:
///  - `serveForward`: a fixed local port → one remote `ip:port` (ssh -L style).
///  - `serveSocks`: a SOCKS5 server → any remote guest the client asks for,
///    with the LITERAL destination address resolved on the remote side. The
///    local browser VM points at this (via PAC, only for the remote subnet) so
///    navigating to `http://192.168.64.5:3000` reaches the remote guest.
// The core FatForward socket helpers now live in FatForward.swift (shared).
// These RemoteHost-driven SOCKS/forward methods dial the remote over the
// mac-only ssh forward (RemoteTransport.forwardDial), so they stay here.
#if os(macOS)
extension FatForward {
    /// SOCKS5 accept loop over an ALREADY-bound listener `lfd`. `allow` gates
    /// each connection by source IP (nil = accept all). Returns when `lfd` is
    /// closed (that's the stop signal — `accept` then fails). Unlike `serveSocks`
    /// this never binds, so the owner controls the fd's lifetime.
    static func acceptSocks(lfd: Int32, host: RemoteHost, allow: ((String) -> Bool)? = nil) {
        var peer = sockaddr_in()
        // nil: lfd closed → stop. Transient failures are ridden out.
        while let cfd = acceptConnection(lfd, peer: &peer, label: "socks") {
            if let allow, !allow(peerIPv4(peer)) {
                // Always in the log: a browser VM turned away here shows up in
                // the page as ERR_PROXY_CONNECTION_FAILED with no other trace.
                NSLog("[bromure-ac] socks: refused %@ (not a fat-client browser VM)", peerIPv4(peer))
                Darwin.close(cfd); continue
            }
            Thread.detachNewThread { handleSocks(cfd, host: host) }
        }
    }

    /// Fixed local port → remote `ip:port`. Blocks, accepting forever.
    static func serveForward(host: RemoteHost, localPort: Int, ip: String, port: Int, bindAll: Bool) {
        let lfd = listen(port: localPort, bindAll: bindAll)
        guard lfd >= 0 else {
            FileHandle.standardError.write(Data("forward: couldn't bind :\(localPort)\n".utf8)); return
        }
        FileHandle.standardError.write(Data("forward: 127.0.0.1:\(localPort) → \(ip):\(port) via \(host.connectLabel)\n".utf8))
        while let cfd = acceptConnection(lfd, label: "forward") {
            Thread.detachNewThread {
                guard let rfd = RemoteTransport.forwardDial(host: host, ip: ip, port: port) else {
                    Darwin.close(cfd); return
                }
                splice(cfd, rfd)
            }
        }
    }

    /// Minimal SOCKS5 server (no auth) → tunnels each CONNECT to the requested
    /// remote guest over `bromure forward`. Supports IPv4 + domain address
    /// types; the destination is resolved on the REMOTE side, so literal
    /// `192.168.x.y` addresses just work. Blocks, accepting forever.
    static func serveSocks(host: RemoteHost, localPort: Int, bindAll: Bool) {
        let lfd = listen(port: localPort, bindAll: bindAll)
        guard lfd >= 0 else {
            FileHandle.standardError.write(Data("socks: couldn't bind :\(localPort)\n".utf8)); return
        }
        FileHandle.standardError.write(Data("socks5: 127.0.0.1:\(localPort) → \(host.connectLabel) (remote subnet)\n".utf8))
        while let cfd = acceptConnection(lfd, label: "socks") {
            Thread.detachNewThread { handleSocks(cfd, host: host) }
        }
    }

    private static func handleSocks(_ cfd: Int32, host: RemoteHost) {
        handleSocks(cfd) { RemoteTransport.forwardDial(host: host, ip: $0, port: $1) }
    }

    /// One SOCKS5 connection; `connect` gives the stream to the address asked
    /// for, or nil to refuse it.
    static func handleSocks(_ cfd: Int32, connect: (_ host: String, _ port: Int) -> Int32?) {
        func readN(_ n: Int) -> [UInt8]? {
            var out = [UInt8](); out.reserveCapacity(n)
            var buf = [UInt8](repeating: 0, count: n)
            while out.count < n {
                let r = Darwin.read(cfd, &buf, n - out.count)
                if r <= 0 { return nil }
                out.append(contentsOf: buf[0..<r])
            }
            return out
        }
        func writeAll(_ bytes: [UInt8]) { var b = bytes; _ = Darwin.write(cfd, &b, b.count) }
        func fail() { Darwin.close(cfd) }
        // The handshake is a few bytes: a client that sends nothing gives up
        // here (cleared before the splice, where idle is normal).
        setReadTimeout(cfd, seconds: 15)

        // Greeting: VER=5, NMETHODS, METHODS…
        guard let head = readN(2), head[0] == 5 else { return fail() }
        let nMethods = Int(head[1])
        guard nMethods > 0, readN(nMethods) != nil else { return fail() }
        writeAll([5, 0])   // choose "no auth"

        // Request: VER, CMD, RSV, ATYP, DST.ADDR, DST.PORT
        guard let req = readN(4), req[0] == 5, req[1] == 1 /*CONNECT*/ else {
            writeAll([5, 7, 0, 1, 0, 0, 0, 0, 0, 0]); return fail()   // command not supported
        }
        let atyp = req[3]
        let dstHost: String
        switch atyp {
        case 1:   // IPv4
            guard let a = readN(4) else { return fail() }
            dstHost = "\(a[0]).\(a[1]).\(a[2]).\(a[3])"
        case 3:   // domain
            guard let l = readN(1), let d = readN(Int(l[0])) else { return fail() }
            dstHost = String(decoding: d, as: UTF8.self)
        case 4:   // IPv6
            guard let a = readN(16) else { return fail() }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, a, &text, socklen_t(text.count)) != nil else { return fail() }
            dstHost = String(cString: text)
        default:
            writeAll([5, 8, 0, 1, 0, 0, 0, 0, 0, 0]); return fail()   // address type not supported
        }
        guard let pb = readN(2) else { return fail() }
        let dstPort = (Int(pb[0]) << 8) | Int(pb[1])

        guard let rfd = connect(dstHost, dstPort) else {
            writeAll([5, 5, 0, 1, 0, 0, 0, 0, 0, 0]); return fail()   // connection refused
        }
        writeAll([5, 0, 0, 1, 0, 0, 0, 0, 0, 0])   // success (BND.ADDR/PORT ignored)
        setReadTimeout(cfd, seconds: 0)
        splice(cfd, rfd)
    }
}
#endif

// MARK: - Per-host SOCKS forwarder (auto-started with a remote connection)

/// A SOCKS5 forwarder bound to a loopback ephemeral port, tunneling each CONNECT
/// to a guest on the connected remote's subnet (over `bromure forward`). One is
/// started per connected `RemoteHostController`; the browser pane's PAC points
/// at `port` for the remote subnet, and `curl --socks5 127.0.0.1:<port>` reaches
/// the same guests. Idle cost is one fd + one thread parked in `accept`.
final class RemoteSocksForwarder {
    let port: Int
    private let lfd: Int32
    private var stopped = false

    /// Binds an ephemeral port and starts accepting. Bound to 0.0.0.0 so the
    /// local browser VM can reach it at the vmnet gateway, but connections are
    /// accepted ONLY from loopback (curl on the host) and the pinned browser
    /// subnet (192.168.<browserSwitchOctet>.x) — never an open relay onto the
    /// LAN. Returns nil if the listener couldn't be bound.
    init?(host: RemoteHost) {
        let (fd, port) = FatForward.listenEphemeral(bindAll: true)
        guard fd >= 0 else { return nil }
        self.lfd = fd
        self.port = port
        let browserPrefix = "192.168.\(FatClient.browserSwitchOctet)."
        Thread.detachNewThread {
            FatForward.acceptSocks(lfd: fd, host: host) { ip in
                ip.hasPrefix("127.") || ip.hasPrefix(browserPrefix)
                    || FatClient.BrowserPeers.admits(ip)
            }
        }
    }

    /// Close the listener; the parked `accept` fails and its thread exits.
    /// In-flight tunnels finish on their own (each owns its own fds).
    func stop() {
        guard !stopped else { return }
        stopped = true
        // Wakes the parked accept with the listener still this fd (a bare
        // close could leave it to a retry on a number since reused).
        Darwin.shutdown(lfd, SHUT_RDWR)
        Darwin.close(lfd)
    }
}

// MARK: - CLI

/// `bromure-ac __forward <hostID> <localPort> <remoteIP> <remotePort>` — a
/// local port that tunnels to a remote guest (ssh -L style). Plumbing/testing.
struct FatClientForward: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__forward", abstract: "Fat-client TCP forward (plumbing).",
        shouldDisplay: false)
    @Argument var hostID: String
    @Argument var localPort: Int
    @Argument var remoteIP: String
    @Argument var remotePort: Int
    @Flag(name: .long, help: "Bind all interfaces (default loopback).") var bindAll = false
    func run() throws {
        guard let id = UUID(uuidString: hostID),
              let host = RemoteTransport.loadHosts().first(where: { $0.id == id }) else {
            throw ValidationError("unknown remote host: \(hostID)")
        }
        FatForward.serveForward(host: host, localPort: localPort, ip: remoteIP, port: remotePort, bindAll: bindAll)
    }
}

/// `bromure-ac __fatclient-proxy <host> --socket <path>` — a local Unix socket
/// whose every connection is a fresh `bromure-fatclient control` channel to
/// the remote's control socket, over the app's own fat-client SSH transport
/// (`RemoteTransport.client`, pooled connection, pinned host key, keychain
/// identity). A tool that speaks the control-socket HTTP API — the fat-client
/// E2E suite — points at this socket instead of the local control.sock and
/// drives the remote exactly as the mirror does. Plumbing/testing.
struct FatClientProxy: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__fatclient-proxy", abstract: "Fat-client control-socket proxy (plumbing).",
        shouldDisplay: false)
    @Argument(help: "Remote host id or name (from remote-client/hosts.json).") var host: String
    @Option(name: .long, help: "Unix socket path to listen on.") var socket: String

    func run() throws {
        guard let remote = RemoteTransport.loadHosts().first(where: {
            $0.id.uuidString.caseInsensitiveCompare(host) == .orderedSame
                || $0.name.caseInsensitiveCompare(host) == .orderedSame || $0.cloud?.env == host
        }) else { throw ValidationError("unknown remote host: \(host)") }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socket.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw ValidationError("socket path too long (max \(MemoryLayout.size(ofValue: addr.sun_path) - 1) bytes)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: pathBytes)
            buf[pathBytes.count] = 0
        }
        unlink(socket)
        let lfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard lfd >= 0 else { throw ValidationError("socket(): \(String(cString: strerror(errno)))") }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(lfd, 64) == 0 else {
            throw ValidationError("couldn't listen on \(socket): \(String(cString: strerror(errno)))")
        }
        chmod(socket, 0o600)   // owner-only, like the control socket it stands in for
        // One connection up front: a dead tunnel fails here, loudly, instead
        // of as a confusing first request.
        let probe = RemoteTransport.client(for: remote)
        guard ((try? probe.request("GET", "/health"))?.status ?? 0) == 200 else {
            throw ValidationError("remote \(remote.connectLabel) didn't answer /health over the tunnel")
        }
        FileHandle.standardError.write(Data("fatclient-proxy: \(socket) → \(remote.connectLabel) control\n".utf8))
        while let cfd = FatForward.acceptConnection(lfd, label: "fatclient-proxy") {
            Thread.detachNewThread {
                guard let rfd = RemoteTransport.client(for: remote).dial() else {
                    Darwin.close(cfd); return
                }
                FatForward.splice(cfd, rfd)
            }
        }
    }
}

/// `bromure-ac __dial <ip> <port>` — connect to a guest TCP endpoint and pump
/// stdin↔socket↔stdout. Runs as a SUBPROCESS of the server so it can actually
/// reach the guest: the app process that owns the vmnet interface cannot
/// TCP-connect to its own guests (EHOSTUNREACH), but a separate process can
/// (the same reason the app spawns `cloudflared` as a subprocess for guest
/// origins). The forward bridge splices the SSH channel to this helper.
struct FatClientDial: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__dial", abstract: "Dial a guest TCP endpoint (plumbing).",
        shouldDisplay: false)
    @Argument var ip: String
    @Argument var port: Int

    func run() throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { throw ExitCode(1) }
        // Retry the transient post-boot reachability window, with a FRESH socket
        // per attempt (a socket that failed connect can't be reused).
        var sock: Int32 = -1
        for attempt in 0..<8 {
            if attempt > 0 { usleep(400_000) }
            let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { continue }
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { sock = s; break }
            FatClientLog.log("__dial connect(\(ip):\(port)) attempt \(attempt) errno=\(errno) (\(String(cString: strerror(errno))))")
            Darwin.close(s)
            if errno != EHOSTUNREACH && errno != ETIMEDOUT && errno != ECONNREFUSED { break }
        }
        guard sock >= 0 else { FatClientLog.log("__dial: giving up on \(ip):\(port)"); throw ExitCode(1) }
        FatClientLog.log("__dial: connected to \(ip):\(port)")
        // Pump stdin(0) ↔ socket ↔ stdout(1), half-close aware: when stdin ends
        // we stop reading it (and SHUT_WR the socket) but KEEP draining the
        // socket → stdout until the guest closes. Otherwise a client that sends
        // its request then waits (HTTP/1.0) never sees the response.
        FatForward.proxy(inFD: 0, outFD: 1, sock: sock)
    }
}

/// `bromure-ac __tunnel-helper` — the privileged utun tunnel daemon, run as root
/// by launchd (registered via SMAppService). Serves setup/lookup/teardown over
/// an owner-only Unix socket for `FatClientTunnel`. Never runs unless root.
struct TunnelHelper: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__tunnel-helper", abstract: "Privileged utun tunnel daemon.",
        shouldDisplay: false)
    func run() throws { FatClientTunnelDaemon.run() }
}

/// `bromure-ac __fatclient-browsermcp <addr> <port> <user> <vm>` — dials the
/// browser-mcp relay channel and sends one `initialize`, to verify the server
/// dispatches the verb + invokes the resolver (plumbing/testing).
struct FatClientBrowserMCPProbe: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__fatclient-browsermcp", abstract: "Fat-client browser-mcp dial (plumbing).",
        shouldDisplay: false)
    @Argument var address: String
    @Argument var port: Int
    @Argument var user: String
    @Argument var vm: String
    func run() throws {
        let host = RemoteHost(name: address, address: address, port: port, user: user)
        guard let fd = RemoteTransport.browserMCPDial(host: host, vm: vm), fd >= 0 else {
            print("browser-mcp: dial failed"); return
        }
        defer { Darwin.close(fd) }
        let req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n"
        _ = req.withCString { Darwin.write(fd, $0, strlen($0)) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 {
            print("browser-mcp response: \(String(decoding: buf[0..<n], as: UTF8.self).prefix(300))")
        } else {
            print("browser-mcp: EOF (no response) — channel closed (expected when the "
                + "workspace has no running browser bridge)")
        }
    }
}

/// `bromure-ac __forward-socks <hostID> <localPort>` — a SOCKS5 proxy that
/// tunnels to any remote guest (used by the local browser VM's PAC). Plumbing.
struct FatClientSocks: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "__forward-socks", abstract: "Fat-client SOCKS5 proxy (plumbing).",
        shouldDisplay: false)
    @Argument var hostID: String
    @Argument var localPort: Int
    @Flag(name: .long, help: "Bind all interfaces (default loopback).") var bindAll = false
    func run() throws {
        guard let id = UUID(uuidString: hostID),
              let host = RemoteTransport.loadHosts().first(where: { $0.id == id }) else {
            throw ValidationError("unknown remote host: \(hostID)")
        }
        FatForward.serveSocks(host: host, localPort: localPort, bindAll: bindAll)
    }
}

extension FatClient {
    /// The fat-client browser VMs running now (by MAC): the SOCKS forwarder
    /// admits each by its current lease, whatever subnet the switch is on —
    /// and nothing else on it (a local workspace VM must not ride the fat
    /// client into the remote's VMs).
    enum BrowserPeers {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var macs: Set<String> = []
        static func add(_ mac: String) { lock.lock(); macs.insert(mac.lowercased()); lock.unlock() }
        static func remove(_ mac: String) { lock.lock(); macs.remove(mac.lowercased()); lock.unlock() }
        static func admits(_ ip: String) -> Bool {
            lock.lock(); let current = macs; lock.unlock()
            return current.contains { VMNetSwitch.shared.leasedIP(forMAC: $0) == ip }
        }
    }
}
