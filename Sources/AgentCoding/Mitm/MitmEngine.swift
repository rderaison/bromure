import Foundation
@preconcurrency import Virtualization
import SandboxEngine

/// Process-lifetime MITM coordinator. Owns the CA, the cert cache,
/// the token swap maps, and the ssh-agent keystore. ACAppDelegate
/// builds one at app launch, and registers the per-VM listeners
/// against it whenever a session opens.
@MainActor
public final class MitmEngine {
    public let ca: BromureCA
    public let certCache: CertCache
    public let swapper: TokenSwapper
    /// Host-owned shared Claude subscription credential + the bogus-key
    /// registry the proxy consults. One per process, shared by every session.
    public let claudeSubscriptionStore: ClaudeSubscriptionStore
    /// Serializes Claude OAuth refresh so concurrent VMs share one refresh.
    public let claudeRefresher: ClaudeSubscriptionRefresher
    /// Codex / ChatGPT counterparts of the Claude subscription store + refresher.
    public let codexSubscriptionStore: CodexSubscriptionStore
    public let codexRefresher: CodexSubscriptionRefresher
    /// Grok (xAI) counterparts.
    public let grokSubscriptionStore: GrokSubscriptionStore
    public let grokRefresher: GrokSubscriptionRefresher
    /// Kimi (Moonshot) counterparts.
    public let kimiSubscriptionStore: KimiSubscriptionStore
    /// Sign-ins the proxy is answering itself (SignInCapture.swift).
    let signInCaptures = SignInCaptureRegistry()
    public let kimiRefresher: KimiSubscriptionRefresher
    /// Writes the managed provider + model list into a Kimi record that
    /// registration didn't capture one for (KimiProvisioning.swift).
    public let kimiProvisioner: KimiProvisioner
    /// Nous Portal (Hermes Agent) counterparts.
    public let nousSubscriptionStore: NousSubscriptionStore
    public let nousRefresher: NousSubscriptionRefresher
    public let sshAgent: SSHAgentServer
    public let awsCreds: AWSCredentialServer
    /// Strips the (intentionally invalid) signature on AWS-bound
    /// requests and re-signs with material that lives only on the host.
    /// See `AWSResigner` for the threat model.
    public let awsResigner: AWSResigner
    /// Rewrites the responses of calls that issue a credential; see
    /// `CredentialMint`. The app sets its `sink` to save what it mints.
    public let credentialMinter: CredentialMinter
    public let consent: ConsentBroker
    /// Per-profile, per-scope consent for the `.promptOnWrite`
    /// guardrails mode. Lives alongside the credential `consent`
    /// broker but uses a different decision set (Allow once / 15 min /
    /// session / Don't allow) tailored to "should this write fire?".
    public let guardrailsBroker: GuardrailsConsentBroker
    /// Per-profile, per-scope consent for supply-chain policy
    /// prompts (lockfile-pinned bypass, per-package overrides).
    public let supplyChainBroker: SupplyChainConsentBroker
    /// Process-wide OSV (osv.dev) client. Caches lookups across all
    /// profiles so a popular package + version answered once is
    /// cheap thereafter.
    public let osvClient: OSVClient
    /// Same for socket.dev. The API key is per-profile, so calls
    /// look it up off the SupplyChainPolicy at request time.
    public let socketClient: SocketDevClient
    /// `(ecosystem, name, version) → publishedAt` map populated as
    /// metadata responses flow through. Used by the artifact-fetch
    /// backstop (don't allow pinned-too-fresh tarball requests).
    public let publishTimeCache: PublishTimeCache
    public let traceStore: TraceStore
    /// Per-profile, per-host SecIdentity table for upstream client-cert
    /// auth (Kubernetes API servers, internal mTLS APIs, etc.). The
    /// proxy's URLSession delegate looks up here when an upstream
    /// challenge comes in.
    public let clientIdentities = ClientIdentityRegistry()
    /// Per-profile, per-host CA the proxy must trust when reaching
    /// the upstream API server. Used by the HTTPProxy URLSession
    /// delegate's serverTrust handler.
    public let clusterCAs = ClusterCATrustRegistry()
    /// Owner of the exec-credential poller tasks. One Task per
    /// kubeconfig entry; cancelled in `unregister(profileID:)`.
    public let execPoller = ExecCredentialPoller()
    /// Owner of the 1Password `op://` refresh loops (one per profile), which
    /// re-resolve op-sourced credentials every 120 s and update the swap map
    /// in place. Cancelled in `unregister(profileID:)`.
    public let opRefresher = OnePasswordRefresher()
    /// The exec contexts the poller runs per workspace, so a live refresh
    /// can keep their fakes (`KubeconfigMaterializer.materialize(reusingExec:)`).
    private var kubeExecContexts: [UUID: [KubeconfigMaterializer.ExecContext]] = [:]
    public func kubeExecContexts(for profileID: UUID) -> [KubeconfigMaterializer.ExecContext] {
        kubeExecContexts[profileID] ?? []
    }

    /// Per-profile trace level + session id, set by ACAppDelegate at
    /// session launch. The HTTPProxy connection looks these up to
    /// decide whether to record + capture bodies. Lock-protected
    /// (rather than @MainActor) because the proxy hot path runs on
    /// a detached Task — `MainActor.assumeIsolated` would trap there.
    public typealias SessionTrace = TraceSession
    private let sessionTraceLock = NSLock()
    nonisolated(unsafe) private var sessionTraces: [UUID: SessionTrace] = [:]

    public nonisolated func setSessionTrace(_ trace: SessionTrace, for profileID: UUID) {
        sessionTraceLock.lock(); defer { sessionTraceLock.unlock() }
        sessionTraces[profileID] = trace
    }
    public nonisolated func sessionTrace(for profileID: UUID) -> SessionTrace? {
        sessionTraceLock.lock(); defer { sessionTraceLock.unlock() }
        return sessionTraces[profileID]
    }
    public nonisolated func clearSessionTrace(for profileID: UUID) {
        sessionTraceLock.lock(); defer { sessionTraceLock.unlock() }
        sessionTraces.removeValue(forKey: profileID)
    }

    // Per-profile "Guardrails" guard config (host-side destructive-verb removal).
    // Lock-protected like sessionTraces so the proxy hot path reads it without
    // an actor hop.
    private let guardrailsLock = NSLock()
    nonisolated(unsafe) private var guardrailsConfigs: [UUID: GuardrailsConfig] = [:]

