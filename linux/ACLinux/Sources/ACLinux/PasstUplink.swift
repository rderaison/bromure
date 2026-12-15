import CACLinuxShims
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// The default uplink: one `passt` per host, in userspace and rootless. It
/// NATs every TCP/UDP/ICMP flow to ordinary host sockets: no tap, no
/// nftables, no root step, no FORWARD-chain conflicts (Docker's).
///
/// passt gets one end of a socketpair as its stdin (`--fd 0`) and speaks the
/// same `u32 length + frame` wire format (passt's qemu mode) on it: no
/// socket file, nothing for another local user to connect to. (Its own
/// listening socket, `--socket` in `--foreground`, fails to add the accepted
/// fd to epoll on this build; daemonized it works but ignores `--one-off`.)
/// Our switch stays
/// authoritative: passt's DHCP, NDP, DHCPv6 and RA are off, and it answers as
/// the gateway (`gateway`, the subnet's .1) on `mac`. Host loopback is *not*
/// reachable from guests: passt's default maps the gateway address to the
/// host's 127.0.0.1, and that mapping is disabled here.
///
/// `--fd` implies one-off: when this process goes away, our end closes and
/// passt exits, so a crashed daemon leaves no orphan. If passt dies while we
/// run, it's restarted on a fresh socketpair (`restarts` counts it).
// @port-skip linux-only: rootless uplink (macOS: vmnet NAT does this in the kernel)
public final class PasstUplink: Uplink {
    // @port-skip linux-only: passt configuration
    public struct Config: Sendable {
        /// Our side of the VM subnet: what passt NATs for and answers ARP as.
        public var gateway = "192.168.64.1"
        public var prefixLength = 24
        /// Guest DNS sent to `gateway`:53 goes to `dnsHost` (default: the
        /// host's first resolver in /etc/resolv.conf). nil: no DNS mapping.
        public var dnsForward: String? = "192.168.64.1"
        public var dnsHost: String?
        public var mac = "9a:55:9a:55:9a:55"
        /// The guest MTU the daemon writes to `meta/mtu` (agentd applies it to
        /// eth0; DHCP option 26 is overridden by it). The rule:
        ///
        /// - **65520 by default.** passt terminates TCP in userspace and
        ///   re-segments for the real path, so guest TCP needn't fit the path
        ///   MTU, and big frames are what make the switch + passt cheap
        ///   (0.2 CPU-s/GiB at 65520 vs 1.6 at 1500).
        /// - **VPN profiles keep the macOS value** (1280, raised to 1400 by
        ///   config-agent for VPN profiles). A WireGuard/IKEv2/OpenVPN tunnel in
        ///   the guest sizes its packets from eth0's MTU; at 65520 it would
        ///   emit ~64 KB UDP datagrams that the host fragments and the
        ///   Internet drops.
        /// - **UDP gets no re-segmentation through passt**: each guest datagram
        ///   leaves as one host datagram (fragmented by the host if it's over
        ///   the path MTU). Only TCP benefits from the big MTU.
        #if os(Windows)
        /// Windows: a guest frame travels the VM's switch port as one UDP
        /// datagram (65,507 bytes at most) and gvproxy's default MTU is
        /// 1500: the plain Ethernet MTU until both are measured higher.
        public var mtu = 1500
        #else
        public var mtu = 65_520
        #endif
        /// Host interface for outbound sockets (default: the default route's).
        public var outboundInterface: String?
        public var logPath: String?
        /// BROMURE_PASST, else the package's beside bromure-ac
        /// (linux/passt/build.sh: Ubuntu 24.04's passt refuses
        /// --map-host-loopback and the rest of arguments()), else the system's.
        #if os(Windows)
        /// Windows: gvproxy (gvisor-tap-vsock), the rootless userspace NAT
        /// Podman uses there, in passt's place: BROMURE_PASST, else
        /// gvproxy.exe beside bromure-ac.exe.
        public var binary = MachineConfig.bundledHelper("gvproxy.exe", env: "BROMURE_PASST", system: "gvproxy.exe")
        #else
        public var binary = MachineConfig.bundledHelper("passt", env: "BROMURE_PASST", system: "/usr/bin/passt")
        #endif
        /// Diagnosis: write every frame passt sees to this pcap (`--pcap`).
        /// (`--log-file` can't be used: Ubuntu's AppArmor profile for passt
        /// denies the read it needs, and passt exits.)
        public var pcapPath: String?
        /// Keep passt's socket and pidfd in systemd's fd store (when the
        /// unit has one), so passt and its flows outlive a daemon crash.
        public var useFDStore = false
        #if os(Windows)
        /// gvproxy's listening socket (its qemu mode), beside its log.
        // @port-skip linux-only: the Windows server's gvproxy socket
        public var listenSocket: String {
            ((logPath.map { ($0 as NSString).deletingLastPathComponent } ?? NSTemporaryDirectory()) as NSString)
                .appendingPathComponent("gvproxy.sock")
        }
        #endif

