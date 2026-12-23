import CACLinuxShims
import Foundation
import SandboxEngine
import NIOCore
import NIOPosix

/// The shared SSH server's settings (macOS keeps them in UserDefaults under
/// `remoteAccess.*`): `<stateDir>/remote.json`.
// @port-skip linux-only: macOS stores these in UserDefaults
public struct RemoteSettings: Codable, Equatable, Sendable {
    public var enabled = false
    public var port = 2222
    public var bindAddress = "0.0.0.0"
    public var passwordAuth = true
    public var pubkeyAuth = true
    /// Password logins may use the account password (PAM), not only
    /// one-time enrollment codes. Off unless asked for.
    public var allowAccountPassword = false

    enum CodingKeys: String, CodingKey { case enabled, port, bindAddress, passwordAuth, pubkeyAuth, allowAccountPassword }

    // @port-skip linux-only: remote settings (files written before allowAccountPassword decode)
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 2222
        bindAddress = try c.decodeIfPresent(String.self, forKey: .bindAddress) ?? "0.0.0.0"
        passwordAuth = try c.decodeIfPresent(Bool.self, forKey: .passwordAuth) ?? true
        pubkeyAuth = try c.decodeIfPresent(Bool.self, forKey: .pubkeyAuth) ?? true
        allowAccountPassword = try c.decodeIfPresent(Bool.self, forKey: .allowAccountPassword) ?? false
    }

    // @port-skip linux-only: remote settings
    public init() {}

    // @port-skip linux-only: remote settings
    static func load(_ path: String) -> RemoteSettings {
        (try? JSONDecoder().decode(RemoteSettings.self, from: Data(contentsOf: URL(fileURLWithPath: path)))) ?? RemoteSettings()
    }

    // @port-skip linux-only: remote settings
    func save(_ path: String) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    // partial: from <state>/remote.json; no BROMURE_AC_REMOTE_PORT override
    // @port ACAppDelegate.remoteAccessConfig() h=d31f9b887f42b383 @d3ebbda2
    var serverConfig: RemoteAccessServer.Config {
        RemoteAccessServer.Config(port: port, bindAddress: bindAddress, passwordAuth: passwordAuth, pubkeyAuth: pubkeyAuth)
    }
}

// MARK: - The daemon's remote-access glue

extension Daemon {
    // @port-skip linux-only: Linux daemon layout
    var remoteSettingsPath: String { config.stateDir + "/remote.json" }