    public nonisolated func setGuardrailsConfig(_ config: GuardrailsConfig, for profileID: UUID) {
        guardrailsLock.lock()
        let prior = guardrailsConfigs[profileID]?.egressPolicy
        guardrailsConfigs[profileID] = config
        UnmanagedCredentialGuard.shared.setEnabled(config.strictCredentials, for: profileID)
        guardrailsLock.unlock()
        // The firewall is live: a connection the new rules deny is cut now,
        // not left running until it ends on its own (the proxy route never
        // crosses the switch, which re-checks the transparent route per
        // frame). Every call re-checks — also the expiry pass, which arrives
        // here once a timed rule lapses. The registry also arms its own
        // timer at the policy's soonest expiry, so a timed rule's end cuts
        // its connections at that instant whether or not the host's sweep
        // saves (and re-pushes) the switched-off rule.
        if prior != config.egressPolicy { EgressReportDeduper.shared.reset(profileID: profileID) }
        EgressConnectionRegistry.shared.applyPolicy(profileID: profileID, policy: config.egressPolicy)
    }
    // Brokered Postgres / MySQL servers per workspace (the database proxy),
    // and the sessions open under them.
    nonisolated let wireRegistry = WireSessionRegistry()

    /// Set the workspace's brokered database servers, and have the switch
    /// divert their ports to the proxy. Open sessions whose credential
    /// changed or went are cut (see `WireSessionRegistry.setRoutes`).
    public nonisolated func setWireDatabases(_ routes: [WireDatabaseRoute], for profileID: UUID) {
        wireRegistry.setRoutes(routes, for: profileID)
        VMNetSwitch.shared.setProfileInterceptPorts(
            Set(routes.map { UInt16(truncatingIfNeeded: $0.port) }), for: profileID)
    }
    public nonisolated func wireDatabases(for profileID: UUID) -> [WireDatabaseRoute] {
        wireRegistry.routes(for: profileID)
    }

    public nonisolated func guardrailsConfig(for profileID: UUID) -> GuardrailsConfig? {
        guardrailsLock.lock(); defer { guardrailsLock.unlock() }
        return guardrailsConfigs[profileID]
    }
    public nonisolated func clearGuardrailsConfig(for profileID: UUID) {
        guardrailsLock.lock()
        guardrailsConfigs.removeValue(forKey: profileID)
        UnmanagedCredentialGuard.shared.setEnabled(false, for: profileID)
        UnmanagedCredentialGuard.shared.reset(profileID: profileID)
        guardrailsLock.unlock()
        EgressConnectionRegistry.shared.forget(profileID: profileID)
    }

    // Same shape for supply-chain policy. Looked up per-request
    // on the proxy hot path; lock-guarded so the host can update
    // it live (profile editor save) without an actor hop.
    private let supplyChainLock = NSLock()
    nonisolated(unsafe) private var supplyChainPolicies: [UUID: SupplyChainPolicy] = [:]

    public nonisolated func setSupplyChainPolicy(_ policy: SupplyChainPolicy, for profileID: UUID) {
        supplyChainLock.lock()
        let prior = supplyChainPolicies[profileID]
        supplyChainPolicies[profileID] = policy
        supplyChainLock.unlock()
        // Emit a one-line summary every time the proxy sees a *new*
        // or *changed* policy, so the user has a visible confirmation
        // in the log that their toggles actually landed. Cheap; only
        // fires on session start and live profile saves.
        if prior != policy {
            var bits: [String] = []
            if policy.ageGateEnabled { bits.append("age-gate=\(policy.ageGateDays)d") }
            if policy.osvEnabled { bits.append("osv=\(policy.osvSeverity.rawValue)") }
            if policy.socketActive {
                var sk: [String] = []
                if policy.socketBlockCompromised { sk.append("compromised") }
                if policy.socketBlockCVE { sk.append("cve=\(policy.socketCVESeverity.rawValue)") }
                bits.append("socket.dev=\(sk.joined(separator: "+"))")
            } else if policy.packageFilter == .socketDev, !policy.socketAPIKey.isEmpty {
                bits.append("socket.dev=key-set-but-no-toggle")
            }
            if policy.depiActive {
                bits.append("depi=npm→\(DepiRegistry.host)")
            } else if policy.packageFilter == .depi {
                bits.append("depi=selected-but-no-key")
            }
            if policy.stripInstallScripts { bits.append("strip-scripts") }
            let summary = bits.isEmpty ? "off" : bits.joined(separator: " ")
            SupplyChainLog.shared.record(
                "[supply-chain] policy engaged for \(profileID.uuidString.prefix(8)): \(summary)")
        }
    }
    public nonisolated func supplyChainPolicy(for profileID: UUID) -> SupplyChainPolicy? {
        supplyChainLock.lock(); defer { supplyChainLock.unlock() }
        return supplyChainPolicies[profileID]
    }
    public nonisolated func clearSupplyChainPolicy(for profileID: UUID) {
        supplyChainLock.lock(); defer { supplyChainLock.unlock() }
        supplyChainPolicies.removeValue(forKey: profileID)
    }

    private let promptInjectionLock = NSLock()
    nonisolated(unsafe) private var promptInjectionPolicies: [UUID: PromptInjectionPolicy] = [:]

    public nonisolated func setPromptInjectionPolicy(_ policy: PromptInjectionPolicy, for profileID: UUID) {
        promptInjectionLock.lock()
        let prior = promptInjectionPolicies[profileID]
        promptInjectionPolicies[profileID] = policy
        promptInjectionLock.unlock()
        if prior != policy {
            var bits: [String] = []
            if policy.detectSourceInjection { bits.append("source") }
            if policy.detectRulesInjection { bits.append("rules") }
            let what = bits.isEmpty ? "off" : bits.joined(separator: "+") + " → \(policy.onDetection.rawValue)"
            SupplyChainLog.shared.record(
                "[prompt-injection] policy engaged for \(profileID.uuidString.prefix(8)): \(what)")
        }
    }
    public nonisolated func promptInjectionPolicy(for profileID: UUID) -> PromptInjectionPolicy? {
        promptInjectionLock.lock(); defer { promptInjectionLock.unlock() }
        return promptInjectionPolicies[profileID]
    }
    public nonisolated func clearPromptInjectionPolicy(for profileID: UUID) {
        promptInjectionLock.lock(); defer { promptInjectionLock.unlock() }
        promptInjectionPolicies.removeValue(forKey: profileID)
    }

    private let piiLock = NSLock()
    nonisolated(unsafe) private var piiPolicies: [UUID: PIIPolicy] = [:]

    public nonisolated func setPIIPolicy(_ policy: PIIPolicy, for profileID: UUID) {
        piiLock.lock()
        let prior = piiPolicies[profileID]
        piiPolicies[profileID] = policy
        piiLock.unlock()
        if prior != policy {
            SupplyChainLog.shared.record(
                "[pii] protection \(policy.isActive ? "on" : "off") for \(profileID.uuidString.prefix(8))")
        }
    }
    public nonisolated func piiPolicy(for profileID: UUID) -> PIIPolicy? {
        piiLock.lock(); defer { piiLock.unlock() }
        return piiPolicies[profileID]
    }

