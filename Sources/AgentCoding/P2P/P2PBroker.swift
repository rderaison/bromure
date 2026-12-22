import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(Darwin)
import Darwin
#endif

extension Notification.Name {
    /// bromure.io refused this device's bearer for good (`userInfo["bearer"]`),
    /// e.g. on the device channel's upgrade. Revoked or only expired -- not a
    /// confirmed revoke, so nothing is erased on it.
    static let p2pCredentialRefused = Notification.Name("io.bromure.p2pCredentialRefused")
    /// Posted when the device channel reports a peer's SSH key changed — the
    /// server re-pulls the owner's authorized keys immediately (no-op on a
    /// client with no SSH server).
    static let bromureAccountKeysChanged = Notification.Name("io.bromure.p2p.accountKeysChanged")
    /// Posted when the network path meaningfully changed (WiFi switch, VPN up/
    /// down, interface change). Cached peer paths are already torn down; the
    /// mirror controllers re-poll and the terminals reconnect so a live session
    /// re-establishes in seconds instead of waiting out socket timeouts.
    static let bromureP2PPathChanged = Notification.Name("io.bromure.p2p.pathChanged")
}

// MARK: - Per-connection signaling session

/// One in-flight connection attempt (one grant / connectionId). Owns the
/// strictly-increasing outgoing `seq` the gateway enforces, and accumulates the
/// peer's advertised candidates. Thread-safe: `receive` is called from the
/// device-channel's main-queue callback while establishment polls `candidates`
/// from a background thread.
final class P2PSession: @unchecked Sendable {
    enum Role { case dialer, listener }
    let grant: ConnectionGrant
    let role: Role

    private let lock = NSLock()
    private var outSeq = 0
    private var received: [P2PCandidate] = []
    private var sawPeerFrame = false

    init(grant: ConnectionGrant, role: Role) {
        self.grant = grant
        self.role = role
    }

    private func nextSeq() -> Int { lock.lock(); defer { lock.unlock() }; outSeq += 1; return outSeq }

    var candidates: [P2PCandidate] { lock.lock(); defer { lock.unlock() }; return received }
    var gotPeerFrame: Bool { lock.lock(); defer { lock.unlock() }; return sawPeerFrame }

    /// A relayed frame from the peer arrived (routed by the broker).
    func receive(kind: SignalKind, payload: P2PSignalPayload) {
        let incoming = payload.allCandidates
        lock.lock()
        sawPeerFrame = true
        for c in incoming where !received.contains(c) { received.append(c) }
        lock.unlock()
    }

    /// Send one frame over the shared device channel with the next seq.
    func send(_ kind: SignalKind, payload: P2PSignalPayload, via channel: DeviceChannel) async throws {
        let frame = OutgoingSignalFrame(connectionId: grant.id, seq: nextSeq(), kind: kind, payload: payload)
        try await channel.send(frame)
    }
}

// MARK: - Loopback shim

/// Presents a stable `127.0.0.1:port` on the dialer and, per accepted
/// connection (one per SSH ControlMaster / stream), opens a fresh transport
/// connection to the winning candidate and byte-pumps the two together. The
/// endpoint is always loopback so nothing above SSH learns which rung won
/// (docs/plans/remote-p2p.md §"The broker's loopback-shim interface").
final class P2PLoopbackShim: @unchecked Sendable {
    let port: Int
    let winner: P2PCandidate
    private let lfd: Int32
    private var stopped = false
    private var accepting = true
    private let lock = NSLock()

    init?(winner: P2PCandidate) {
        let (fd, port) = FatForward.listenEphemeral(bindAll: false)   // loopback only
        guard fd >= 0 else { return nil }
        self.lfd = fd
        self.port = port
        self.winner = winner
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    /// Still able to serve a dial. A shim whose listener died takes its port
    /// with it, and every later connect to that port is refused — so the broker
    /// must be able to tell a live cache entry from a corpse rather than
    /// handing out an endpoint that can only fail. Two ways it dies: `stop()`,
    /// and the OS reclaiming the socket underneath us (iOS tears an app's
    /// sockets down while it's suspended), which the accept loop notices when
    /// its blocked `accept` returns. The descriptor check covers the window
    /// between the socket dying and that thread being scheduled to see it.
    var isAlive: Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, accepting else { return false }
        return fcntl(lfd, F_GETFD) != -1        // EBADF → the listener is gone
    }

    private func acceptLoop() {
        while true {
            let cfd = Darwin.accept(lfd, nil, nil)
            if cfd < 0 { if errno == EINTR { continue }; break }   // lfd closed → stop
            let w = winner
            Thread.detachNewThread {
                // Re-open the winning transport per SSH connection: a TCP
                // candidate reconnects; a `.relay/.udp` winner opens a fresh
                // ARQ session over the relay (its own peer 5-tuple → the
                // listener spins up a matching splice to sshd).
                guard let rfd = P2PDial.connect(w, timeout: 5) else {
                    Darwin.close(cfd); return
                }
                FatForward.splice(cfd, rfd)
            }
        }
        lock.lock(); accepting = false; lock.unlock()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        Darwin.close(lfd)
    }
}

// MARK: - The broker

/// The app-facing P2P engine: one per instance, lifecycle-managed like the
/// existing `ssh`/`cloudflared` helpers. Holds the device identity + the single
/// outbound device channel, serves inbound connection offers (listener role),
/// and resolves a peer device id to a live loopback endpoint the existing SSH
/// stack dials unchanged (dialer role).
///
/// Not `@MainActor`: the SSH dial path runs on background queues and resolves
/// peers synchronously, so the broker guards its own state with a lock (like
/// `SSHTunnel`) rather than hopping to the main actor.
final class P2PBroker: @unchecked Sendable {
    static let shared = P2PBroker()