    /// Points the shared server at this daemon (control socket, guest subnet,
    /// forward resolvers) and starts it if enabled.
    // partial: sets RemoteAccessServer.shared.forwardResolver to relayFD
    // @port ACAppDelegate.installFatClientForwardResolver() h=3d9a5a09276a7b9d @d3ebbda2
    // partial: sets udpForwardResolver to relayFD with a "UDP" header
    // @port ACAppDelegate.installFatClientUDPForwardResolver() h=12ed8a784237f8eb @d3ebbda2
    // partial: sets browserMCPResolver to browserMCPFD
    // @port ACAppDelegate.installFatClientBrowserMCPResolver() h=23e78afaa6770533 @d3ebbda2
    func setUpRemoteAccess() async {
        // The shared code's ProfileStore() lives in the state dir, and the
        // shared server keeps `remote/` (host key, authorized_keys) beside its
        // control socket: <state>/control.sock links to the real socket, so
        // remote/ is the state dir's own and a pinned host key survives a
        // reboot. The runtime dir's remote/ (older daemons') points at it.
        ProfileStore.defaultRootDir = URL(fileURLWithPath: config.stateDir + "/profiles", isDirectory: true)
        Self.linkControlSocket(config)
        Self.linkRemoteDirectory(state: config.stateDir + "/remote", runtime: config.runtimeDir + "/remote")
        EnrollmentCodes.file.withLockedValue { $0 = config.stateDir + "/remote/enroll-codes" }
        BromureLinuxPaths.stateDir.withLockedValue { $0 = config.stateDir }
        // What Claude's auto-mode classifier is told the VMs run on.
        ClaudeAutoMode.host = .linuxServer
        let g = sw.dhcp.server.map(UInt32.init)
        let gw = g[0] << 24 | g[1] << 16 | g[2] << 8 | g[3]
        VMNetSwitch.shared.subnet = VmnetSubnet(gateway: gw, mask: 0xFFFF_FF00, poolEnd: gw & 0xFFFF_FF00 | 254)
        let resolverBox = WeakDaemon(self)
        await MainActor.run {
            RemoteAccessServer.shared.forwardResolver = { ip, port, completion in
                Task { completion(await resolverBox.daemon?.relayFD(ip: ip, header: "\(port)\n") ?? -1) }
            }
            RemoteAccessServer.shared.udpForwardResolver = { ip, completion in
                Task { completion(await resolverBox.daemon?.relayFD(ip: ip, header: "UDP\n") ?? -1) }
            }
            RemoteAccessServer.shared.browserMCPResolver = { vm, completion in
                Task { completion(await resolverBox.daemon?.browserMCPFD(vm: vm) ?? -1) }
            }
        }
        // Signed in to bromure.io: the account's devices' keys, whether this
        // daemon serves SSH itself or the multi-user gateway reads them.
        if P2PIdentity.current() != nil { await MainActor.run { LinuxAccountKeys.shared.start() } }
        let s = RemoteSettings.load(remoteSettingsPath)
        LinuxAccountPassword.allowPAM.withLockedValue { $0 = s.allowAccountPassword }
        defer { Task { await self.refreshP2PServing(); await self.watchP2PSettings() } }
        guard s.enabled else { return }
        do {
            try await MainActor.run { try RemoteAccessServer.shared.start(s.serverConfig) }
        } catch {
            FileHandle.standardError.write(Data("bromure-ac daemon: remote access not started: \(error)\n".utf8))
        }
    }