    // MARK: - Fusion engaged state
    //
    // Per-profile runtime flag for whether Fusion is currently engaged.
    // Written from the @MainActor UI (the title-bar lightning toggle and
    // session launch) and read from the proxy's non-MainActor hot path,
    // so it lives behind a lock rather than on the UI's @Observable model.
    private let fusionLock = NSLock()
    nonisolated(unsafe) private var fusionEngagedFlags: [UUID: Bool] = [:]

    public nonisolated func setFusionEngaged(_ engaged: Bool, for profileID: UUID) {
        fusionLock.lock()
        let prior = fusionEngagedFlags[profileID]
        fusionEngagedFlags[profileID] = engaged
        fusionLock.unlock()
        if prior != engaged {
            SupplyChainLog.shared.record(
                "[fusion] \(engaged ? "engaged" : "disengaged") for \(profileID.uuidString.prefix(8))")
        }
    }
    public nonisolated func fusionEngaged(for profileID: UUID) -> Bool {
        fusionLock.lock(); defer { fusionLock.unlock() }
        return fusionEngagedFlags[profileID] ?? false
    }
    public nonisolated func clearFusionEngaged(for profileID: UUID) {
        fusionLock.lock(); defer { fusionLock.unlock() }
        fusionEngagedFlags.removeValue(forKey: profileID)
    }

    /// Per-profile Fusion config (legs + judge + auth modes), pushed at session
    /// launch. Read by the proxy's `fusionConfigProvider` on the hot path.
    nonisolated(unsafe) private var fusionConfigs: [UUID: Fusion.Config] = [:]
    nonisolated func setFusionConfig(_ config: Fusion.Config?, for profileID: UUID) {
        fusionLock.lock(); defer { fusionLock.unlock() }
        fusionConfigs[profileID] = config
    }
    nonisolated func fusionConfig(for profileID: UUID) -> Fusion.Config? {
        fusionLock.lock(); defer { fusionLock.unlock() }
        return fusionConfigs[profileID]
    }
    nonisolated func clearFusionConfig(for profileID: UUID) {
        fusionLock.lock(); defer { fusionLock.unlock() }
        fusionConfigs.removeValue(forKey: profileID)
    }

    /// Per-profile LLM routing context (Cloud/Local/Hybrid + hybrid policy
    /// engine). Pushed at session launch and on `vm routing` changes; read
    /// by the proxy's `routingProvider` on the hot path. Same lock + same
    /// MainActor-write / hot-path-read rationale as Fusion above.
    nonisolated(unsafe) private var routingContexts: [UUID: LLMRoutingContext] = [:]

    public nonisolated func setRouting(_ routing: Profile.Routing,
                                       modelLabel: String,
                                       localCloudHosts: Set<String> = [],
                                       for profileID: UUID) {
        // A new snapshot, never the old one changed in place: the proxy's
        // hot path holds contexts outside the lock.
        let context = LLMRoutingContext(routing: routing, localModelLabel: modelLabel,
                                        localCloudHosts: localCloudHosts)
        fusionLock.lock()
        routingContexts[profileID] = context
        fusionLock.unlock()
        SupplyChainLog.shared.record(
            "[routing] \(routing.rawValue) for \(profileID.uuidString.prefix(8))")
    }

    nonisolated func routingContext(for profileID: UUID) -> LLMRoutingContext? {
        fusionLock.lock(); defer { fusionLock.unlock() }
        return routingContexts[profileID]
    }

    public nonisolated func clearRouting(for profileID: UUID) {
        fusionLock.lock(); defer { fusionLock.unlock() }
        routingContexts.removeValue(forKey: profileID)
    }

    /// Per-install 32-byte salt for deriving fake tokens from real
    /// ones via HKDF. Generated once, persisted under app support so
    /// a given real key always maps to the same fake on this Mac —
    /// otherwise Claude Code (and probably others) detect the rotating
    /// identity on every session and re-prompt the user.
    public let fakeTokenSalt: Data

    /// Vsock port the in-VM bridge connects to for HTTPS proxy.
    public static let httpsVsockPort: UInt32 = 8443
    /// Vsock port the in-VM bridge connects to for the ssh-agent.
    public static let sshAgentVsockPort: UInt32 = 8444
    /// Vsock port the in-VM AWS credential_process helper connects to.
    /// Host pushes a SDK-format JSON payload per connection.
    public static let awsCredsVsockPort: UInt32 = 8445
    /// Vsock port the in-VM bridge connects to reach the local inference
    /// engine (Path 1, §2.2). Spliced to 127.0.0.1:<enginePort> on host.
    public static let inferenceVsockPort: UInt32 = 8446

    /// Per-VM listener delegates kept alive so they aren't GC'd while
    /// the VM is running. Keyed by profile UUID.
    private var listenerHolders: [UUID: ListenerHolder] = [:]

    /// One spawned ssh-agent PER WORKSPACE, created on first use at
    /// session launch and killed when the session tears down. Each owns
    /// only that profile's bromure key plus the keys the user imported
    /// into that profile; it is the sole back-end for that profile's
    /// in-VM agent socket.
    ///
    /// Per-workspace rather than per-app because an ssh-agent signs for
    /// anything it holds without regard to who is asking: with one
    /// shared agent, workspace A's agent socket could list and sign with
    /// workspace B's keys.
    private var sshAgents: [UUID: PrivateSSHAgent] = [:]
    private let sshAgentLock = NSLock()

    public init() throws {
        let supportDir = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first!.appendingPathComponent("BromureAC", isDirectory: true)
        let caDir = supportDir.appendingPathComponent("ca", isDirectory: true)
        self.ca = try BromureCA.loadOrCreate(at: caDir)
        self.certCache = CertCache(ca: ca)
        // Construct the consent broker first — every cred-vending
        // server takes a reference to it.
        let broker = ConsentBroker()
        self.consent = broker
        self.guardrailsBroker = GuardrailsConsentBroker()
        self.supplyChainBroker = SupplyChainConsentBroker()
        self.osvClient = OSVClient()
        self.socketClient = SocketDevClient()
        self.publishTimeCache = PublishTimeCache()
        self.swapper = TokenSwapper(consent: broker)
        let claudeStore = ClaudeSubscriptionStore()
        self.claudeSubscriptionStore = claudeStore
        self.claudeRefresher = ClaudeSubscriptionRefresher(store: claudeStore)
        let codexStore = CodexSubscriptionStore()
        self.codexSubscriptionStore = codexStore
        self.codexRefresher = CodexSubscriptionRefresher(store: codexStore)
        let grokStore = GrokSubscriptionStore()
        self.grokSubscriptionStore = grokStore
        self.grokRefresher = GrokSubscriptionRefresher(store: grokStore)
        let kimiStore = KimiSubscriptionStore()
        self.kimiSubscriptionStore = kimiStore
        self.kimiRefresher = KimiSubscriptionRefresher(store: kimiStore)
        self.kimiProvisioner = KimiProvisioner(store: kimiStore, refresher: self.kimiRefresher)
        let nousStore = NousSubscriptionStore()
        self.nousSubscriptionStore = nousStore
        self.nousRefresher = NousSubscriptionRefresher(store: nousStore)
        self.sshAgent = SSHAgentServer(consent: broker)
        self.awsCreds = AWSCredentialServer(consent: broker)
        self.awsResigner = AWSResigner(credServer: awsCreds)
        self.traceStore = TraceStore()
        // Kill stale agents from prior runs that crashed before their
        // terminate() could fire. Once, here, before any workspace agent
        // exists — the sweep can't distinguish our live agents from
        // orphans, so it must never run again after this point.
        PrivateSSHAgent.reapOrphans()

        // Per-install salt for fake-token derivation. Stored alongside
        // the CA. Wiping the file rotates every fake on this Mac.
        let saltURL = supportDir.appendingPathComponent("fake-salt.bin")
        if let existing = try? Data(contentsOf: saltURL), existing.count == 32 {
            self.fakeTokenSalt = existing
        } else {
            let fresh = Data(randomBytes(32))
            try? FileManager.default.createDirectory(
                at: supportDir, withIntermediateDirectories: true)
            try fresh.write(to: saltURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: saltURL.path)
            self.fakeTokenSalt = fresh
        }
        self.credentialMinter = CredentialMinter(salt: fakeTokenSalt, swapper: swapper, awsCreds: awsCreds)
    }