        // @port-skip linux-only: passt configuration
        public init(logPath: String? = nil) {
            self.logPath = logPath
        }

        /// passt's argv. `-a` (the "guest" address) only matters to passt for
        /// inbound forwards, which are off; it is the subnet's .2.
        // @port-skip linux-only: passt configuration
        public func arguments() -> [String] {
            #if os(Windows)
            // gvproxy in its qemu mode (passt's framing: a 4-byte big-endian
            // length per frame; its stdio mode's is a 2-byte little-endian
            // one) on a Unix socket in the daemon's private runtime dir, the
            // same subnet and gateway, no SSH forward of its own (-ssh-port -1).
            let parts = gateway.split(separator: ".").compactMap { UInt32($0) }
            let ip = parts.count == 4 ? parts[0] << 24 | parts[1] << 16 | parts[2] << 8 | parts[3] : 0
            let mask: UInt32 = prefixLength == 0 ? 0 : ~UInt32(0) << UInt32(32 - prefixLength)
            let net = ip & mask
            let subnet = "\(net >> 24).\(net >> 16 & 255).\(net >> 8 & 255).\(net & 255)/\(prefixLength)"
            var g = ["-listen-qemu", "unix://" + listenSocket.replacingOccurrences(of: "\\", with: "/"),
                     "-subnet", subnet, "-gatewayIP", gateway,
                     "-mtu", String(min(mtu, 65_000)), "-ssh-port", "-1"]
            if let pcapPath { g += ["-pcap", pcapPath] }
            return g
            #else
            let parts = gateway.split(separator: ".").compactMap { UInt8($0) }
            let guest = parts.count == 4 ? "\(parts[0]).\(parts[1]).\(parts[2]).\(parts[3] &+ 1)" : gateway
            var a = ["--foreground", "--fd", "0",
                     "-4", "--no-dhcp", "--no-ndp", "--no-dhcpv6", "--no-ra",
                     "-a", guest, "-n", "\(prefixLength)", "-g", gateway, "-M", mac,
                     "--map-host-loopback", "none", "--map-guest-addr", "none",
                     "-t", "none", "-u", "none"]
            if let dnsForward {
                a += ["--dns-forward", dnsForward]
                if let dnsHost { a += ["--dns-host", dnsHost] }
            }
            if let outboundInterface { a += ["--outbound-if4", outboundInterface] }
            if let pcapPath { a += ["--pcap", pcapPath] }
            return a
            #endif
        }
    }

    public let config: Config
    let core: FramePortCore
    private let group: EventLoopGroup
    private let inbox: EagerInbox
    private let state = NIOLockedValueBox<(channel: Channel?, process: ChildProcess?,
                                           closing: Bool, restarts: Int, readFD: Int32?, adopted: Bool)>((nil, nil, false, 0, nil, false))
    /// The current passt connection's writer (nil between restarts).
    private let writer = NIOLockedValueBox<NIOAsyncChannelOutboundWriter<ByteBuffer>?>(nil)

    /// Tests only: a pause inside launch(), between spawning passt and
    /// installing its channel, to land a close() in that window.
    static let launchPauseForTesting = NIOLockedValueBox<Duration?>(nil)

    // @port-skip linux-only: rootless uplink
    public var gatewayMAC: String? { config.mac }
    // @port-skip linux-only: rootless uplink
    public var mtu: Int { config.mtu }
    // @port-skip linux-only: rootless uplink
    public var restarts: Int { state.withLockedValue { $0.restarts } }
    // @port-skip linux-only: rootless uplink
    public var pid: Int32? { state.withLockedValue { $0.process?.pid } }