    private let lock = NSLock()
    private var channel: DeviceChannel?
    private var channelToken: String?
    private var sessions: [String: P2PSession] = [:]
    private var liveShims: [String: (shim: P2PLoopbackShim, path: P2PPath)] = [:]
    /// Peers with an `establish` in flight, so concurrent dials coalesce onto
    /// one grant instead of racing (see `endpoint(forPeer:)`).
    private let establishGate = NSCondition()
    private var establishing: Set<String> = []
    /// Listener-side TURN relay sessions (TCP and/or UDP), oldest first. Bounded
    /// — a reconnecting dialer mints a fresh grant (and relay) each time. When
    /// the UDP relay flag is on a grant contributes two entries (both legs).
    private var relaySessions: [(grantID: String, listener: P2PRelaySession)] = []
    private var serving = false
    private var serveSSHPort = 2222
    /// Reachable through outbound connections only: the TURN relay (which we
    /// dial) and the device channel — no host or port-mapped candidates, no
    /// router mapping, no srflx guess, so nothing ever connects IN to this
    /// Mac. The agent host sets it (its sshd listens on loopback only).
    static var relayOnly = false
    /// Rung 2: a router port mapping (PCP/NAT-PMP) to our sshd, held for as long
    /// as we serve and torn down with it. `handleOffered` advertises it as a
    /// `.portMapped` candidate — a dialer connects straight there, no relay.
    /// nil until the first successful map (or if the router speaks neither
    /// protocol / sits behind CGNAT). Guarded by `lock`.
    private var portMapping: PortMapping?
    private var portMapTask: Task<Void, Never>?
    /// Network-path monitor (see startNetworkMonitor) + the last path signature,
    /// so a re-fire during a transition isn't mistaken for a new change.
#if canImport(Network)
    private var pathMonitor: NWPathMonitor?
#endif
    private var lastPathSignature: String = ""
    /// When peer paths were last dropped for a network change: a channel
    /// coming back right after (the recycle that change caused) isn't a
    /// second one. Guarded by `lock`.
    private var lastPathReset = Date.distantPast
    /// Fastest-first relay host ranking, cached per network path so the RTT probe
    /// runs once per path rather than per connection. Cleared by `resetPeerPaths`
    /// on a path change, like the peer shims. Guarded by `lock`.
    private var relayHostRank: [String]?
    /// Bumped on every network-path change (`resetPeerPaths`). A relay probe that
    /// was in flight across a path change carries the old generation and must not
    /// write its now-stale ranking back over the cleared cache. Guarded by `lock`.
    private var pathGeneration: UInt64 = 0

    /// Run blocking transport work (socket dials, TURN transactions) on a real
    /// thread so it never parks the cooperative pool.
    /// `blocking`, but given up on after `seconds` (nil): the thread runs
    /// on, its result unused — for a call that can hang past its own
    /// timeout (getaddrinfo).
    static func blocking<T: Sendable>(within seconds: TimeInterval,
                                      _ work: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let once = P2POnce(cont)
            Thread.detachNewThread { once.resume(work()) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { once.resume(nil) }
        }
    }