    /// Wire vsock listeners on the VM's socket device. Call once per
    /// session right after `vm.start()` (but before traffic flows).
    /// Releases on `unregister(profileID:)` or VM teardown.
    public func register(socketDevice: VZVirtioSocketDevice, profileID: UUID) {
        // Wire the proxy's static prompt-injection policy hook to this engine.
        // Set every register (cheap, idempotent); routes by the profile id the
        // proxy passes, so one closure serves all connections.
        HTTPMitmConnection.promptInjectionPolicyProvider = { [weak self] pid in
            self?.promptInjectionPolicy(for: pid)
        }
        HTTPMitmConnection.piiPolicyProvider = { [weak self] pid in
            self?.piiPolicy(for: pid)
        }
        // Same idea for Fusion: one closure routes by profile id and lets
        // the proxy ask "is Fusion engaged for this session right now?".
        HTTPMitmConnection.fusionEngagedProvider = { [weak self] pid in
            self?.fusionEngaged(for: pid) ?? false
        }
        HTTPMitmConnection.fusionConfigProvider = { [weak self] pid in
            self?.fusionConfig(for: pid)
        }
        HTTPMitmConnection.routingProvider = { [weak self] pid in
            self?.routingContext(for: pid)
        }
        // Claude subscription auth: one closure lets the proxy reach the shared
        // store (bogus-key lookup) + refresher (live access token).
        HTTPMitmConnection.credentialMinterProvider = { [weak self] in self?.credentialMinter }
        HTTPMitmConnection.claudeSubscriptionProvider = { [weak self] in
            guard let self else { return nil }
            return (self.claudeSubscriptionStore, self.claudeRefresher)
        }
        HTTPMitmConnection.codexSubscriptionProvider = { [weak self] in
            guard let self else { return nil }
            return (self.codexSubscriptionStore, self.codexRefresher)
        }
        HTTPMitmConnection.signInCaptureProvider = { [weak self] pid in
            self?.signInCaptures.capture(for: pid)
        }
        HTTPMitmConnection.grokSubscriptionProvider = { [weak self] in
            guard let self else { return nil }
            return (self.grokSubscriptionStore, self.grokRefresher)
        }
        HTTPMitmConnection.kimiSubscriptionProvider = { [weak self] in
            guard let self else { return nil }
            return (self.kimiSubscriptionStore, self.kimiRefresher)
        }
        HTTPMitmConnection.nousSubscriptionProvider = { [weak self] in
            guard let self else { return nil }
            return (self.nousSubscriptionStore, self.nousRefresher)
        }
        let holder = ListenerHolder(
            profileID: profileID,
            certCache: certCache,
            swapper: swapper,
            sshAgent: sshAgent,
            awsCreds: awsCreds,
            awsResigner: awsResigner,
            traceStore: traceStore,
            clientIdentities: clientIdentities,
            clusterCAs: clusterCAs,
            consent: consent,
            guardrailsBroker: guardrailsBroker,
            supplyChainBroker: supplyChainBroker,
            osvClient: osvClient,
            socketClient: socketClient,
            publishTimeCache: publishTimeCache,
            // The provider runs from a detached Task on the proxy's
            // hot path. `sessionTrace(for:)` is now nonisolated +
            // lock-protected so this is just a hash lookup behind a
            // mutex — no actor hop required.
            sessionTraceProvider: { [weak self] in
                self?.sessionTrace(for: profileID)
            },
            guardrailsProvider: { [weak self] in
                self?.guardrailsConfig(for: profileID)
            },
            supplyChainProvider: { [weak self] in
                self?.supplyChainPolicy(for: profileID)
            }
        )
        socketDevice.setSocketListener(holder.httpListener,
                                       forPort: Self.httpsVsockPort)
        socketDevice.setSocketListener(holder.sshListener,
                                       forPort: Self.sshAgentVsockPort)
        socketDevice.setSocketListener(holder.awsListener,
                                       forPort: Self.awsCredsVsockPort)
        socketDevice.setSocketListener(holder.inferenceListener,
                                       forPort: Self.inferenceVsockPort)
        listenerHolders[profileID] = holder
    }

    /// Why a connection to a server on a brokered database's port that isn't
    /// that database is refused, nil to relay it raw. Strict credential mode
    /// relays an uninspected stream only on an OpenShell `tls: skip`.
    nonisolated static func unmatchedDatabaseRefusal(policy: EgressPolicy?, strict: Bool, ip: UInt32?,
                                                     names: [String], port: Int,
                                                     identity: OpenShellPolicy.BinaryIdentity?) -> String? {
        let verdict = policy?.verdict(ip: ip, hostnames: names, proto: .tcp,
                                      port: UInt16(truncatingIfNeeded: port), identity: identity) ?? .allow
        switch verdict {
        case .deny: return "refused by the firewall"
        case .splice: return nil
        case .allow, .mitm: return strict ? "strict credentials: it can't be inspected" : nil
        }
    }