    /// Starts passt and connects to it.
    // @port-skip linux-only: rootless uplink
    public static func start(_ config: Config, adopting: Adopted? = nil,
                             group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton) async throws -> PasstUplink {
        let u = PasstUplink(config: config, group: group)
        if let adopting {
            do {
                try await u.launch(adopting: adopting)
                u.state.withLockedValue { $0.adopted = true }
                return u
            } catch {
                FileHandle.standardError.write(Data("passt: adopting pid \(adopting.pid) failed (\(error)); starting a new one\n".utf8))
                Glibc.close(adopting.socket)
            }
        }
        try await u.launch()
        return u
    }

    /// A passt left running by the previous daemon: our end of its socket
    /// and its pidfd (the uplink owns both from here on).
    // @port-skip linux-only: rootless uplink
    public struct Adopted: Sendable {
        public let socket: Int32, pidfd: Int32, pid: Int32
        /// From the fd store's "passt" and "passt-pid" entries; nil (and the
        /// descriptors closed) unless the pidfd's process is still alive.
        // @port-skip linux-only: rootless uplink
        public static func fromStore(_ received: [String: [Int32]]) -> Adopted? {
            let socks = received["passt"] ?? [], pidfds = received["passt-pid"] ?? []
            if socks.count == 1, pidfds.count == 1, let pid = FDStore.pid(ofPidfd: pidfds[0]) {
                return Adopted(socket: socks[0], pidfd: pidfds[0], pid: pid)
            }
            for fd in socks + pidfds { Glibc.close(fd) }
            return nil
        }
    }

    /// Whether this uplink took over the previous daemon's passt.
    // @port-skip linux-only: rootless uplink
    public var adopted: Bool { state.withLockedValue { $0.adopted } }

    // @port-skip linux-only: rootless uplink
    private init(config: Config, group: EventLoopGroup) {
        self.config = config
        self.group = group
        let writer = self.writer
        core = FramePortCore(name: "passt") { frames in
            guard let w = writer.withLockedValue({ $0 }) else { throw ChannelError.ioOnClosedChannel }
            try await w.write(PasstFraming.encode(frames))      // suspends while passt isn't reading
        }
        inbox = EagerInbox(core: core)
    }

    /// Times the reader waited because routing was 256Ki frames or 64 MiB
    /// behind (expected 0), and the deepest backlog seen (frames, bytes).
    // @port-skip linux-only: rootless uplink
    public var routeWaits: Int { inbox.stats.waits }
    // @port-skip linux-only: rootless uplink
    public var routeBacklogPeak: (frames: Int, bytes: Int) { let s = inbox.stats; return (s.peakFrames, s.peakBytes) }