    private static func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            Thread.detachNewThread { cont.resume(returning: work()) }
        }
    }

    // MARK: Identity

    /// Enrolled = has a usable control-plane identity from EITHER a browser P2P
    /// enrollment or the existing enterprise/managed enrollment.
    var isEnrolled: Bool { P2PIdentity.current() != nil }
    func currentIdentity() -> P2PIdentity? { P2PIdentity.current() }

    private func makeClient(_ id: P2PIdentity) -> ControlPlaneClient? {
        guard let ep = try? ControlPlaneEndpoint(base: id.apiBase) else { return nil }
        return ControlPlaneClient(endpoint: ep)
    }

    /// Report a session's path/quality summary — but ONLY for organization
    /// workspaces. A personal (individual) account never records a session:
    /// the `POST /v1/connections/:id/complete` telemetry is simply not sent, so
    /// no outcome/path/timing ever reaches the cloud. The grant then closes on
    /// its own 45 s TTL instead of being closed early by the report.
    private func reportComplete(_ client: ControlPlaneClient, _ id: P2PIdentity,
                                connectionId: String, report: ConnectionReport) async {
        guard id.recordsSessionTelemetry else {
            FatClientLog.log("p2p: personal account — session telemetry suppressed for \(connectionId)")
            return
        }
        _ = try? await client.complete(bearer: id.bearer, connectionId: connectionId, report: report)
    }

    /// The sshd port to advertise, from the same UserDefaults key the remote-
    /// access front door uses (default 2222). Read directly so callers without
    /// a `RemoteAccessServer.Config` in hand (the enroll UI) stay consistent.
    static func configuredSSHPort() -> Int {
        let p = UserDefaults.standard.integer(forKey: "remoteAccess.port")
        return p > 0 ? p : 2222
    }

    /// Whether the SSH front door is enabled — the P2P listener only makes sense
    /// when there's an sshd for candidates to reach.
    static var remoteAccessEnabled: Bool {
        UserDefaults.standard.bool(forKey: "remoteAccess.enabled")
    }

    // MARK: Shared device channel

    /// Return a connected device channel for the current identity, creating it
    /// on first use and wiring the routing callbacks. Blocks up to ~5s for the
    /// WebSocket to open. Returns nil if not enrolled or the channel won't open.
    private func ensureChannel(_ id: P2PIdentity) -> DeviceChannel? {
        lock.lock()
        if let ch = channel, channelToken == id.bearer {
            lock.unlock()
            return waitConnected(ch) ? ch : nil
        }
        // Bearer changed (re-enroll / different identity) or first use — rebuild.
        channel?.close()
        guard let ep = try? ControlPlaneEndpoint(base: id.apiBase) else { lock.unlock(); return nil }
        let ch = DeviceChannel(endpoint: ep, token: id.bearer)
        channel = ch
        channelToken = id.bearer
        lock.unlock()

        ch.onSignal = { [weak self] connId, _, kind, _, payload in
            self?.route(connectionId: connId, kind: kind, payload: payload)
        }
        ch.onConnectionOffered = { [weak self] grant in
            self?.handleOffered(grant)
        }
        ch.onError = { code, connId in
            FatClientLog.log("p2p: signaling error \(code) conn=\(connId ?? "-")")
        }
        ch.onRecovered = { [weak self] downFor in self?.channelRecovered(after: downFor) }
        ch.onKeysChanged = {
            // A peer device logged in/out — re-pull authorized SSH keys now
            // rather than waiting for the periodic poll. The server observes
            // this and reconciles authorized_keys (iOS has no server → no-op).
            FatClientLog.log("p2p: keys-changed — re-syncing authorized keys")
            NotificationCenter.default.post(name: .bromureAccountKeysChanged, object: nil)
        }
        let revokedToken = id.bearer
        ch.onRevoked = { [weak self] in
            // bromure.io refused this bearer on the upgrade: revoked, or only
            // expired -- its 401 doesn't say which. So the identity is NOT
            // erased here (CWE-613): the device and its SSH key may still be
            // live, and this bearer is the only one that can revoke them.
            // Stop serving and say so; the user's Sign Out decides
            // (P2PEnrollmentCoordinator observes the notification).
            FatClientLog.log("p2p: device channel refused (revoked or expired)")
            self?.stopServing()
            NotificationCenter.default.post(name: .p2pCredentialRefused, object: nil,
                                            userInfo: ["bearer": revokedToken])
        }
        ch.connect()
        return waitConnected(ch) ? ch : nil
    }

    private func waitConnected(_ ch: DeviceChannel, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !ch.connected && Date() < deadline { usleep(50_000) }
        return ch.connected
    }

    private func route(connectionId: String, kind: SignalKind, payload: P2PSignalPayload) {
        lock.lock(); let s = sessions[connectionId]; let isServing = serving; let port = serveSSHPort; lock.unlock()
        // A browser / web-client dialer can't take any TCP or TURN path: it asks
        // us to meet it on the bromure.io ws-relay (WSRelay.swift). The relay
        // itself checks that we're this grant's server party.
        if kind == .offer, payload.note == WSRelayNote.value, isServing,
           let id = currentIdentity(), let ep = try? ControlPlaneEndpoint(base: id.apiBase) {
            WSRelayListener.join(connectionId: connectionId, endpoint: ep, bearer: id.bearer, sshPort: port)
        }
        s?.receive(kind: kind, payload: payload)
    }

    // MARK: Listener role

    /// Become a reachable server: flip the control plane's `p2p_server` flag on
    /// and hold the device channel open so clients see us online. Call when
    /// Remote Access is enabled. No-op without a control-plane identity (a Mac
    /// with no bromure.io enrollment can still serve plain SSH, just not P2P).
    ///
    /// Independent of the client role — the same shared channel also carries
    /// this Mac's outbound dials, so one install is a server AND a client at
    /// once. Idempotent.
    func startServing(sshPort: Int) {
        // A side-by-side test instance (BROMURE_AC_NO_REMOTE=1) shares this
        // Mac's device identity: it must never advertise as the Mac.
        guard ProcessInfo.processInfo.environment["BROMURE_AC_NO_REMOTE"] != "1" else { return }
        guard let id = currentIdentity() else { return }
        lock.lock()
        let portChanged = serving && serveSSHPort != sshPort
        let wasServing = serving
        serveSSHPort = sshPort
        serving = true
        lock.unlock()
        // Only announce presence on the FIRST start — an already-serving
        // instance keeps its channel and server-mode flag.
        if !wasServing {
            Task.detached { [weak self] in
                guard let self else { return }
                if let client = self.makeClient(id) {
                    do { _ = try await client.setServerMode(bearer: id.bearer, enabled: true) }
                    catch { FatClientLog.log("p2p: server-mode on failed: \(error)") }
                }
                _ = self.ensureChannel(id)   // registers presence
            }
        }
        // (Re)map the sshd port. A live port change (Remote Access stays on, the
        // user just moves the port) must re-map to the NEW port and release the
        // hole for the old one — without this, host candidates followed the new
        // port but the router mapping stayed on the old, and every advertised
        // path pointed at a port sshd no longer listens on.
        if !Self.relayOnly && (!wasServing || portChanged) {
            startPortMapKeepalive(sshPort: sshPort)
        }
    }

    /// Establish the rung-2 router mapping and renew it at ~half its lease for
    /// as long as we serve. Runs entirely off-main (blocking UDP). A router that
    /// speaks neither PCP nor NAT-PMP, or one behind CGNAT, simply leaves
    /// `portMapping` nil and we fall back to the relay — no error, no retry
    /// storm (one attempt per serving session; a failed map isn't worth
    /// hammering the gateway over).
    private func startPortMapKeepalive(sshPort: Int) {
        lock.lock()
        portMapTask?.cancel()
        // A restart (live port change) supersedes any existing mapping — release
        // it so we don't leave the old port forwarded to a now-dead sshd port.
        let stale = portMapping
        portMapping = nil
        lock.unlock()
        if let stale {
            Thread.detachNewThread { PortMapClient.delete(stale, internalPort: stale.internalPort) }
        }
        lock.lock()
        let task = Task.detached { [weak self] in
            guard let self else { return }
            guard let mapping = await Self.blocking({ PortMapClient.mapTCP(internalPort: sshPort) }),
                  self.keep(mapping, port: sshPort)
            else { return }
            // Renew at half-life until cancelled. A renewal that fails (router
            // rebooted, lease dropped) clears the candidate rather than
            // advertising a hole that no longer exists.
            var lease = mapping.lifetime
            while !Task.isCancelled {
                let half = Double(max(60, lease / 2))
                try? await Task.sleep(nanoseconds: UInt64(half * 1_000_000_000))
                if Task.isCancelled { break }
                let renewed = await Self.blocking { PortMapClient.mapTCP(internalPort: sshPort) }
                guard let renewed else {
                    self.lock.withLock { if !Task.isCancelled { self.portMapping = nil } }
                    FatClientLog.log("p2p: port-map renewal failed — dropping the mapped candidate")
                    break
                }
                guard self.keep(renewed, port: sshPort) else { return }
                lease = renewed.lifetime
            }
        }
        portMapTask = task
        lock.unlock()
    }

    /// Record what the router just mapped. False when the server stopped, or
    /// changed port, while it answered: nobody else knows of this mapping, so
    /// the public port stayed open for the whole lease. It's released here.
    private func keep(_ mapping: PortMapping, port: Int) -> Bool {
        lock.lock()
        let fate = Self.mappingFate(cancelled: Task.isCancelled, servingPort: serving ? serveSSHPort : nil, port: port)
        if fate == .keep { portMapping = mapping }
        lock.unlock()
        if fate == .release { PortMapClient.delete(mapping, internalPort: port) }
        return fate == .keep
    }

    enum MappingFate { case keep, release, leave }
    /// `.leave`: serving again on the same port, whose own task maps it (a
    /// release would close that one).
    static func mappingFate(cancelled: Bool, servingPort: Int?, port: Int) -> MappingFate {
        guard cancelled else { return .keep }
        return servingPort == port ? .leave : .release
    }

    /// Stop being a server: clear `p2p_server`, drop the channel, and tear down
    /// any TURN relay sessions. Outbound dials still work (they re-open the
    /// channel on demand).
    func stopServing() {
        lock.lock()
        let wasServing = serving
        serving = false
        let ch = channel
        channel = nil
        channelToken = nil
        sessions.removeAll()
        let relays = relaySessions
        relaySessions.removeAll()
        let mapTask = portMapTask
        let mapping = portMapping
        portMapTask = nil
        portMapping = nil
        // Under the lock: a mapping that comes in now sees it (`keep`).
        mapTask?.cancel()
        lock.unlock()
        ch?.close()
        for r in relays { r.listener.stop() }
        // Close the router hole we opened — don't leave a public port forwarded
        // to sshd after we've stopped accepting connections.
        if let mapping {
            Thread.detachNewThread { PortMapClient.delete(mapping, internalPort: mapping.internalPort) }
        }
        if wasServing, let id = currentIdentity(), let client = makeClient(id) {
            Task.detached { _ = try? await client.setServerMode(bearer: id.bearer, enabled: false) }
        }
    }

    /// A client was granted a connection to us. Answer with our reachable
    /// candidates; for a same-LAN / globally-reachable path the dialer then
    /// connects straight to our embedded sshd (0.0.0.0:2222) — no splice needed
    /// on this side. Then stand up the relay rung (TURN credentials → RFC 6062
    /// TCP allocation → permission for the dialer) and trickle those
    /// candidates, so a dialer that can't reach us directly still connects.
    private func handleOffered(_ grant: ConnectionGrant) {
        guard let id = currentIdentity(), let client = makeClient(id) else { return }
        let session = P2PSession(grant: grant, role: .listener)
        lock.lock(); sessions[grant.id] = session; let port = serveSSHPort; lock.unlock()
        guard let ch = channel else { return }

        // Relay-only: an empty answer (the dialer still needs the frame),
        // then the relay trickle below.
        var candidates = Self.relayOnly ? [] : P2PCandidateGatherer.hostCandidates(sshPort: port)
        // Rung 2: if we hold a live router mapping, advertise it — a dialer that
        // can't reach any host candidate connects straight to this public
        // ip:port, no relay. Ranked above srflx/relay by its kind's priority.
        lock.lock(); let mapping = portMapping; lock.unlock()
        if let mapping {
            candidates.append(P2PCandidate(kind: .portMapped, proto: .tcp,
                                           ip: mapping.externalIP, port: mapping.externalPort,
                                           ttl: Int(mapping.lifetime)))
        }
        Task { [weak self] in
            // 1. Host + port-mapped candidates immediately — the direct fast
            //    paths must not wait on TURN round-trips.
            let payload = P2PSignalPayload(candidates: Array(candidates.prefix(8)))
            try? await session.send(.answer, payload: payload, via: ch)
            // 2. Relay rung.
            await self?.standUpRelay(session: session, client: client, id: id,
                                     sshPort: port, via: ch)
            // 3. Telemetry only after ALL signaling: a `connected` report
            //    closes the grant, which would reject the relay trickle
            //    (`connection_closed`). Suppressed for personal accounts.
            await self?.reportComplete(client, id, connectionId: grant.id,
                                       report: .connected(pathKind: .direct, timeToConnectedMs: 0))
            // 4. Grace for late dialer frames, then drop the session.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            self?.lock.withLock { self?.sessions[grant.id] = nil }
        }
    }

    /// Mint TURN credentials for this grant, learn the dialer's public IP from
    /// its srflx trickle, allocate a TCP relay with a permission for that IP,
    /// and trickle two more candidates: a srflx "guess" (our public IP + the
    /// sshd port — free win if the router port-forwards it) and the relayed
    /// transport address of last resort.
    private func standUpRelay(session: P2PSession, client: ControlPlaneClient,
                              id: P2PIdentity, sshPort: Int, via ch: DeviceChannel) async {
        let grant = session.grant
        guard let creds = await TurnRelayTransport.credentials(
            client: client, bearer: id.bearer, connectionId: grant.id) else {
            FatClientLog.log("p2p: turn-credentials unavailable — direct candidates only")
            return
        }
        // The relay permission needs the dialer's public IP; it arrives as a
        // srflx trickle right after the offer (bounded wait). The dialer asks
        // every relay, not only its nearest — the one we allocate on may be
        // on another continent, and a network with several exits reaches it
        // from another address: permitting only the first one seen left the
        // relay dropping the dialer's connect (timeouts out of Asia to a US
        // host). A short grace after the first collects the others; later
        // ones are still permitted on the live listeners (below).
        func srflxIPs() -> [String] {
            var ips: [String] = []
            for c in session.candidates where c.kind == .srflx && !ips.contains(c.ip) { ips.append(c.ip) }
            return ips
        }
        let deadline = Date().addingTimeInterval(6)
        while srflxIPs().isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        guard !srflxIPs().isEmpty else {
            FatClientLog.log("p2p: dialer sent no srflx — relay rung skipped")
            return
        }
        let firstSrflx = Date()
        let grace = Date().addingTimeInterval(1.5)
        while Date() < grace { try? await Task.sleep(nanoseconds: 150_000_000) }
        let permitIPs = srflxIPs()
        // Allocate on the nearest relay (by measured RTT, cached per network path).
        // Built up first, then bound to a `let` — the listener starts inside a
        // @Sendable closure, which can't capture a still-mutable var.
        var mutableCreds = creds
        mutableCreds.urls = await orderedRelayURLs(creds.urls)
        let relayCreds = mutableCreds
        let started = await Self.blocking {
            TurnRelayListener.start(creds: relayCreds, permitIPs: permitIPs, sshPort: sshPort)
        }
        guard let (listener, info) = started else { return }
        register(listener: listener, for: grant.id)
        var permitters: [(String) -> Void] = [{ listener.permit(ip: $0) }]
        if !Self.relayOnly {
            let guess = P2PCandidate(kind: .srflx, proto: .tcp, ip: info.mappedIP, port: sshPort)
            try? await session.send(.candidate, payload: P2PSignalPayload(candidate: guess), via: ch)
        }
        try? await session.send(.candidate, payload: P2PSignalPayload(candidate: info.relay), via: ch)

        // Resilience rung: when enabled, also stand up a UDP relay whose
        // `RelayARQ` transport survives loss far better than TCP-over-TCP. It's
        // advertised alongside the TCP relay (kept as the fallback for
        // UDP-blocked networks) and outranks it by candidate priority, so the
        // dialer prefers it when both connect.
        if P2PRelayConfig.udpRelayEnabled {
            let udpStarted = await Self.blocking {
                TurnUDPRelayListener.start(creds: relayCreds, permitIPs: permitIPs, sshPort: sshPort)
            }
            if let (udpListener, udpInfo) = udpStarted {
                register(listener: udpListener, for: grant.id)
                permitters.append { udpListener.permit(ip: $0) }
                try? await session.send(.candidate, payload: P2PSignalPayload(candidate: udpInfo.relay), via: ch)
            }
        }
        // A dialer address that arrives late (a far relay answered slowly,
        // or its DNS did) is let in too. Waited for HERE, before this
        // returns: the caller's `connected` report then closes the grant,
        // and the control plane rejects any frame after it. The dialer's
        // bindings all end within `stunBudget` of its first one (plus
        // signalling slack). The listeners install and retry each address
        // (RelayPermits); this only hands each one over, once.
        // Measured from now too: the allocation above can itself outlast
        // that window (slow CreatePermissions), and what arrived meanwhile
        // must still be handed over. Scanned once more after the last sleep.
        var handed = Set(permitIPs)
        let lateUntil = max(firstSrflx.addingTimeInterval(Self.stunBudget + 2), Date().addingTimeInterval(2))
        while true {
            for ip in srflxIPs() where !handed.contains(ip) {
                handed.insert(ip)
                FatClientLog.log("p2p: dialer also seen from \(ip) — letting it in")
                permitters.forEach { $0(ip) }
            }
            guard Date() < lateUntil else { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }
    /// How many more times the dialer tries a relay candidate that refused it.
    static let relayRedials = 4
    /// The dialer's whole STUN binding, DNS included: `publicAddress`'s own
    /// budget starts after getaddrinfo, which can hang on its own.
    static let stunBudget: TimeInterval = 6

    private func register(listener: P2PRelaySession, for grantID: String) {
        listener.onStopped = { [weak self, weak listener] in
            guard let self else { return }
            self.lock.lock()
            self.relaySessions.removeAll { $0.listener === listener }
            self.lock.unlock()
        }
        lock.lock()
        relaySessions.append((grantID, listener))
        // Up to 3 concurrent grants' relays (each grant may hold a TCP + a UDP
        // leg when the resilience path is on).
        let evicted = relaySessions.count > 6 ? [relaySessions.removeFirst()] : []
        lock.unlock()
        for e in evicted {
            FatClientLog.log("p2p: relay session cap — dropping oldest (grant \(e.grantID.prefix(8)))")
            e.listener.stop()
        }
    }

    /// Reorder a grant's TURN urls by measured RTT so the "pick first" relay and
    /// STUN selectors choose the nearest relay. Probes once per network path and
    /// caches the host ranking; the cache is dropped on a path change
    /// (`resetPeerPaths`). Off-main (the probe blocks); safe to call from the
    /// listener's relay setup and the dialer's STUN path — both share the cache.
    private func orderedRelayURLs(_ urls: [String]) async -> [String] {
        let hosts = TurnRelayTransport.distinctHosts(urls)
        guard hosts.count > 1 else { return urls }
        func regroup(by order: [String]) -> [String] {
            order.flatMap { h in urls.filter { TurnRelayTransport.parseHostPort(fromURL: $0)?.host == h } }
        }
        let (gen, cached) = lock.withLock { (pathGeneration, relayHostRank) }
        if let cached, Set(cached) == Set(hosts) { return regroup(by: cached) }
        let ordered = await Self.blocking { TurnRelayTransport.orderURLsByRTT(urls) }
        // Commit only if the network path hasn't changed under us — otherwise this
        // ranking is for a path that no longer applies and must not resurrect the
        // cache resetPeerPaths just cleared.
        lock.withLock {
            if pathGeneration == gen { relayHostRank = TurnRelayTransport.distinctHosts(ordered) }
        }
        return ordered
    }

    // MARK: Dialer role

    /// A failed establish that heard nothing from the peer suspects our
    /// signaling socket; one that got frames (the path failed) doesn't.
    static func recyclesChannel(after stage: ConnectionReport.FailureStage) -> Bool {
        stage == .signaling
    }

    struct ResolvedEndpoint {
        let host: String       // always "127.0.0.1"
        let port: Int
        let path: P2PPath
        let peerDeviceID: String
    }

    /// Resolve a peer device id to a live loopback endpoint. Synchronous (the
    /// SSH dial path is synchronous and runs off-main). Caches the live shim so
    /// repeated dials of the same peer reuse one path. MUST NOT be called on the
    /// main thread — it blocks on network establishment.
    func endpoint(forPeer id: String, timeout: TimeInterval = 12) -> ResolvedEndpoint? {
        startNetworkMonitor()   // watch for WiFi/VPN changes while a peer is in use
        if let ep = liveEndpoint(forPeer: id) { return ep }

        // Single-flight per peer. Several callers dial the same server at once
        // (the 0.75 s mirror poll, every attached terminal, every grid cell) and
        // each concurrent `establish` would mint its OWN connection grant. The
        // last one to finish wins `liveShims`, and when an earlier grant then
        // expires the listener tears down ITS relay — killing a path a live SSH
        // connection was still using. So the losers wait for the winner and
        // share its shim: one grant, one path, per peer.
        let deadline = Date().addingTimeInterval(timeout + 3)
        establishGate.lock()
        while establishing.contains(id) {
            guard establishGate.wait(until: deadline) else {
                establishGate.unlock()
                return nil
            }
            establishGate.unlock()
            if let ep = liveEndpoint(forPeer: id) { return ep }
            establishGate.lock()
        }
        establishing.insert(id)
        establishGate.unlock()

        // Release the single-flight ONLY when the real `establish` finishes —
        // NOT when the `sem.wait` below times out. `establish` can outrun this
        // 15s budget on a slow relay path: its requestConnection preamble
        // (URLSession-bounded, ~20s) runs before the candidate-dial loop, which
        // has its own separate `timeout` deadline. If we cleared `establishing`
        // on endpoint's early return, the next 0.75s poll would spawn a SECOND
        // establish with a fresh grant; when the first grant then expires (~45s)
        // the listener tears down ITS relay — killing the path the winner is
        // using — and the mirror thrashes on "Connecting…" forever. Holding
        // `id` until the ONE establish completes makes every waiter share its
        // shim (they fall through to `liveEndpoint` above).
        let sem = DispatchSemaphore(value: 0)
        var result: ResolvedEndpoint?
        Task.detached { [weak self] in
            let ep = await self?.establish(peerDeviceID: id, timeout: timeout)
            if let self {
                self.establishGate.withLock {
                    self.establishing.remove(id)
                    self.establishGate.broadcast()
                }
            }
            result = ep
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout + 3) == .timedOut { return nil }
        return result
    }

    /// True while a single-flight `establish` is in flight for `id`. The mirror
    /// controller consults this before reaping an "unreachable" peer, so a
    /// slow-but-succeeding establish on a relay path isn't torn down mid-flight
    /// (closePeer would drop the shim it is about to cache).
    func isEstablishing(_ id: String) -> Bool {
        establishGate.lock(); defer { establishGate.unlock() }
        return establishing.contains(id)
    }

    /// Non-blocking cache lookup — a live path for `id` if one exists, else nil.
    /// Safe to call on the main thread (never establishes).
    func cachedEndpoint(forPeer id: String) -> ResolvedEndpoint? {
        liveEndpoint(forPeer: id)
    }

    /// The cached path for `id`, but only while it can still carry a dial —
    /// a shim whose loopback listener has died is dropped here instead of being
    /// handed out. Without this, a path that died while the app was suspended
    /// stayed cached forever and every reconnect resolved to the same dead port
    /// ("Connection refused" on a server that is perfectly reachable).
    private func liveEndpoint(forPeer id: String) -> ResolvedEndpoint? {
        lock.lock()
        guard let live = liveShims[id] else { lock.unlock(); return nil }
        guard live.shim.isAlive else {
            liveShims[id] = nil
            lock.unlock()
            live.shim.stop()
            FatClientLog.log("p2p: peer \(id.prefix(8)) had a dead loopback shim "
                + "(127.0.0.1:\(live.shim.port)) — dropped, will re-establish")
            // Kick the transport the SAME way a path change does. A dead shim
            // (iOS reclaimed the loopback socket while suspended) leaves the
            // terminals' live-stream reads blocked with no timeout, and the
            // pooled SSH connection's isAlive (channel.isActive) still reads true
            // on the resulting half-open socket — so without this they'd sit on
            // the dead connection for the full 12s SO_RCVTIMEO before noticing
            // (the "terminals take ~12s to reconnect after a re-establish" bug).
            // Observers drop stale SSH connections and reconnect terminals now.
            NotificationCenter.default.post(name: .bromureP2PPathChanged, object: nil)
            return nil
        }
        let ep = ResolvedEndpoint(host: "127.0.0.1", port: live.shim.port,
                                  path: live.path, peerDeviceID: id)
        lock.unlock()
        return ep
    }

    /// Tear down a peer's path (call from the mirror controller's stop()).
    func closePeer(_ id: String) {
        lock.lock()
        let live = liveShims[id]
        liveShims[id] = nil
        lock.unlock()
        live?.shim.stop()
    }

    /// Drop EVERY cached peer path (loopback shim). The next dial to any peer
    /// re-establishes from scratch — used on a network change, when the old
    /// paths are bound to the vanished route and are dead.
    func resetPeerPaths() {
        lock.lock()
        let shims = liveShims
        liveShims.removeAll()
        relayHostRank = nil          // re-probe relays on the new path
        pathGeneration &+= 1         // invalidate any relay probe still in flight
        lastPathReset = Date()
        lock.unlock()
        for (_, live) in shims { live.shim.stop() }
        if !shims.isEmpty {
            FatClientLog.log("p2p: network changed — dropped \(shims.count) peer path(s) to re-establish")
        }
    }

    // MARK: Network-change detection

    /// Watch for network path changes (WiFi switch, VPN up/down, a new
    /// interface) and, on a meaningful one, drop stale peer paths and tell the
    /// app to reconnect — so a live session re-establishes in seconds instead of
    /// waiting out a dead socket's TCP timeout. Idempotent; started on the first
    /// peer dial and runs for the process lifetime (cheap).
#if canImport(Network)
    func startNetworkMonitor() {
        lock.lock()
        guard pathMonitor == nil else { lock.unlock(); return }
        let m = NWPathMonitor()
        pathMonitor = m
        lock.unlock()
        m.pathUpdateHandler = { [weak self] path in self?.handlePathUpdate(path) }
        m.start(queue: DispatchQueue(label: "io.bromure.p2p.pathmonitor"))
    }

    private func handlePathUpdate(_ path: NWPath) {
        // Signature = status + the REAL transport interfaces (wifi/cellular/
        // wired) only. VPN/tunnel interfaces (ipsec*, utun*, type .other) flap
        // constantly on a phone — a VPN reconnect or cellular-coexistence toggle
        // rewrote the raw interface list every few seconds (e.g.
        // `en0,ipsec6,ipsec6,pdp_ip0`), and keying on ALL names made each wiggle
        // drop EVERY live peer shim and force a full re-establish (grant + STUN +
        // candidate race), so every terminal open redid the whole P2P dance. The
        // peer paths don't ride the VPN (a direct-LAN shim uses wifi/wired; a
        // relay rides the same underlying transport), so ignore .other interfaces
        // and de-dupe. The handler fires repeatedly during a transition, so react
        // only when THIS signature changes and the path is usable again; the very
        // first update is the baseline, not a change.
        let transports = path.availableInterfaces
            .filter { $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet }
            .map(\.name)
        let sig = Self.pathSignature(status: "\(path.status)", transports: transports,
                                     addresses: Self.ipv4Addresses(of: Set(transports)))
        lock.lock()
        let changed = sig != lastPathSignature
        let hadBaseline = !lastPathSignature.isEmpty
        lastPathSignature = sig
        let ch = channel
        lock.unlock()
        guard path.status == .satisfied else { return }
        // Any usable update — a captive portal letting us through often
        // changes nothing in the signature — retries a signaling channel
        // that's down now, not after its backoff.
        ch?.reconnectNow()
        guard changed, hadBaseline else { return }
        FatClientLog.log("p2p: network path changed (\(sig)) — re-establishing")
        resetPeerPaths()
        // The signaling socket is bound to the old route too: a fresh one,
        // or the next establish sends its offer into a dead socket.
        ch?.recycle(force: true)
        NotificationCenter.default.post(name: .bromureP2PPathChanged, object: nil)
    }

#endif

    /// What identifies the network a path is on: its status, the real
    /// transport interfaces (no VPN/tunnel: they flap), and — so another
    /// Wi-Fi on the same en0 counts — the IPv4 address of the one the path
    /// prefers (`transports` in the path's order, preferred first). Not the
    /// gateways (a split-tunnel VPN rewrites them), not a standby link's
    /// address (a cellular refresh under live Wi-Fi), not IPv6 (privacy
    /// addresses rotate on their own): none of those is a new network.
    nonisolated static func pathSignature(status: String, transports: [String],
                                          addresses: [String]) -> String {
        let primary = transports.first.map { $0 + "=" }
        let own = primary.map { p in addresses.filter { $0.hasPrefix(p) } } ?? []
        return [status,
                Set(transports).sorted().joined(separator: ","),
                Set(own).sorted().joined(separator: ",")].joined(separator: "|")
    }

#if canImport(Network)
    /// The IPv4 addresses on these interfaces ("en0=192.168.1.20").
    nonisolated static func ipv4Addresses(of names: Set<String>) -> [String] {
        var out: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return out }
        defer { freeifaddrs(head) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard names.contains(name) else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            out.append("\(name)=\(String(cString: buf))")
        }
        return out
    }

#endif

    /// The signaling channel is back after an outage the path never showed
    /// (a captive portal opening up, a Wi-Fi that stopped carrying traffic):
    /// the peer paths died with it — re-establish them now rather than when
    /// a poll next fails. Not right after a path change, which already did.
    private func channelRecovered(after downFor: TimeInterval) {
        lock.lock()
        let recent = Date().timeIntervalSince(lastPathReset) < 15
        let peers = liveShims.count
        lock.unlock()
        guard !recent else { return }
        FatClientLog.log("p2p: signaling back after \(Int(downFor)) s — re-establishing \(peers) peer path(s)")
        resetPeerPaths()
        NotificationCenter.default.post(name: .bromureP2PPathChanged, object: nil)
    }

    private func establish(peerDeviceID: String, timeout: TimeInterval) async -> ResolvedEndpoint? {
        guard let id = currentIdentity(), let client = makeClient(id) else { return nil }
        guard let ch = ensureChannel(id) else { return nil }

        // 1. Authorize the connection (45s grant, both peers now parties).
        let grant: ConnectionGrant
        do {
            grant = try await client.requestConnection(bearer: id.bearer, targetDeviceId: peerDeviceID)
        } catch {
            FatClientLog.log("p2p: connection request failed: \(error)")
            return nil
        }

        let session = P2PSession(grant: grant, role: .dialer)
        lock.withLock { sessions[grant.id] = session }
        defer { lock.withLock { sessions[grant.id] = nil } }

        // 2. Offer (seq 1), immediately — the LAN fast path must not wait on
        // TURN round-trips.
        do {
            try await session.send(.offer, payload: P2PSignalPayload(note: "connect"), via: ch)
        } catch {
            FatClientLog.log("p2p: offer send failed: \(error)")
            ch.recycle()
            await reportComplete(client, id, connectionId: grant.id, report: .failed(stage: .signaling))
            return nil
        }

        // 3. Concurrently: mint this grant's TURN credentials and learn our
        // public address (STUN Binding over the relay's TCP port), then trickle
        // it as a srflx candidate. That IP is what the listener's relay
        // permission must cover — without it, no relay candidate comes back.
        Task.detached { [weak self] in
            guard let creds = await TurnRelayTransport.credentials(
                client: client, bearer: id.bearer, connectionId: grant.id) else {
                FatClientLog.log("p2p: turn-credentials unavailable — dialing direct only")
                return
            }
            FatClientLog.log("p2p: turn relays advertised: \(creds.urls.joined(separator: ", "))")
            let urls = await self?.orderedRelayURLs(creds.urls) ?? creds.urls
            // Asked of EVERY relay, nearest first: the listener allocates on
            // its own nearest, maybe on another continent, and a network with
            // several exits (carrier NAT pools, per-destination routing) is
            // seen there from another address — which the relay's permission
            // must cover, or it silently drops our connect.
            let stuns = TurnRelayTransport.stunEndpointsPerHost(urls)
            guard !stuns.isEmpty else { return }
            var sent = Set<String>()
            await withTaskGroup(of: (String, (ip: String, port: Int)?).self) { group in
                for stun in stuns {
                    group.addTask {
                        (stun.host, await Self.blocking(within: Self.stunBudget) {
                            TurnTCPClient.publicAddress(host: stun.host, port: stun.port, timeout: 4)
                        } ?? nil)
                    }
                }
                for await (host, pub) in group {
                    guard let pub else {
                        FatClientLog.log("p2p: STUN binding to \(host) failed")
                        continue
                    }
                    guard !sent.contains(pub.ip) else { continue }
                    FatClientLog.log("p2p: our public address (via \(host)) is \(pub.ip):\(pub.port)")
                    let srflx = P2PCandidate(kind: .srflx, proto: .tcp, ip: pub.ip, port: pub.port)
                    // Counted only once it went: a failed send leaves it for
                    // the next relay that sees the same exit.
                    do {
                        try await session.send(.candidate, payload: P2PSignalPayload(candidate: srflx), via: ch)
                        sent.insert(pub.ip)
                    } catch {
                        FatClientLog.log("p2p: sending our address \(pub.ip) failed: \(error)")
                    }
                }
            }
        }

        // 4. Dial candidates as they arrive — the answer's host bundle first,
        // then the trickled srflx-guess and relay (ranked last by prio, so a
        // direct path always wins when reachable). Re-consulting the session
        // until the deadline is what makes the late relay candidate usable.
        let t0 = Date()
        let deadline = Date().addingTimeInterval(timeout)
        var tried = Set<P2PCandidate>()
        // A relay refuses us until the listener's permission for our exit is
        // in — which can come after our first try (an address from a far
        // relay sent late, a CreatePermission the listener retries). A relay
        // candidate that didn't connect is dialed again every couple of
        // seconds, a few times, while the deadline allows.
        var relayTries: [P2PCandidate: (count: Int, last: Date)] = [:]
        var win: P2PDirectDialer.Win?
        while win == nil && Date() < deadline {
            var fresh = session.candidates.filter { !tried.contains($0) }
            if fresh.isEmpty {
                fresh = relayTries.filter {
                    $0.value.count < Self.relayRedials + 1 && Date().timeIntervalSince($0.value.last) >= 2
                }.map(\.key)
            }
            guard !fresh.isEmpty else {
                // Tight: the answer's host bundle usually lands within a few
                // signalling round-trips, and every poll interval spent asleep
                // is added latency on an otherwise instant LAN connect.
                try? await Task.sleep(nanoseconds: 50_000_000)
                continue
            }
            tried.formUnion(fresh)
            for c in fresh where c.kind == .relay {
                relayTries[c] = ((relayTries[c]?.count ?? 0) + 1, Date())
            }
            FatClientLog.log("p2p: peer candidates: " + fresh.map {
                "\($0.kind.rawValue) \($0.ip):\($0.port) prio=\($0.prio)" }.joined(separator: " | "))
            // Bound each batch. The dialer races the whole batch in parallel, so
            // a batch costs one connect timeout — not one per candidate — and
            // the trickled srflx/relay rungs get their turn promptly. The window
            // covers the dialer's impatient pass plus its patient retry; a batch
            // that connects returns as soon as it does, well inside this.
            let batchDeadline = min(deadline, Date().addingTimeInterval(4.5))
            let batch = fresh
            win = await Self.blocking {
                P2PDirectDialer.dial(candidates: batch, overallDeadline: batchDeadline)
            }
        }
        guard let win else {
            let stage: ConnectionReport.FailureStage = session.gotPeerFrame ? .ice : .signaling
            FatClientLog.log("p2p: no viable path to \(peerDeviceID.prefix(8)) "
                + "(\(tried.count) candidates tried)")
            // Not one frame back from the peer: our offer likely went out on a
            // signaling socket that's dead but still reads open (a half-open
            // TCP after a dropout). Every later attempt would vanish the same
            // way, so open a fresh one for the next.
            if Self.recyclesChannel(after: stage) { ch.recycle() }
            await reportComplete(client, id, connectionId: grant.id, report: .failed(stage: stage))
            return nil
        }
        Darwin.close(win.fd)   // the shim re-dials per SSH connection

        // 5. Stand up the loopback shim.
        guard let shim = P2PLoopbackShim(winner: win.candidate) else {
            await reportComplete(client, id, connectionId: grant.id, report: .failed(stage: .transport))
            return nil
        }
        lock.withLock { liveShims[peerDeviceID] = (shim, win.path) }

        // 6. Report the path/quality summary (first report wins, closes the
        // grant) — organizations only; a personal account records nothing.
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        await reportComplete(client, id, connectionId: grant.id,
                             report: .connected(pathKind: win.path.reportKind, timeToConnectedMs: ms))

        FatClientLog.log("p2p: peer \(peerDeviceID.prefix(8)) path=\(win.path.uiLabel) via \(win.candidate.ip):\(win.candidate.port) → 127.0.0.1:\(shim.port)")
        return ResolvedEndpoint(host: "127.0.0.1", port: shim.port, path: win.path, peerDeviceID: peerDeviceID)
    }
}

/// A continuation resumed by whichever comes first.
private final class P2POnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T?, Never>?
    init(_ c: CheckedContinuation<T?, Never>) { cont = c }
    func resume(_ v: T?) {
        let c: CheckedContinuation<T?, Never>? = lock.withLock { defer { cont = nil }; return cont }
        c?.resume(returning: v)
    }
}