    /// Accept a transparently-intercepted TCP flow (from `SwitchMitmForwarder`).
    /// `appFD` is the guest side of a socketpair carrying the raw TLS stream;
    /// there is no CONNECT, so the destination is recovered by peeking the
    /// ClientHello's SNI. Passthrough (no-MiTM) hosts — the built-in pinners plus
    /// the operator's Preferences list — and non-TLS/unparseable flows are
    /// spliced raw (fail open); everything else is MiTM'd through the identical
    /// per-profile policy chain as the vsock path. Takes ownership of `appFD`.
    @available(macOS, deprecated: 10.15)
    public nonisolated func acceptTransparentFlow(appFD: Int32, profileID: UUID, destIP: String, destPort: Int,
                                                  srcPort: Int = 0) {
        // Off the cooperative pool: the connection blocks on its sockets.
        MitmTasks.spawn { [weak self] in
            guard let self else { close(appFD); return }
            // A quarantined workspace's flows go nowhere (a passthrough splice
            // included; one open when it starts is cut by its own registration).
            if WorkspaceQuarantine.shared.contains(profileID) { close(appFD); return }

            // A frame the guest addressed to loopback / link-local reaches
            // the switch only if it was forged; never dial the Mac's own.
            if let ip = OpenShellPolicy.IPAddress(destIP), UpstreamPinning.isAlwaysBlocked(ip) {
                SupplyChainLog.shared.record(
                    "[firewall] ✗ deny tcp \(destIP):\(destPort) — always-blocked address (\(profileID.uuidString.prefix(8)))")
                close(appFD); return
            }

            // Strict sandbox: ask the guest's root attestor which executable
            // opened this connection (by its source port), before any policy
            // decision. No answer = no identity = only provider rules apply.
            var identity: OpenShellPolicy.BinaryIdentity?
            if self.guardrailsConfig(for: profileID)?.egressPolicy?.enforceBinaries == true, srcPort > 0 {
                identity = await BinaryIdentityService.shared.identity(
                    profileID: profileID, sport: UInt16(truncatingIfNeeded: srcPort),
                    dst: destIP, dport: UInt16(truncatingIfNeeded: destPort))
            }

            // A brokered Postgres / MySQL server: the database proxy signs in
            // with the real password. Decided before any peek — both
            // protocols would stall or misread behind a TLS ClientHello peek.
            let dbRoutes = self.wireDatabases(for: profileID).filter { $0.port == destPort }
            if !dbRoutes.isEmpty {
                let matched = WireDatabaseRoute.matching(
                    dbRoutes, destIP: destIP, destPort: destPort,
                    snoopedNames: VMNetSwitch.shared.hostnames(forIP: destIP),
                    resolve: { host, port in UpstreamPinning.resolve(host, port: port).map { "\($0)" } })
                if matched.isEmpty {
                    // Another server on a database port: it goes out
                    // untouched if the firewall lets it. The switch left that
                    // to us, as for every intercepted port.
                    let config = self.guardrailsConfig(for: profileID)
                    if let reason = Self.unmatchedDatabaseRefusal(
                        policy: config?.egressPolicy, strict: config?.strictCredentials ?? false,
                        ip: EgressPolicy.parseIPv4Address(destIP), names: VMNetSwitch.shared.hostnames(forIP: destIP),
                        port: destPort, identity: identity) {
                        if EgressReportDeduper.shared.shouldReport(profileID: profileID, host: destIP,
                                                                   port: destPort, denied: true, exe: identity?.exe) {
                            SupplyChainLog.shared.record(
                                "[firewall] ✗ deny tcp \(destIP):\(destPort) — \(reason) (\(profileID.uuidString.prefix(8)))")
                            BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall",
                                eventData: ["action": .string("deny"), "proto": .string("tcp"),
                                            "host": .string(destIP), "port": .int(destPort), "layer": .string("l4"),
                                            "dst_ip": .string(destIP), "exe": .of(identity?.exe),
                                            "reason": .string(reason), "by_policy": .bool(true)])
                        }
                        close(appFD); return
                    }
                    MitmPassthrough.splice(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
                } else {
                    await DBWireProxy(context: self.wireProxyContext(profileID: profileID, identity: identity),
                                      routes: matched).run(appFD: appFD)
                }
                return
            }

            // Plain HTTP (:80) — no TLS. Peek the Host header to identify the
            // destination (the switch has no SNI for cleartext), apply the egress
            // policy, then MiTM as cleartext (or splice on passthrough / non-HTTP).
            let destAddr = EgressPolicy.parseIPv4Address(destIP)
            // An OpenShell L7 endpoint on another port: the switch diverted it
            // here, and cleartext HTTP on it gets the same treatment as :80.
            var plainHTTP = destPort == 80
            var tlsPeek: TLSClientHello.Result?
            if !plainHTTP,
               self.guardrailsConfig(for: profileID)?.egressPolicy?.inspectedPorts
                   .contains(UInt16(truncatingIfNeeded: destPort)) == true {
                let d = TLSClientHello.peek(fd: appFD)
                if case .notTLS = d { plainHTTP = true } else { tlsPeek = d }
            }
            if plainHTTP {
                let peeked = Self.peekHTTPHost(fd: appFD)
                let host = peeked ?? destIP
                BinaryIdentityService.shared.noteHost(identity, profileID: profileID, host: peeked, port: destPort)
                let strict80 = self.guardrailsConfig(for: profileID)?.strictCredentials ?? false
                var shouldSplice = !strict80 && PassthroughList.current().matches(host)
                // `policy.local` on its reserved address: the advisor, answered
                // by the proxy (no egress decision, never forwarded).
                let advisor = destIP == EgressPolicy.advisorAddressString && host == OpenShellAdvisor.host
                if !advisor, let policy = self.guardrailsConfig(for: profileID)?.egressPolicy {
                    // pf rules keep their name-only check here; OpenShell also
                    // needs the address (allowed_ips, private-range guard).
                    let os = policy.openShell != nil
                    switch policy.verdict(ip: os ? destAddr : nil,
                                          hostnames: os ? (peeked.map { [$0] } ?? []) : [host], proto: .tcp,
                                          port: UInt16(truncatingIfNeeded: destPort), identity: identity) {
                    case .deny:
                        if EgressReportDeduper.shared.shouldReport(profileID: profileID, host: host,
                                                                   port: destPort, denied: true, exe: identity?.exe) {
                        SupplyChainLog.shared.record(
                            "[firewall] ✗ deny tcp \(host):\(destPort) (\(profileID.uuidString.prefix(8)))")
                        BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall",
                            eventData: ["action": .string("deny"), "proto": .string("tcp"),
                                        "host": .string(host), "port": .int(destPort), "layer": .string("l4"),
                                        "dst_ip": .string(destIP), "exe": .of(identity?.exe),
                                        "rule": .of(policy.firstMatch(ip: nil, hostnames: [host], proto: .tcp,
                                                                      port: UInt16(truncatingIfNeeded: destPort))?.text),
                                        "reason": .of(identity.flatMap {
                                            policy.identityDenialReason(hostnames: peeked.map { [$0] } ?? [], ip: destAddr,
                                                                        port: UInt16(truncatingIfNeeded: destPort), exe: $0.exe)
                                        }),
                                        "by_policy": .bool(true)])
                        }
                        close(appFD); return
                    case .mitm:   shouldSplice = false
                    case .splice: shouldSplice = true
                    case .allow:  break
                    }
                }
                if shouldSplice {
                    MitmPassthrough.splice(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
                } else {
                    await self.makeConnection(fd: appFD, profileID: profileID, identity: identity)
                        .runTransparentHTTP(host: host, port: destPort)
                }
                return
            }

            let decision = tlsPeek ?? TLSClientHello.peek(fd: appFD)
            // Strict credential mode inspects every flow: no passthrough list.
            let strict = self.guardrailsConfig(for: profileID)?.strictCredentials ?? false
            let passthrough = strict ? PassthroughList.none : PassthroughList.current()
            let host: String
            var shouldSplice: Bool
            switch decision {
            case .sni(let s):
                host = s
                shouldSplice = passthrough.matches(s)          // pinned / operator-listed
            case .noSNI:
                host = destIP                                  // MiTM with an IP-literal leaf
                shouldSplice = false
            case .notTLS, .needMoreData:
                host = destIP
                shouldSplice = true                            // fail open — not our protocol
            }

            // Egress firewall by SNI hostname (the authoritative check for TLS,
            // and the fallback for hostnames the switch couldn't DNS-resolve at
            // L4). deny → close; a `web` rule → force MiTM over passthrough.
            // An OpenShell policy also decides SNI-less and non-TLS flows (by
            // destination address) instead of letting them fail open: its rules
            // are default-deny, and the switch deferred these flows to us.
            let sniHost: String? = { if case .sni(let s) = decision { return s }; return nil }()
            BinaryIdentityService.shared.noteHost(identity, profileID: profileID, host: sniHost, port: destPort)
            if let policy = self.guardrailsConfig(for: profileID)?.egressPolicy,
               sniHost != nil || policy.openShell != nil {
                switch policy.verdict(ip: policy.openShell != nil ? destAddr : nil,
                                      hostnames: sniHost.map { [$0] } ?? [], proto: .tcp,
                                      port: UInt16(truncatingIfNeeded: destPort), identity: identity) {
                case .deny:
                    let label = sniHost ?? destIP
                    if EgressReportDeduper.shared.shouldReport(profileID: profileID, host: label,
                                                               port: destPort, denied: true, exe: identity?.exe) {
                    SupplyChainLog.shared.record(
                        "[firewall] ✗ deny tcp \(label):\(destPort) (\(profileID.uuidString.prefix(8)))")
                    BACEventEmitter.shared.emitDetached(profileID: profileID, eventType: "egress.firewall",
                        eventData: ["action": .string("deny"), "proto": .string("tcp"),
                                    "host": .string(label), "port": .int(destPort), "layer": .string("sni"),
                                    "dst_ip": .string(destIP), "exe": .of(identity?.exe),
                                    "rule": .of(policy.firstMatch(ip: nil, hostnames: sniHost.map { [$0] } ?? [],
                                                                  proto: .tcp,
                                                                  port: UInt16(truncatingIfNeeded: destPort))?.text),
                                    // Allowed but not for this program (binaries enforced): which
                                    // rule, which program -- not "default policy".
                                    "reason": .of(identity.flatMap {
                                        policy.identityDenialReason(hostnames: sniHost.map { [$0] } ?? [], ip: destAddr,
                                                                    port: UInt16(truncatingIfNeeded: destPort), exe: $0.exe)
                                    }),
                                    "by_policy": .bool(true)])
                    }
                    close(appFD); return
                case .mitm:   shouldSplice = false              // `web` rule / inspected endpoint overrides passthrough
                case .splice: shouldSplice = true               // OpenShell `tls: skip`
                case .allow:  break
                }
            }

            if shouldSplice {
                // Strict credential mode can't vouch for an uninspected
                // non-TLS stream on an HTTP(S) port; only an explicit OpenShell
                // `tls: skip` endpoint is relayed raw.
                if strict, sniHost == nil {
                    SupplyChainLog.shared.record(
                        "[firewall] ✗ deny uninspectable tcp \(destIP):\(destPort) — strict credentials (\(profileID.uuidString.prefix(8)))")
                    close(appFD); return
                }
                MitmPassthrough.splice(appFD: appFD, destIP: destIP, destPort: destPort, profileID: profileID)
                return
            }

            let conn = self.makeConnection(fd: appFD, profileID: profileID, identity: identity)
            await conn.runTransparentTLS(host: host, port: destPort)
        }
    }