    // @port-skip linux-only: rootless uplink
    private func launch(adopting: Adopted? = nil) async throws {
        let core = self.core, inbox = self.inbox
        var fds: [Int32] = [-1, -1]
        let p: ChildProcess
        if let adopting {
            // passt from before a daemon restart: our end of its socket and
            // its pidfd, back from the fd store (systemd's copies stay there).
            p = try ChildProcess.adopt(name: "passt", pidfd: adopting.pidfd, pid: adopting.pid)
            fds[0] = adopting.socket
        } else {
            #if os(Windows)
            // gvproxy can't take a socket the way passt does (`--fd 0` with
            // passt's framing): it listens (qemu mode, the same framing), and
            // we connect.
            let sock = config.listenSocket
            try? FileManager.default.removeItem(atPath: sock)
            p = try ChildProcess(name: "passt", executable: config.binary, arguments: config.arguments(),
                                 logPath: config.logPath)
            try p.start()
            fds[0] = try await Self.connectListening(sock, process: p)
            #else
            guard socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &fds) == 0 else {
                throw MachineError.io("socketpair", errno)
            }
            // fds[1] becomes passt's stdin (posix_spawn dup2s it, which drops
            // CLOEXEC on the copy); the parent's copy is closed once passt has it.
            do {
                p = try ChildProcess(name: "passt", executable: config.binary, arguments: config.arguments(),
                                     logPath: config.logPath, standardInput: fds[1])
                try p.start()
            } catch {
                Glibc.close(fds[0])
                Glibc.close(fds[1])
                throw error
            }
            Glibc.close(fds[1])
            #endif
            // A copy of our end and a pidfd in systemd's fd store: if this
            // daemon dies, passt keeps its socket (no EOF) and its flows, and
            // the restarted daemon takes both back (start(adopting:)).
            if config.useFDStore, FDStore.available {
                let pidfd = acl_pidfd_open(p.pid)
                if pidfd >= 0 {
                    FDStore.store("passt", [fds[0]])
                    FDStore.store("passt-pid", [pidfd])
                    Glibc.close(pidfd)
                }
            }
        }
        // A second descriptor on our end, for the reader thread. NIO keeps
        // fds[0] for writes only (its reads are blocked below).
        let readFD = fcntl(fds[0], F_DUPFD_CLOEXEC, 0)
        guard readFD >= 0 else {
            let e = errno
            Glibc.close(fds[0])
            p.signal(SIGKILL)
            throw MachineError.io("dup", e)
        }
        if let pause = Self.launchPauseForTesting.withLockedValue({ $0 }) { try? await Task.sleep(for: pause) }
        let ch: Channel
        let conn: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            (ch, conn) = try await ClientBootstrap(group: group)
                .channelOption(ChannelOptions.autoRead, value: false)
                .withConnectedSocket(fds[0]) { c in
                    c.eventLoop.makeCompletedFuture {
                        // Writes only: every read request stops here, so the
                        // reader thread is the socket's only reader.
                        try c.pipeline.syncOperations.addHandler(NoReadHandler())
                        return (c, try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: c))
                    }
                }
        } catch {
            // fds[0] is NIO's from the channel's making (it closes it on a
            // failure after that); only our dup is ours to close.
            Glibc.close(readFD)
            p.signal(SIGKILL)
            throw error
        }
        // close() may have run while this (re)launch was in flight: it saw
        // the old (or no) channel, so this one is ours to tear down.
        let wanted = state.withLockedValue { s -> Bool in
            guard !s.closing else { return false }
            s.channel = ch
            s.process = p
            s.readFD = readFD
            return true
        }
        guard wanted else {
            Glibc.close(readFD)
            try? await conn.executeThenClose { _, _ in }   // one-off passt exits on EOF
            if await p.waitForExit(timeout: .seconds(2)) == nil { p.signal(SIGKILL) }
            throw ChannelError.alreadyClosed
        }
        // The reader: a thread of its own doing nothing but read passt's
        // socket and split frames, as a VMM's net backend would. passt's tap
        // writes fail with EAGAIN as soon as ~200 small frames are unread (a
        // Unix stream socket charges each against passt's send buffer), and
        // passt then loses that flow's ACKs for good. With a receiver (the
        // switch), frames go to the routing thread through the inbox; without
        // one (tests reading `inbound`), deliverBlocking paces the reader.
        let state = self.state
        let mac = adopting == nil ? nil : config.mac.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        let reader = Thread {
            Self.readLoop(fd: readFD, core: core, inbox: inbox, resyncOn: mac) { dropped in
                FileHandle.standardError.write(Data("passt: adopted stream in sync after \(dropped) byte(s) dropped\n".utf8))
            }
            // Closed under the lock, so close() never shuts down a reused number.
            state.withLockedValue { s in
                if s.readFD == readFD { s.readFD = nil }
                Glibc.close(readFD)
            }
        }
        reader.name = "passt-read"
        reader.start()
        let writer = self.writer
        Task {
            try? await conn.executeThenClose { inbound, outbound in
                writer.withLockedValue { $0 = outbound }
                for try await _ in inbound {}          // never yields: only close ends it
                writer.withLockedValue { $0 = nil }
            }
        }
        Task { [weak self] in
            _ = await p.waitForExit()
            await self?.processExited(p)
        }
    }

    #if os(Windows)
    /// A connection to gvproxy's socket once it listens (5 s at most; its
    /// exit before that is the error).
    // @port-skip linux-only: windows-only: gvproxy in passt's place
    static func connectListening(_ path: String, process: ChildProcess) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
            guard fd >= 0 else { throw MachineError.io("socket", errno) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                Glibc.close(fd)
                throw MachineError.socketPathTooLong(path)
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { b in
                for (i, c) in bytes.enumerated() { b[i] = c }
                b[bytes.count] = 0
            }
            let r = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if r == 0 { return fd }
            let e = errno
            Glibc.close(fd)
            if let status = process.exitStatus { throw MachineError.toolFailed("gvproxy", status, "exited before listening") }
            if ContinuousClock.now > deadline { process.signal(SIGKILL); throw MachineError.io("connect \(path)", e) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    #endif

    /// Reads passt's frames (4-byte big-endian length, then the frame) until
    /// EOF. Bad lengths are skipped byte for byte, as LengthPrefixedFrameDecoder does.
    // @port-skip linux-only: rootless uplink
    ///
    /// `resyncOn` (passt's MAC): the stream may start mid-frame (an adopted
    /// socket whose previous reader died in the middle of one), so bytes are
    /// dropped until a length lines up with a frame whose source is passt.
    static func readLoop(fd: Int32, core: FramePortCore, inbox: EagerInbox, resyncOn mac: [UInt8]? = nil,
                         onSynced: ((Int) -> Void)? = nil) {
        var buf = [UInt8](repeating: 0, count: 1 << 20)
        var have = 0, skipping = 0
        var syncing = mac?.count == 6, dropped = 0
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        loop: while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + have, $0.count - have) }
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {                // the description is non-blocking (NIO set it)
                    pfd.revents = 0
                    _ = poll(&pfd, 1, -1)
                    continue
                }
                break
            }
            have += n
            var at = 0
            while true {
                if skipping > 0 {
                    let k = min(skipping, have - at)
                    at += k
                    skipping -= k
                    if skipping > 0 { break }
                }
                guard have - at >= 4 else { break }
                let length = Int(buf[at]) << 24 | Int(buf[at + 1]) << 16 | Int(buf[at + 2]) << 8 | Int(buf[at + 3])
                if syncing, let mac {
                    guard have - at >= 16 else { break }
                    if length < PasstFraming.minFrame || length > PasstFraming.maxFrame || !buf[(at + 10)..<(at + 16)].elementsEqual(mac) {
                        at += 1
                        dropped += 1
                        continue
                    }
                    syncing = false
                    onSynced?(dropped)
                }
                if length < PasstFraming.minFrame || length > PasstFraming.maxFrame {
                    at += 4
                    skipping = length
                    continue
                }
                guard have - at >= 4 + length else { break }
                let frame = Data(buf[(at + 4)..<(at + 4 + length)])
                at += 4 + length
                if core.hasReceiver { inbox.push(frame) } else if !core.deliverBlocking(frame) { break loop }
            }
            if at > 0 {
                buf.withUnsafeMutableBytes { b in _ = memmove(b.baseAddress!, b.baseAddress! + at, have - at) }
                have -= at
            }
        }
    }

    // @port-skip linux-only: rootless uplink
    private func processExited(_ p: ChildProcess) async {
        let restart = state.withLockedValue { s -> Bool in
            guard !s.closing, s.process === p else { return false }
            s.channel = nil
            s.restarts += 1
            return true
        }
        guard restart else { return }
        var delay = Duration.milliseconds(100)
        while state.withLockedValue({ !$0.closing }) {
            if (try? await launch()) != nil { return }
            try? await Task.sleep(for: delay)
            delay = min(delay * 2, .seconds(5))
        }
    }

    // MARK: FramePort

    // @port-skip linux-only: rootless uplink
    public func setReceiver(_ r: (@Sendable (inout Data) -> Void)?, batchEnd: (@Sendable () -> Void)?) {
        core.setReceiver(r, batchEnd: batchEnd)
    }

    // @port-skip linux-only: rootless uplink
    public var name: String { "passt" }
    // @port-skip linux-only: rootless uplink
    public var inbound: FrameSequence { core.sequence }
    // @port-skip linux-only: rootless uplink
    @discardableResult public func send(_ frame: Data) -> FrameSendResult {
        guard frame.count >= PasstFraming.minFrame, frame.count <= PasstFraming.maxFrame else { return .dropped }
        return core.send(frame)
    }
    // @port-skip linux-only: rootless uplink
    public func sendWaiting(_ frame: Data) async {
        guard frame.count >= PasstFraming.minFrame, frame.count <= PasstFraming.maxFrame else { return }
        await core.sendWaiting(frame)
    }
    // @port-skip linux-only: rootless uplink
    public var isWritable: Bool { core.isWritable }
    // @port-skip linux-only: rootless uplink
    public var stats: FramePortStats { core.stats }

    // @port-skip linux-only: rootless uplink
    public func close() async {
        if config.useFDStore { FDStore.remove("passt"); FDStore.remove("passt-pid") }
        let (ch, p) = state.withLockedValue { s -> (Channel?, ChildProcess?) in
            s.closing = true
            // The reader's descriptor keeps the socket open: shut it down so
            // passt sees EOF (and exits) and the reader's read returns 0.
            if let fd = s.readFD { shutdown(fd, Int32(SHUT_RDWR)) }
            return (s.channel, s.process)
        }
        try? await ch?.close()
        if let p, await p.waitForExit(timeout: .seconds(2)) == nil {
            p.signal(SIGTERM)
            if await p.waitForExit(timeout: .seconds(2)) == nil { p.signal(SIGKILL) }
        }
        core.finish()
        inbox.close()
    }
}