    /// The control socket where the shared code looks for it,
    /// ProfileStore().controlSocketURL: `<state>/control.sock`, a symlink to
    /// the real one (`<runtime>/control.sock`, or multi-user's
    /// /run/bromure-ac/sock/<user>.sock).
    // @port-skip linux-only: Linux daemon layout
    static func linkControlSocket(_ config: DaemonConfig) {
        #if os(Windows)
        // No symlink without privileges: the shared code is told the path.
        ProfileStore.controlSocketPathOverride = config.controlSocketPath
        return
        #endif
        let local = config.stateDir + "/control.sock"
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: local)) != config.controlSocketPath {
            unlink(local)
            try? FileManager.default.createSymbolicLink(atPath: local, withDestinationPath: config.controlSocketPath)
        }
    }

    // @port-skip linux-only: see setUpRemoteAccess
    static func linkRemoteDirectory(state: String, runtime: String) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try? fm.destinationOfSymbolicLink(atPath: runtime)) == state { return }
        #if os(Windows)
        // Already the junction (lstat reports one as a link): never removed,
        // as removing could reach through it into the state directory.
        var lst = stat()
        if lstat(runtime, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFLNK { return }
        #endif
        // A real directory left from before (keys made there): keep its
        // files unless the state dir has them already.
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: runtime, isDirectory: &isDir), isDir.boolValue {
            for f in (try? fm.contentsOfDirectory(atPath: runtime)) ?? [] where !fm.fileExists(atPath: state + "/" + f) {
                try? fm.moveItem(atPath: runtime + "/" + f, toPath: state + "/" + f)
            }
        }
        try? fm.removeItem(atPath: runtime)
        #if os(Windows)
        // A directory junction: Windows' unprivileged stand-in for a directory symlink.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: (ProcessInfo.processInfo.environment["ComSpec"] ?? #"C:\Windows\System32\cmd.exe"#))
        p.arguments = ["/c", "mklink", "/J", runtime.replacingOccurrences(of: "/", with: "\\"),
                       state.replacingOccurrences(of: "/", with: "\\")]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        #else
        try? fm.createSymbolicLink(atPath: runtime, withDestinationPath: state)
        #endif
    }

    /// `POST /remote/code {"minutes"?}`: a one-time enrollment code a fat
    /// client can log in with instead of the account password (Linux).
    // @port-skip linux-only: macOS enrolls with the Mac account password
    func remoteCode(_ body: JSONValue) -> ControlResponse {
        let minutes = body["minutes"]?.intValue(in: 1...60) ?? 10
        do {
            let code = try EnrollmentCodes.create(lifetime: .seconds(minutes * 60))
            return ControlResponse(200, ["code": .string(code), "minutes": .number(Double(minutes)), "user": .string(NSUserName())])
        } catch { return .error(500, readableError(error)) }
    }

    // MARK: the multi-user gateway's routes (it does auth and bytes; this
    // daemon, its user's, does the policy)

    /// `GET /remote/authorized-keys`: the account's key lines, for the
    /// gateway's public-key check.
    // @port-skip linux-only: multi-user gateway support
    func remoteAuthorizedKeys() async -> ControlResponse {
        let path = await MainActor.run { RemoteAccessServer.Paths.default.authKeys.path }
        let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        return ControlResponse(200, ["keys": .array(lines.map(JSONValue.string))])
    }

    /// `POST /remote/code/check {"code"}`: consumes a live enrollment code.
    /// Same answer shape for any code; whether the account exists is the
    /// gateway's to hide.
    // @port-skip linux-only: multi-user gateway support
    func remoteCodeCheck(_ body: JSONValue) -> ControlResponse {
        ControlResponse(200, ["ok": .bool(EnrollmentCodes.consume(body["code"]?.stringValue ?? ""))])
    }

    /// `POST /fatclient/browser-mcp {"vm"}`: the gateway's `browser-mcp`,
    /// through this daemon. The connection becomes the VM's browser-MCP
    /// stream (its agents relayed to the client); 404 when no VM of this
    /// user with that id is running.
    // @port-skip linux-only: multi-user gateway support (macOS resolves browser-mcp in-process)
    func fatclientBrowserMCP(_ body: JSONValue) async -> ControlResponse {
        guard let vm = body["vm"]?.stringValue else { return .error(400, "Missing 'vm'") }
        let fd = await browserMCPFD(vm: vm)
        guard fd >= 0 else { return .error(404, "No running VM \(vm)") }
        return .streaming { client in await Self.pump(client, fd) }
    }

    /// `POST /fatclient/forward {"ip", "port" | "udp": true}`: the gateway's
    /// `forward` / `forward-udp`, through this daemon. The connection becomes
    /// the stream to the guest's loopback relay; 404 when no running VM of
    /// this user has that address.
    // @port-skip linux-only: multi-user gateway support (macOS resolves forwards in-process)
    func fatclientForward(_ body: JSONValue) async -> ControlResponse {
        guard let ip = body["ip"]?.stringValue else { return .error(400, "Missing 'ip'") }
        let header: String
        if body["udp"] == .bool(true) { header = "UDP\n" }
        else if let p = body["port"]?.numberValue, p > 0, p < 65536 { header = "\(Int(p))\n" }
        else { return .error(400, "Missing 'port' (or 'udp': true)") }
        let fd = await relayFD(ip: ip, header: header)
        guard fd >= 0 else { return .error(404, "No running VM at \(ip)") }
        // Counted while open: a sign-in VM's teardown waits for its
        // callback relay to drain (hasActiveLoopbackRelays).
        activeRelays[ip, default: 0] += 1
        return .streaming { [weak self] client in
            await Self.pump(client, fd)
            await self?.relayEnded(ip)
        }
    }

    /// Bytes both ways between a control stream and `fd` until both sides
    /// are done; each side's end half-closes the other.
    // @port-skip linux-only: multi-user gateway support
    static func pump(_ client: ControlStream, _ fd: Int32) async {
        let conn: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            conn = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .withConnectedSocket(fd) { ch in
                    ch.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: ch,
                            configuration: .init(isOutboundHalfClosureEnabled: true))
                    }
                }
        } catch {
            close(fd)
            return
        }
        try? await conn.executeThenClose { inbound, outbound in
            await withTaskGroup(of: Void.self) { g in
                g.addTask {
                    for await b in client.inbound { try? await outbound.write(b) }
                    outbound.finish()
                }
                g.addTask {
                    do { for try await b in inbound { try await client.write(b) } } catch {}
                    // The guest's side is over (its VM turned off, for one):
                    // the client hears it, or it keeps a dead channel and
                    // never opens the next one.
                    try? await client.finish()
                }
            }
        }
    }

    /// `GET /remote`: what macOS's remoteAccessStatus returns.
    // @port ACAppDelegate.remoteAccessStatus() h=aacf5ac759996383 @419a8ef59
    // partial: host:port computed inline (primaryIPv4 for 0.0.0.0)
    // @port ACAppDelegate.remoteReachableAddress() h=29612ab5962d0e1c @d3ebbda2
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onRemoteStatus h=c16c88e244aefab5 @d3ebbda2
    func remoteStatus() async -> ControlResponse {
        let s = RemoteSettings.load(remoteSettingsPath)
        let (running, fp, keys, keysProblem) = await MainActor.run {
            (RemoteAccessServer.shared.isRunning, RemoteAccessServer.shared.hostKeyFingerprint(),
             RemoteAccessServer.shared.listAuthorizedKeys(), RemoteAccessServer.shared.authorizedKeysProblem)
        }
        let user = NSUserName()
        let host = s.bindAddress == "0.0.0.0" ? (Self.primaryIPv4() ?? "<this-host-ip>") : s.bindAddress
        return ControlResponse(200, [
            "enabled": .bool(s.enabled), "running": .bool(running), "port": .number(Double(s.port)),
            "bindAddress": .string(s.bindAddress), "passwordAuth": .bool(s.passwordAuth), "pubkeyAuth": .bool(s.pubkeyAuth),
            "allowAccountPassword": .bool(s.allowAccountPassword),
            "fingerprint": .string(fp ?? "(not generated yet)"), "user": .string(user),
            "connect": .string("ssh -p \(s.port) \(user)@\(host)"),
            "authorizedKeys": .array(keys.map { ["type": .string($0.type), "comment": .string($0.comment),
                                                 "fingerprint": .string($0.fingerprint)] }),
            // Why the list may be empty when it isn't: authorized_keys unreadable.
            "authorizedKeysProblem": .string(keysProblem ?? ""),
            // The fat-client E2E's generated login, by name only (its
            // password is only ever in POST /remote/test-login's reply).
            "testLoginUser": .string(RemoteTestLogin.shared.current?.user ?? ""),
            "testLoginKeys": .array(RemoteTestLogin.shared.keyFingerprints.map { .string($0) }),
            // A multi-user server: the gateway is the front door, P2P the admin's switch.
            "multiUser": .bool(config.multiUser),
            "p2p": .bool(config.multiUser ? P2PSettings.load().enabled : s.enabled),
        ])
    }

    /// Why `POST /remote` is refused on a multi-user server.
    // @port-skip linux-only: multi-user gateway support
    static let multiUserRemoteRefusal = "This is a multi-user server: remote access goes through its gateway "
        + "(bromure-gw, run by the admin), not an SSH server of yours. Nothing to enable: sign in with "
        + "`bromure-ac account sign-in` and the Bromure apps on your account reach you. "
        + "The admin turns P2P on or off with `bromure-ac admin p2p`."

    /// `POST /remote/test-login` mints, `DELETE` ends, the fat-client E2E
    /// suite's generated SSH login (RemoteTestLogin): a random name and
    /// password this server's SSH front door accepts besides its own
    /// logins. Only when the daemon runs with BROMURE_DEBUG_CLAUDE (the
    /// control socket is its owner's already); the password is in the reply.
    /// Not on a multi-user server: its front door is the gateway, whose
    /// logins are the accounts' (a test signs in with `admin code` there).
    // partial: a single-user server's front door only (a multi-user server's gateway has its own logins: refused there)
    // @port ACAutomationServer.route(fd: Int32, method: String, path: String, bodyJSON: [String:Any], acceptGzip: Bool, stateDelta: Bool, testLoginUser: String?) / case ("POST", "/remote/test-login"), ("DELETE", "/remote/test-login"): h=2d90455a4770b603 @419a8ef59
    func remoteTestLogin(_ method: String) async -> ControlResponse {
        guard ProcessInfo.processInfo.environment["BROMURE_DEBUG_CLAUDE"] != nil else {
            return .error(403, "Test logins need BROMURE_DEBUG_CLAUDE and the local control socket")
        }
        guard !config.multiUser else {
            return .error(409, "A multi-user server's logins are its gateway's: sign a test in with `bromure-ac admin code`")
        }
        if method == "DELETE" {
            RemoteTestLogin.shared.clear()
            return ControlResponse(200, ["ok": true])
        }
        let c = RemoteTestLogin.shared.mint()
        guard case .object(var body) = await remoteStatus().body else { return .error(503, "unavailable") }
        body["user"] = .string(c.user)
        body["password"] = .string(c.password)
        body.removeValue(forKey: "connect")
        return ControlResponse(200, .object(body))
    }

    /// `POST /remote`: port, bindAddress, passwordAuth, pubkeyAuth, enabled.
    // partial: no P2P advertising, no "no base image yet" refusal (the SSH server is independent of the image here); refused on a multi-user server (its gateway is the front door)
    // @port ACAppDelegate.remoteAccessApply(_: [String:Any]) h=2077c15e46900d13 @1d74379cb
    // partial: enabled=false stops the server; P2P serving follows refreshP2PServing
    // @port ACAppDelegate.stopRemoteAccess() h=c8dee5fec42c01b8 @d3ebbda2
    // partial: no cloudflared, no install guard
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onRemoteApply h=db216bf359983302 @d3ebbda2
    func remoteApply(_ spec: JSONValue) async -> ControlResponse {
        // A multi-user server's front door is its gateway (bromure-gw, on
        // the port this would bind): nothing of a user's to enable.
        if config.multiUser { return .error(409, Self.multiUserRemoteRefusal) }
        var s = RemoteSettings.load(remoteSettingsPath)
        if let p = spec["port"]?.numberValue {
            guard p > 0, p < 65536 else { return .error(400, "port must be in 1..65535") }
            guard p >= 1024 else { return .error(400, "port must be ≥ 1024 (non-root can't bind privileged ports)") }
            s.port = Int(p)
        }
        if let b = spec["bindAddress"]?.stringValue, !b.isEmpty { s.bindAddress = b }
        if case .bool(let v)? = spec["passwordAuth"] { s.passwordAuth = v }
        if case .bool(let v)? = spec["pubkeyAuth"] { s.pubkeyAuth = v }
        if case .bool(let v)? = spec["allowAccountPassword"] { s.allowAccountPassword = v }
        if case .bool(let enabled)? = spec["enabled"] {
            guard s.passwordAuth || s.pubkeyAuth else { return .error(400, "Enable at least one of password / public-key auth.") }
            s.enabled = enabled
        }
        do { try s.save(remoteSettingsPath) } catch { return .error(500, readableError(error)) }
        LinuxAccountPassword.allowPAM.withLockedValue { $0 = s.allowAccountPassword }
        let cfg = s.serverConfig, enabled = s.enabled
        do {
            try await MainActor.run {
                if enabled { try RemoteAccessServer.shared.start(cfg) } else { RemoteAccessServer.shared.stop() }
            }
        } catch { return .error(400, readableError(error)) }
        // The broker follows the front door (and a port change).
        await refreshP2PServing()
        return await remoteStatus()
    }

    /// `POST /remote/keys {"key": "<openssh public key line>"}`. Over the
    /// E2E test login, the key is the test login's: in memory, under its
    /// name only, gone with it (RemoteTestLogin), never in authorized_keys.
    // @port ACAppDelegate.remoteAccessAddKey(_: String) h=9d3ad0a2961c4ba1 @7dd92fdf
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onRemoteAddKey h=d568325e283a1266 @d3ebbda2
    func remoteAddKey(_ body: JSONValue, testLoginUser: String? = nil) async -> ControlResponse {
        let key = body["key"]?.stringValue ?? ""
        if let testLoginUser {
            guard let fp = RemoteTestLogin.shared.addKey(key, user: testLoginUser) else {
                return .error(400, "Not a key for the current test login")
            }
            return ControlResponse(200, ["ok": true, "fingerprint": .string(fp), "testLogin": true])
        }
        do {
            let fp = try await MainActor.run { () throws -> String in
                try RemoteAccessServer.shared.addAuthorizedKey(key)
                return RemoteAccessServer.shared.listAuthorizedKeys().last?.fingerprint ?? "ok"
            }
            return ControlResponse(200, ["ok": true, "fingerprint": .string(fp)])
        } catch { return .error(400, readableError(error)) }
    }

    /// `DELETE /remote/keys/{fingerprint|comment}`.
    // @port ACAppDelegate.remoteAccessRemoveKey(_: String) h=5684b894512fbf80 @7dd92fdf
    // @port ACAppDelegate.wireAutomationCallbacks(into: ACAutomationServer) / server.onRemoteRemoveKey h=471c869350b5e586 @d3ebbda2
    func remoteRemoveKey(_ selector: String) async -> ControlResponse {
        do {
            try await MainActor.run { try RemoteAccessServer.shared.removeAuthorizedKey(selector) }
            return ControlResponse(200, ["ok": true])
        } catch { return .error(400, readableError(error)) }
    }

    /// A fat client's `browser-mcp` channel for VM `vm` (its id, any case):
    /// the VM's browser bridge takes one end of a socketpair and relays its
    /// agents over it; the SSH channel gets the other.
    // @port ACAppDelegate.resolveBrowserMCP(vm: String, completion: @escaping@Sendable(Int32)->Void) h=2551198a14f37e59 @7dd92fdf
    func browserMCPFD(vm: String) async -> Int32 {
        guard let l = live.first(where: { $0.key.caseInsensitiveCompare(vm) == .orderedSame })?.value,
              let browser = l.browser else {
            FatClientLog.log("browser-mcp-resolver: no running VM with a browser MCP: \(vm)")
            return -1
        }
        var sp: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &sp) == 0 else { return -1 }
        await MainActor.run { [browser, fd = sp[0]] in browser.attachRemote(fd: fd) }
        FatClientLog.log("browser-mcp-resolver: \(vm) attached")
        return sp[1]
    }

    /// A stream to the guest loopback relay (vsock 5010) of the VM leased
    /// `ip` (or one relaying to it: relayVM), `header` already sent: what a
    /// fat client's forward rides on. -1 when no running VM has or reaches it.
    // partial: TCP and UDP share it
    // @port ACAppDelegate.resolveFatClientForward(ip: String, port: Int, completion: @escaping@Sendable(Int32)->Void) h=52e22521fc27c675 @7dd92fdf
    // @port ACAppDelegate.resolveFatClientForwardUDP(ip: String, completion: @escaping@Sendable(Int32)->Void) h=9665f79520e2f22d @7dd92fdf
    func relayFD(ip: String, header: String) async -> Int32 {
        // A VM's own address: its agent dials its own loopback. Any other
        // address on the VM network (a MetalLB / VM-scoped LoadBalancer IP):
        // relayed through a VM that can reach it, which dials it itself.
        let running = registry.records.filter { $0.state == .running && live[$0.id] != nil }
        let owner = running.first { sw.dhcp.leasedIP(for: $0.mac) == ip }
        var relay = owner
        var header = header
        if owner == nil, Self.isGuestAddress(ip, cidr: Self.workspaceSubnet.withLockedValue { $0 }, gateway: vmnetGateway) {
            let ranges: [(cluster: String, range: String)] = await MainActor.run {
                (SessionStores.shared?.kube.clusters ?? []).compactMap { c in c.metallbRange.map { (c.id.uuidString, $0) } }
            }
            // Only workspaces and cluster machines relay (as macOS's live
            // sessions): never a sign-in, rescue or attached VM.
            let relays = running.filter { $0.registration != true && $0.rescueFor == nil && ($0.kube != nil || !$0.managed) }
            relay = Self.relayVM(forVMNetIP: ip, running: relays, ranges: ranges)
            header = header == "UDP\n" ? "UDP \(ip)\n" : "\(ip):" + header
        }
        guard let rec = relay, let l = live[rec.id] else {
            FatClientLog.log("forward-resolver: no running VM at or reaching \(ip)")
            return -1
        }
        let fd = await l.config.dialGuest(port: 5010)
        guard fd >= 0 else { FatClientLog.log("forward-resolver: dial \(ip) vsock 5010 failed (\(-fd))"); return -1 }
        let ok = header.utf8CString.withUnsafeBufferPointer { b in write(fd, b.baseAddress, b.count - 1) == b.count - 1 }
        guard ok else { close(fd); return -1 }
        relayOpened[ip] = Date()
        return fd
    }

    /// The VM that relays to an address on the VM network no VM owns: a node
    /// of the cluster whose LoadBalancer range holds it (kube-proxy there
    /// answers for MetalLB and VM-scoped Services), else any cluster node,
    /// else any running VM: each reaches the whole subnet, which the host
    /// can't dial itself.
    // partial: the subnet check is the caller's (relayFD)
    // @port ACAppDelegate.relayVM(forVMNetIP: String) h=32b91a53cfae52ce @d3ebbda2
    nonisolated static func relayVM(forVMNetIP ip: String, running: [VMRecord],
                                    ranges: [(cluster: String, range: String)]) -> VMRecord? {
        guard let v = VMNetSwitch.parseIPv4(ip) else { return nil }
        let nodes = running.filter { $0.kube != nil }
        for (cluster, r) in ranges {
            let ends = r.split(separator: "-").compactMap { VMNetSwitch.parseIPv4(String($0)) }
            guard ends.count == 2, ends[0] <= ends[1], (ends[0]...ends[1]).contains(v) else { continue }
            if let n = nodes.first(where: { $0.kube?.caseInsensitiveCompare(cluster) == .orderedSame }) { return n }
        }
        return nodes.first ?? running.first
    }

    /// Whether `ip` is a guest's address in `cidr` (a.b.c.d/n): in it, and
    /// not its network, broadcast or gateway address (macOS: VmnetSubnet.containsGuest).
    // @port-skip linux-only: the VM network's subnet check (macOS: VMNetSwitch.subnet.containsGuest)
    nonisolated static func isGuestAddress(_ ip: String, cidr: String, gateway: String) -> Bool {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let base = VMNetSwitch.parseIPv4(String(parts[0])), let bits = Int(parts[1]),
              (0...32).contains(bits), let v = VMNetSwitch.parseIPv4(ip) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - UInt32(bits))
        let network = base & mask
        guard v & mask == network else { return false }
        return v != network && v != network | ~mask && v != VMNetSwitch.parseIPv4(gateway)
    }

    /// A /fatclient/forward relay closed.
    // @port-skip linux-only: LoopbackCallbackForwarder.activeRelays' count, over /fatclient/forward
    func relayEnded(_ ip: String) {
        let n = (activeRelays[ip] ?? 1) - 1
        activeRelays[ip] = n > 0 ? n : nil
    }



    /// The host's address on its default route (the `connect` hint).
    // partial: the default-route address (UDP connect trick), not en0-preferred getifaddrs
    // @port HostNetwork.static primaryIPv4() h=7be3bf00f2ba2858 @beb3be9f
    static func primaryIPv4() -> String? {
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(53).bigEndian
        a.sin_addr.s_addr = inet_addr("192.0.2.1")      // TEST-NET: connect() sends nothing
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok else { return nil }
        var local = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        var buf = [CChar](repeating: 0, count: 16)
        guard inet_ntop(AF_INET, &local.sin_addr, &buf, 16) != nil else { return nil }
        return String(cString: buf)
    }
}

/// Resolvers outlive nothing: they reach the daemon weakly.
// @port-skip linux-only: plumbing
final class WeakDaemon: Sendable {
    nonisolated(unsafe) weak var daemon: Daemon?
    // @port-skip linux-only: plumbing
    init(_ d: Daemon) { daemon = d }
}