    /// Build a MITM connection wired to this engine's per-profile policy chain.
    /// Shared by the TLS (:443) and cleartext (:80) transparent paths.
    private nonisolated func makeConnection(fd: Int32, profileID: UUID,
                                            identity: OpenShellPolicy.BinaryIdentity? = nil) -> HTTPMitmConnection {
        let conn = HTTPMitmConnection(
            fd: fd,
            profileID: profileID,
            certCache: self.certCache,
            swapper: self.swapper,
            awsResigner: self.awsResigner,
            traceStore: self.traceStore,
            clientIdentities: self.clientIdentities,
            clusterCAs: self.clusterCAs,
            consent: self.consent,
            guardrailsBroker: self.guardrailsBroker,
            supplyChainBroker: self.supplyChainBroker,
            osvClient: self.osvClient,
            socketClient: self.socketClient,
            publishTimeCache: self.publishTimeCache,
            sessionTraceProvider: { [weak self] in self?.sessionTrace(for: profileID) },
            guardrailsProvider: { [weak self] in self?.guardrailsConfig(for: profileID) },
            supplyChainProvider: { [weak self] in self?.supplyChainPolicy(for: profileID) }
        )
        conn.binaryIdentity = identity
        return conn
    }

    /// MSG_PEEK the start of a plain-HTTP request and extract the destination
    /// host from an absolute-form request target or the `Host:` header, without
    /// consuming the bytes (the connection re-reads them). nil if it doesn't look
    /// like HTTP or carries no host — the caller then falls back to the dest IP.
    /// The host as every decision sees it: lowercased, trailing dots gone
    /// (`policy.local.` is the advisor).
    nonisolated static func peekHTTPHost(fd: Int32) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, 4096, Int32(MSG_PEEK)) }
        guard n > 0, let text = String(bytes: buf.prefix(n), encoding: .isoLatin1),
              let firstLineEnd = text.range(of: "\r\n") else { return nil }
        let parts = text[..<firstLineEnd.lowerBound].split(separator: " ")
        guard parts.count >= 3, parts[2].hasPrefix("HTTP/") else { return nil }   // looks like HTTP?
        // absolute-form target: METHOD http://host[:port]/path HTTP/1.1
        let target = String(parts[1])
        if let schemeSep = target.range(of: "://") {
            let hostPart = target[schemeSep.upperBound...].prefix { $0 != "/" }
            let host = EgressPolicy.normalizedHost(hostPart.split(separator: ":").first.map(String.init) ?? String(hostPart))
            if !host.isEmpty { return host }
        }
        // origin-form: pull the Host header.
        for line in text.split(separator: "\r\n") where line.lowercased().hasPrefix("host:") {
            let v = line.dropFirst("host:".count).trimmingCharacters(in: .whitespaces)
            let host = EgressPolicy.normalizedHost(v.split(separator: ":").first.map(String.init) ?? v)
            if !host.isEmpty { return host }
        }
        return nil
    }

    /// This workspace's ssh-agent socket, spawning the agent on first
    /// use. nil only if ssh-agent itself failed to start — never another
    /// workspace's socket.
    public func sshAgentSocket(for profileID: UUID) -> String? {
        sshAgentLock.lock(); defer { sshAgentLock.unlock() }
        if let existing = sshAgents[profileID] { return existing.socketPath }
        do {
            // 8 hex chars keeps the socket path inside sun_path's 104 bytes.
            let label = String(profileID.uuidString.replacingOccurrences(of: "-", with: "")
                .prefix(8)).lowercased()
            let agent = try PrivateSSHAgent(label: label)
            sshAgents[profileID] = agent
            HostAgentClient.register(socketPath: agent.socketPath, for: profileID)
            return agent.socketPath
        } catch {
            let short = profileID.uuidString.prefix(8)
            FileHandle.standardError.write(Data(
                "[mitm] ssh-agent spawn failed for profile \(short): \(error)\n".utf8))
            return nil
        }
    }

    /// Kill one workspace's agent — its keys exist only in that process,
    /// so this is what makes them unreachable at session end.
    public func terminateSSHAgent(for profileID: UUID) {
        sshAgentLock.lock()
        let agent = sshAgents.removeValue(forKey: profileID)
        sshAgentLock.unlock()
        HostAgentClient.unregister(profileID: profileID)
        agent?.terminate()
    }

    /// App quit / signal teardown: every workspace's agent at once.
    public func terminateAllSSHAgents() {
        sshAgentLock.lock()
        let all = sshAgents
        sshAgents.removeAll()
        sshAgentLock.unlock()
        for (pid, agent) in all {
            HostAgentClient.unregister(profileID: pid)
            agent.terminate()
        }
    }

    /// Hand the proxy what a workspace's kubeconfigs need on the wire: the
    /// real client identities (upstream mTLS), each cluster's own CA (the
    /// only anchor its API server is checked against), and the exec-plugin
    /// pollers. Replaces whatever the workspace had, so an entry added,
    /// edited or removed while the VM runs takes effect at once.
    ///
    /// The launch path did all of this and the live credential refresh only
    /// the token swaps: a kubeconfig imported into a running workspace got
    /// its YAML and fakes but no CA ("signed by a CA the host running
    /// Bromure AC does not trust") and no client certificate.
    public func applyKubeMaterial(_ mat: KubeconfigMaterializer.Materialized, profileID: UUID) {
        kubeExecContexts[profileID] = mat.execContexts.isEmpty ? nil : mat.execContexts
        Self.applyKubeMaterial(mat, profileID: profileID, identities: clientIdentities,
                               clusterCAs: clusterCAs, poller: execPoller, swapper: swapper)
    }

    static func applyKubeMaterial(_ mat: KubeconfigMaterializer.Materialized, profileID: UUID,
                                  identities: ClientIdentityRegistry, clusterCAs: ClusterCATrustRegistry,
                                  poller: ExecCredentialPoller, swapper: TokenSwapper) {
        // Each registry swapped in one locked step: a handshake on the
        // proxy's queue never sees the workspace cleared mid-rebuild.
        // Each imported client certificate made into its SecIdentity here,
        // once per apply (launch and live refresh alike); one that doesn't
        // convert is left out, as the materializer used to leave it out.
        identities.replaceAll(mat.clientIdentities.compactMap { spec in
            guard let identity = KubeconfigMaterializer.makeSecIdentity(certPEM: spec.certPEM, keyPEM: spec.keyPEM) else {
                return nil
            }
            return (host: spec.host, entry: .init(identity: identity, consentCredentialID: spec.consentCredentialID,
                                                  consentDisplayName: spec.consentDisplayName))
        }, for: profileID)
        clusterCAs.replaceAll(mat.clusterCAs.map { (pem: $0.caPEM, host: $0.host) }, for: profileID)
        // Unchanged contexts keep their poller (no second run of the same
        // plugin racing the first); changed ones restart, removed ones stop.
        poller.sync(mat.execContexts, profileID: profileID, swapper: swapper)
    }

    public func unregister(profileID: UUID) {
        listenerHolders.removeValue(forKey: profileID)
        // Kill this workspace's signing oracle along with its key maps.
        terminateSSHAgent(for: profileID)
        clearGuardrailsConfig(for: profileID)
        setWireDatabases([], for: profileID)
        clearSupplyChainPolicy(for: profileID)
        clearFusionEngaged(for: profileID)
        clearRouting(for: profileID)
        swapper.clearMap(for: profileID)
        sshAgent.clearKeys(for: profileID)
        sshAgent.clearImportedKeyApprovals(for: profileID)
        sshAgent.clearHostAgentKeys(for: profileID)
        awsCreds.clearCredentials(for: profileID)
        clientIdentities.clearAll(for: profileID)
        clusterCAs.clearAll(for: profileID)
        execPoller.stopAll(profileID: profileID)
        kubeExecContexts[profileID] = nil
        opRefresher.stop(profileID: profileID)
        // Drop any consent grants the user issued during this session
        // — "Allow for the rest of the session" must not survive a
        // window close. Detached so we don't block the @MainActor
        // teardown path on the actor hop.
        let broker = consent
        Task.detached { await broker.revokeAll(profileID: profileID) }
        Task.detached { await broker.clearProfileName(for: profileID) }
        // Same lifetime rules for guardrails consent: session-scope
        // "Allow until the session ends" grants must not survive a
        // window close.
        let gBroker = guardrailsBroker
        Task.detached { await gBroker.revokeAll(profileID: profileID) }
        Task.detached { await gBroker.clearProfileName(for: profileID) }
        let scBroker = supplyChainBroker
        Task.detached { await scBroker.revokeAll(profileID: profileID) }
        Task.detached { await scBroker.clearProfileName(for: profileID) }
    }
}