/// Swallows read requests: the channel to passt is for writes only.
// @port-skip linux-only: rootless uplink
final class NoReadHandler: ChannelOutboundHandler, Sendable {
    typealias OutboundIn = ByteBuffer
    // @port-skip linux-only: rootless uplink
    func read(context: ChannelHandlerContext) {}
}

/// Frames read from passt, waiting for the routing thread. Never drops: a
/// lost frame from passt is worse than a late one. A dropped ACK is never
/// re-sent by passt (the stall), and dropped data makes it resend everything
/// from the last ACK (measured: 117M frames in 60 s when this dropped). The
/// backlog is bounded by the guests' TCP windows (passt can't send past
/// them); at `limit` the reader waits, a last resort that measures as
/// `readerWaits`.
// @port-skip linux-only: rootless uplink
final class EagerInbox: @unchecked Sendable {
    private let cond = NSCondition()
    private var frames: [Data] = []
    /// Frames and bytes not yet routed: queued plus the batch being routed.
    private var pendingFrames = 0, pendingBytes = 0
    private var closed = false
    private var waits = 0, peakFrames = 0, peakBytes = 0
    let frameLimit: Int, byteLimit: Int

    /// 64 MiB: at the default MTU behind passt (65520) the frame limit alone
    /// would allow ~16 GiB. The bytes bind first at any MTU above ~256 bytes
    /// (about 44Ki frames at 1500); the frame limit caps tiny-frame floods.
    // @port-skip linux-only: rootless uplink
    init(core: FramePortCore, frameLimit: Int = 1 << 18, byteLimit: Int = 64 << 20) {
        self.frameLimit = frameLimit
        self.byteLimit = byteLimit
        let t = Thread { [self] in
            while true {
                cond.lock()
                while frames.isEmpty && !closed { cond.wait() }
                if frames.isEmpty && closed { cond.unlock(); return }
                var batch: [Data] = []
                swap(&batch, &frames)              // the batch now holds the only references
                cond.unlock()
                // Its size, before the frames are moved out of it.
                let batchFrames = batch.count, batchBytes = batch.reduce(0) { $0 + $1.count }
                for i in batch.indices {
                    var f = batch[i]
                    batch[i] = Data()              // moved out: unique, rewritten in place
                    _ = core.receiveEagerly(owning: &f, endsBatch: false)
                }
                core.endBatch()                   // one writer wake per port per batch
                cond.lock()
                pendingFrames -= batchFrames
                pendingBytes -= batchBytes
                cond.broadcast()                  // a reader waiting at a limit
                cond.unlock()
            }
        }
        t.name = "passt-route"
        t.start()
    }

    /// Never drops: past either limit the reader waits until routing catches
    /// up (always admitting a frame when nothing is pending).
    // @port-skip linux-only: rootless uplink
    func push(_ f: Data) {
        cond.lock()
        func full() -> Bool {
            pendingFrames > 0 && (pendingFrames >= frameLimit || pendingBytes + f.count > byteLimit)
        }
        if full() {
            waits += 1
            while full() && !closed { cond.wait() }
        }
        frames.append(f)
        pendingFrames += 1
        pendingBytes += f.count
        peakFrames = max(peakFrames, pendingFrames)
        peakBytes = max(peakBytes, pendingBytes)
        cond.broadcast()
        cond.unlock()
    }

    // @port-skip linux-only: rootless uplink
    func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }

    /// Times the reader waited at a limit; the deepest backlog (frames, bytes).
    // @port-skip linux-only: rootless uplink
    var stats: (waits: Int, peakFrames: Int, peakBytes: Int) {
        cond.lock(); defer { cond.unlock() }
        return (waits, peakFrames, peakBytes)
    }
}