/// Holds the listener delegates for a single VM. Owning the
/// delegates outside of the VM keeps them alive across the
/// connection lifetime.
private final class ListenerHolder {
    let profileID: UUID
    let httpDelegate: HTTPListenerDelegate
    let sshDelegate: SSHListenerDelegate
    let awsDelegate: AWSCredsListenerDelegate
    let inferenceDelegate: InferenceListenerDelegate
    let httpListener: VZVirtioSocketListener
    let sshListener: VZVirtioSocketListener
    let awsListener: VZVirtioSocketListener
    let inferenceListener: VZVirtioSocketListener

    init(profileID: UUID,
         certCache: CertCache,
         swapper: TokenSwapper,
         sshAgent: SSHAgentServer,
         awsCreds: AWSCredentialServer,
         awsResigner: AWSResigner,
         traceStore: TraceStore,
         clientIdentities: ClientIdentityRegistry,
         clusterCAs: ClusterCATrustRegistry,
         consent: ConsentBroker,
         guardrailsBroker: GuardrailsConsentBroker,
         supplyChainBroker: SupplyChainConsentBroker,
         osvClient: OSVClient,
         socketClient: SocketDevClient,
         publishTimeCache: PublishTimeCache,
         sessionTraceProvider: @escaping @Sendable () -> MitmEngine.SessionTrace?,
         guardrailsProvider: @escaping @Sendable () -> GuardrailsConfig?,
         supplyChainProvider: @escaping @Sendable () -> SupplyChainPolicy?)
    {
        self.profileID = profileID
        self.httpDelegate = HTTPListenerDelegate(
            profileID: profileID,
            certCache: certCache,
            swapper: swapper,
            awsResigner: awsResigner,
            traceStore: traceStore,
            clientIdentities: clientIdentities,
            clusterCAs: clusterCAs,
            consent: consent,
            guardrailsBroker: guardrailsBroker,
            supplyChainBroker: supplyChainBroker,
            osvClient: osvClient,
            socketClient: socketClient,
            publishTimeCache: publishTimeCache,
            sessionTraceProvider: sessionTraceProvider,
            guardrailsProvider: guardrailsProvider,
            supplyChainProvider: supplyChainProvider)
        self.sshDelegate = SSHListenerDelegate(
            profileID: profileID, sshAgent: sshAgent)
        self.awsDelegate = AWSCredsListenerDelegate(
            profileID: profileID, awsCreds: awsCreds)
        self.inferenceDelegate = InferenceListenerDelegate(profileID: profileID)

        self.httpListener = VZVirtioSocketListener()
        self.httpListener.delegate = httpDelegate

        self.sshListener = VZVirtioSocketListener()
        self.sshListener.delegate = sshDelegate

        self.awsListener = VZVirtioSocketListener()
        self.awsListener.delegate = awsDelegate

        self.inferenceListener = VZVirtioSocketListener()
        self.inferenceListener.delegate = inferenceDelegate
    }
}

private final class HTTPListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let profileID: UUID
    let certCache: CertCache
    let swapper: TokenSwapper
    let awsResigner: AWSResigner
    let traceStore: TraceStore
    let clientIdentities: ClientIdentityRegistry
    let clusterCAs: ClusterCATrustRegistry
    let consent: ConsentBroker
    let guardrailsBroker: GuardrailsConsentBroker
    let supplyChainBroker: SupplyChainConsentBroker
    let osvClient: OSVClient
    let socketClient: SocketDevClient
    let publishTimeCache: PublishTimeCache
    let sessionTraceProvider: @Sendable () -> MitmEngine.SessionTrace?
    let guardrailsProvider: @Sendable () -> GuardrailsConfig?
    let supplyChainProvider: @Sendable () -> SupplyChainPolicy?

    init(profileID: UUID, certCache: CertCache, swapper: TokenSwapper,
         awsResigner: AWSResigner,
         traceStore: TraceStore,
         clientIdentities: ClientIdentityRegistry,
         clusterCAs: ClusterCATrustRegistry,
         consent: ConsentBroker,
         guardrailsBroker: GuardrailsConsentBroker,
         supplyChainBroker: SupplyChainConsentBroker,
         osvClient: OSVClient,
         socketClient: SocketDevClient,
         publishTimeCache: PublishTimeCache,
         sessionTraceProvider: @escaping @Sendable () -> MitmEngine.SessionTrace?,
         guardrailsProvider: @escaping @Sendable () -> GuardrailsConfig?,
         supplyChainProvider: @escaping @Sendable () -> SupplyChainPolicy?) {
        self.profileID = profileID
        self.certCache = certCache
        self.swapper = swapper
        self.awsResigner = awsResigner
        self.traceStore = traceStore
        self.clientIdentities = clientIdentities
        self.clusterCAs = clusterCAs
        self.consent = consent
        self.guardrailsBroker = guardrailsBroker
        self.supplyChainBroker = supplyChainBroker
        self.osvClient = osvClient
        self.socketClient = socketClient
        self.publishTimeCache = publishTimeCache
        self.sessionTraceProvider = sessionTraceProvider
        self.guardrailsProvider = guardrailsProvider
        self.supplyChainProvider = supplyChainProvider
    }

    @available(macOS, deprecated: 10.15)
    func listener(_ listener: VZVirtioSocketListener,
                  shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        let fd = dup(connection.fileDescriptor)
        let providerCopy = sessionTraceProvider
        let guardrailsCopy = guardrailsProvider
        let supplyChainCopy = supplyChainProvider
        let conn = HTTPMitmConnection(
            fd: fd,
            profileID: profileID,
            certCache: certCache,
            swapper: swapper,
            awsResigner: awsResigner,
            traceStore: traceStore,
            clientIdentities: clientIdentities,
            clusterCAs: clusterCAs,
            consent: consent,
            guardrailsBroker: guardrailsBroker,
            supplyChainBroker: supplyChainBroker,
            osvClient: osvClient,
            socketClient: socketClient,
            publishTimeCache: publishTimeCache,
            sessionTraceProvider: providerCopy,
            guardrailsProvider: guardrailsCopy,
            supplyChainProvider: supplyChainCopy
        )
        // The guest end's vsock port — how agentd's bridge for this socket is
        // found when a firewall cut must reset it.
        conn.guestVsockPort = connection.sourcePort
        // Off the cooperative pool: the connection blocks on its sockets.
        MitmTasks.spawn { await conn.run() }
        return true
    }
}

// Their reads block: a guest that connects and says nothing must hold a thread
// of its own, not one of the cooperative pool's.
extension SSHAgentServer {
    func accept(fd: Int32, profileID: UUID) {
        MitmTasks.spawn { await self.serve(fd: fd, profileID: profileID) }
    }
}

extension AWSCredentialServer {
    func accept(fd: Int32, profileID: UUID) {
        MitmTasks.spawn { await self.serve(fd: fd, profileID: profileID) }
    }
}

private final class SSHListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let profileID: UUID
    let sshAgent: SSHAgentServer

    init(profileID: UUID, sshAgent: SSHAgentServer) {
        self.profileID = profileID
        self.sshAgent = sshAgent
    }

    func listener(_ listener: VZVirtioSocketListener,
                  shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        let fd = dup(connection.fileDescriptor)
        let pid = profileID
        let agent = sshAgent
        agent.accept(fd: fd, profileID: pid)
        return true
    }
}

private final class AWSCredsListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let profileID: UUID
    let awsCreds: AWSCredentialServer

    init(profileID: UUID, awsCreds: AWSCredentialServer) {
        self.profileID = profileID
        self.awsCreds = awsCreds
    }

    func listener(_ listener: VZVirtioSocketListener,
                  shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        let fd = dup(connection.fileDescriptor)
        let pid = profileID
        let server = awsCreds
        server.accept(fd: fd, profileID: pid)
        return true
    }
}

extension MitmEngine: GuardrailsConfigSource {}
