import Foundation
import NIOConcurrencyHelpers
import SandboxEngine

/// The switch's egress firewall on Linux (macOS: VMNetSwitch.handleEgress and
/// its per-port governance): every off-subnet frame a session VM sends is
/// decided against its workspace's EgressPolicy before the uplink sees it,
/// whatever the guest's proxy settings. The frame helpers, the RST it answers
/// with and the report it makes are macOS's own (VMNetSwitch+Packets.swift,
/// SwitchEgressReport); the decision follows handleEgress step for step.
// @port-skip linux-only: VMNetSwitch's egress firewall state for the Linux switch
final class SwitchEgressFirewall: @unchecked Sendable {
    /// A session port's governance (macOS: portProfileID, portEgressPolicy,
    /// portInterceptDisabled).
    struct Governance: Sendable {
        var profileID: UUID
        var policy: EgressPolicy?
        var interceptDisabled: Bool
    }

    /// What the switch does with a frame from a VM.
    enum Action: Equatable {
        /// Forward it as before (to peers / the uplink).
        case pass
        /// Consumed: dropped, or answered (`inject`, toward the sender).
        case consumed
        /// To the peers only, never the uplink (a subnet broadcast).
        case peersOnly
    }

    /// The transparent interceptor (SwitchInterceptor) and the ports it takes,
    /// set once at start; nil: none (every allowed flow goes to the uplink).
    struct Interception: Sendable {
        let interceptor: any VMNetTCPInterceptor
        let ports: Set<UInt16>
    }

    private struct EgressKey: Hashable {
        let port: MAC
        let name: String
        let dstIP: UInt32
        let dstPort: UInt16
        let proto: UInt8
        var exe: String? = nil
    }

    private let lock = NIOLock()
    private var governance: [MAC: Governance] = [:]
    private var egressSeen: [EgressKey: Date] = [:]
    private static let egressReportEvery: TimeInterval = 60
    /// The most `egressSeen` holds; past it the table starts over (macOS:
    /// VMNetSwitch.egressSeenCap).
    static let egressSeenCap = 32_768
    /// When `egressSeen` was last pruned of expired entries.
    private var egressSeenPruned = Date.distantPast
    /// How many flows `egressSeen` holds (tests).
    // @port VMNetSwitch.var egressSeenCount h=a474309d6731bac3 @49959cbb
    var egressSeenCount: Int { lock.withLock { egressSeen.count } }
    private var interception: Interception?
    /// Extra TCP ports diverted for one workspace only: the database ports
    /// its brokered Postgres / MySQL credentials use. Guarded by `lock`.
    private var profileInterceptPorts: [UUID: Set<UInt16>] = [:]
    /// Services the host runs for its guests on the gateway's address (the
    /// bake's package proxy), by TCP port: those flows go to the service's
    /// interceptor, ahead of the firewall (the subnet is closed to anything
    /// else on the gateway but DNS). macOS's guests reach a host listener
    /// through vmnet; passt here would take the flow to the host's network.
    private var gatewayServices: [UInt16: any VMNetTCPInterceptor] = [:]
    /// Ports the agent watchdog cut off (macOS: quarantinedPorts).
    private var quarantined: Set<MAC> = []
    /// Off-subnet bytes each session port has sent (macOS: egressByteCounts).
    private var egressBytes: [MAC: UInt64] = [:]
    /// Binary identity (strict sandbox + an OpenShell policy's `binaries`):
    /// the verdict for a new TCP connection given the executable the guest's
    /// attestor names for it, or nil while that answer is coming (macOS:
    /// VMNetSwitch.identityGate; the daemon sets BinaryIdentityService's).
    /// `isn`: the SYN's initial sequence number (nil re-deciding an open flow).
    var identityGate: (@Sendable (_ profileID: UUID, _ srcPort: UInt16, _ dstIP: UInt32, _ dport: UInt16,
                                  _ isn: UInt32?, _ hostnames: [String], _ policy: EgressPolicy) -> (verdict: EgressPolicy.Verdict, exe: String?)?)?
    private struct AttestedFlow: Hashable { let port: MAC; let sport: UInt16; let dstIP: UInt32; let dport: UInt16 }
    /// Flows allowed for their executable: when, and under which policy
    /// generation of their port.
    private var attestedFlows: [AttestedFlow: (at: Date, generation: UInt64, isn: UInt32?)] = [:]
    /// Bumped per port on every policy change.
    private var policyGeneration: [MAC: UInt64] = [:]
    /// The guests' DNS answers, IP → names (macOS: VMNetSwitch.dnsCache).
    let dnsCache = DNSSnoopCache()
    /// Where a decided flow is reported (macOS: the app's egress observer).
    var observer: @Sendable (VMNetSwitch.EgressEvent) -> Void = { SwitchEgressReport.record($0) }
    let gatewayIP: UInt32
    let subnetMask: UInt32
    /// Hands an IPv4 packet (IP header onward) to the VM on `mac`, framed by
    /// the switch (a RST answering a denied segment, an interceptor's reply).
    let inject: @Sendable (_ mac: MAC, _ ipPacket: [UInt8]) -> Void
    /// Whether an address on the subnet is leased to another attached VM
    /// than the sender (a peer).
    let isLeased: @Sendable (UInt32, MAC) -> Bool
    /// Whether an address is in a cluster's reserved LoadBalancer range
    /// (never leased; a cluster node answers ARP for it).
    let isReserved: @Sendable (UInt32) -> Bool
    /// The subnet is closed (the uplink NATs it into host connects): only
    /// peers and the gateway's DNS pass. Open: macOS's native path.
    let closesSubnet: Bool

    // @port-skip linux-only: the Linux switch's egress firewall
    init(gatewayIP: UInt32, subnetMask: UInt32 = 0xFFFF_FF00,
         isLeased: @escaping @Sendable (UInt32, MAC) -> Bool = { _, _ in false },
         isReserved: @escaping @Sendable (UInt32) -> Bool = { _ in false }, closesSubnet: Bool = true,
         inject: @escaping @Sendable (_ mac: MAC, _ ipPacket: [UInt8]) -> Void) {
        self.gatewayIP = gatewayIP
        self.subnetMask = subnetMask
        self.isLeased = isLeased
        self.isReserved = isReserved
        self.closesSubnet = closesSubnet
        self.inject = inject
    }

    /// The port's governance: a session VM's workspace and its policy (nil:
    /// not a session port, never governed). A new policy re-decides open flows
    /// on their next packet, as macOS's setEgressPolicy does.
    // @port VMNetSwitch.setEgressPolicy(_: EgressPolicy?, forPortID: Int) h=45ab02e9346f46d0 @ac3ea65d
    // partial: with the port's whole governance (interceptDisabled among it)
    // @port VMNetSwitch.setInterceptDisabled(_: Bool, for: FileHandle) h=ea4622066a069cec @49959cbb
    func govern(_ mac: MAC, _ g: Governance?) {
        lock.withLock {
            governance[mac] = g
            // Flows allowed for their executable were decided under the old
            // policy: each is re-attested on its next packet.
            policyGeneration[mac, default: 0] &+= 1
            egressSeen = egressSeen.filter { $0.key.port != mac }
        }
    }

    /// A workspace's live policy change (a save, an expiry): every port of
    /// that workspace takes it, re-deciding open flows on their next packet.
    // partial: for every port of a workspace, with its policy (setEgressPolicy) in one step
    // @port UbuntuSandboxVM.applyInterceptDisabled(_: Bool) h=74ea0bab960c443d @8edc428ed
    func update(_ g: Governance) {
        lock.withLock {
            let macs = governance.filter { $0.value.profileID == g.profileID }.map(\.key)
            for m in macs { governance[m] = g; policyGeneration[m, default: 0] &+= 1 }
            egressSeen = egressSeen.filter { !macs.contains($0.key.port) }
        }
    }

    /// Quarantine a VM's port: drop every IP frame it sends (see `decide`).
    /// Used by the agent watchdog; reversible.
    // @port VMNetSwitch.setQuarantined(_: Bool, for: FileHandle) h=b58f8f69b282e24f @ac3ea65d
    func setQuarantined(_ on: Bool, for mac: MAC) {
        lock.withLock { if on { quarantined.insert(mac) } else { quarantined.remove(mac) } }
    }

    /// Off-subnet bytes a VM's port has sent since it attached.
    // @port VMNetSwitch.egressByteCount(for: FileHandle) h=eb8640fa28c6e8b2 @ac3ea65d
    func egressByteCount(for mac: MAC) -> UInt64 { lock.withLock { egressBytes[mac] ?? 0 } }

    // @port-skip linux-only: see setQuarantined
    private func isQuarantined(_ mac: MAC) -> Bool { lock.withLock { quarantined.contains(mac) } }

    /// Whether its quarantine drops a frame from `src` (the switch asks
    /// before its DHCP server answers): everything but ARP, on any port (an
    /// ungoverned one too, whose other ethertypes the firewall would pass).
    // @port-skip linux-only: see setQuarantined
    func quarantineDrops(_ f: Data, from src: MAC) -> Bool {
        guard isQuarantined(src) else { return false }
        guard f.count >= 14 else { return true }
        return (UInt16(f[f.startIndex + 12]) << 8 | UInt16(f[f.startIndex + 13])) != 0x0806
    }

    // partial: the interceptor and its ports in one value
    // @port VMNetSwitch.setInterceptor(_: VMNetTCPInterceptor?, ports: Set<UInt16>) h=3118b73b19e18a1d @49959cbb
    func setInterception(_ i: Interception?) { lock.withLock { interception = i } }

    /// Whether session VMs' web traffic is diverted into the MiTM at all
    /// (off with BROMURE_NO_TRANSPARENT).
    // @port-skip linux-only: BROMURE_NO_TRANSPARENT's effect, for proxy.env
    var intercepts: Bool { lock.withLock { interception != nil } }

    /// Divert `ports` too for the VMs of workspace `profileID` (empty
    /// clears). Used for the database proxy: a workspace with a brokered
    /// Postgres server on :5432 hands those flows to the interceptor, others
    /// keep the native path.
    // @port VMNetSwitch.setProfileInterceptPorts(_: Set<UInt16>, for: UUID) h=c335a37c7e56aaf9 @b1189dfc4
    func setProfileInterceptPorts(_ ports: Set<UInt16>, for profileID: UUID) {
        lock.withLock { profileInterceptPorts[profileID] = ports.isEmpty ? nil : ports }
    }

    /// Divert the guests' TCP to the gateway's `port` into `service` (nil:
    /// stop).
    // @port-skip linux-only: the Linux switch's gateway services
    func setGatewayService(port: UInt16, _ service: (any VMNetTCPInterceptor)?) {
        lock.withLock { gatewayServices[port] = service }
    }

    /// The VM on `mac` was detached: its governance goes, and the interceptor
    /// drops its flows (macOS: detachPort's portEgressPolicy reset and
    /// interceptor.portClosed).
    // @port-skip linux-only: the Linux switch's egress firewall
    func portClosed(_ mac: MAC) {
        let i: Interception? = lock.withLock {
            governance[mac] = nil
            egressSeen = egressSeen.filter { $0.key.port != mac }
            quarantined.remove(mac)
            egressBytes[mac] = nil
            policyGeneration[mac] = nil
            attestedFlows = attestedFlows.filter { $0.key.port != mac }
            return interception
        }
        i?.interceptor.portClosed(portID: mac.portID)
        for s in lock.withLock({ Array(gatewayServices.values) }) { s.portClosed(portID: mac.portID) }
    }

    // @port-skip linux-only: the Linux switch's egress firewall
    func governance(of mac: MAC) -> Governance? { lock.withLock { governance[mac] } }

    /// A frame from the uplink: the guests' DNS answers fill the cache
    /// hostname rules match against (macOS: handleFromVmnet's snoop).
    // @port-skip linux-only: handleFromVmnet's DNS snoop on the Linux uplink path
    func snoop(_ f: Data) {
        f.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 14 + 20 + 8 else { return }
            // Read only: the helpers take macOS's frame pointer type.
            VMNetSwitch.snoopDNSResponse(UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: UInt8.self)),
                                         raw.count, into: dnsCache)
        }
    }

    /// Firewall and interception for one frame from the VM on `src`: `.pass`
    /// to forward it, `.consumed` when it was dropped by policy, answered, or
    /// diverted into the MITM. Only session ports are governed.
    // partial: a name the guest resolves itself (its own resolver, DoH, /etc/hosts) is unseen off the intercepted ports: there the verdict has only the snooped DNS (macOS has the same limit; :80/:443 are re-decided by the SNI / Host)
    // partial: the verdict decided with the frame (decide), keyed by the port's MAC
    // @port VMNetSwitch.egressVerdict(portID: Int, ip: UInt32, hostnames: [String], proto: EgressPolicy.Proto, port: UInt16, now: Date) h=7b378c57cd05bd62 @49959cbb
    func handle(_ f: Data, from src: MAC) -> Action {
        f.withUnsafeBytes { raw -> Action in
            guard let base = raw.baseAddress else { return .pass }
            if let early = precheck(raw, src) { return early }
            if let service = gatewayService(raw) {
                service.handleDivertedPacket(portID: src.portID, profileID: nil, ipPacket: Array(raw[14...]))
                return .consumed
            }
            // Read only (the shared helpers take macOS's frame pointer type).
            return decide(UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: UInt8.self)), raw.count, src)
        }
    }

    /// The gateway service an IPv4 TCP frame (a readable one: precheck) is
    /// addressed to, if any: the gateway's address, a service's port, not a
    /// fragment.
    // @port-skip linux-only: the Linux switch's gateway services
    func gatewayService(_ b: UnsafeRawBufferPointer) -> (any VMNetTCPInterceptor)? {
        let n = b.count
        guard n >= 34, b[12] == 0x08, b[13] == 0x00, b[14 + 9] == 6 else { return nil }
        let dst = UInt32(b[30]) << 24 | UInt32(b[31]) << 16 | UInt32(b[32]) << 8 | UInt32(b[33])
        guard dst == gatewayIP, (UInt16(b[20]) << 8 | UInt16(b[21])) & 0x3FFF == 0 else { return nil }
        let ihl = Int(b[14] & 0x0F) * 4
        guard n >= 14 + ihl + 4 else { return nil }
        let dport = UInt16(b[14 + ihl + 2]) << 8 | UInt16(b[14 + ihl + 3])
        return lock.withLock { gatewayServices[dport] }
    }

    /// The Linux checks before the firewall's own (decide is macOS's, which
    /// passes what it can't read: vmnet drops it there, passt here would
    /// take it out). On a governed port, a frame the firewall can't read is
    /// dropped: a short header, an IPv4 header length under 20 or a total
    /// length past the frame, VLAN tags and other ethertypes. IPv4 multicast
    /// and the limited broadcast reach the peers only (as a subnet broadcast
    /// does), never passt and the server's network. nil: on to decide.
    // @port-skip linux-only: the Linux switch's fail-closed parse ahead of handleEgress
    func precheck(_ b: UnsafeRawBufferPointer, _ src: MAC) -> Action? {
        let n = b.count
        let ethertype = n >= 14 ? UInt16(b[12]) << 8 | UInt16(b[13]) : 0
        let readable: Bool
        switch ethertype {
        case 0x0800:
            let ihl = n >= 15 ? Int(b[14] & 0x0F) * 4 : 0
            let total = n >= 18 ? Int(b[16]) << 8 | Int(b[17]) : 0
            readable = n >= 34 && b[14] >> 4 == 4 && ihl >= 20 && total >= ihl && 14 + total <= n
        case 0x0806: readable = n >= 42
        case 0x86DD: readable = n >= 54 && b[14] >> 4 == 6
        default: readable = false
        }
        if !readable { return portGovernance(src).pid == nil ? nil : .consumed }
        if ethertype == 0x0800, closesSubnet {
            let dst = UInt32(b[30]) << 24 | UInt32(b[31]) << 16 | UInt32(b[32]) << 8 | UInt32(b[33])
            // A quarantined port's broadcast is dropped in decide on macOS.
            if dst == 0xFFFF_FFFF || dst >> 28 == 0xE { return isQuarantined(src) ? .consumed : .peersOnly }
        }
        return nil
    }

    // @port VMNetSwitch.handleEgress(_: Int, _: UnsafeMutablePointer<UInt8>, _: Int) h=6ce317dc958cab46 @49959cbb
    private func decide(_ buf: UnsafeMutablePointer<UInt8>, _ n: Int, _ src: MAC) -> Action {
        guard n >= 14 else { return .pass }
        let ethertype = VMNetSwitch.u16(buf, 12)

        // Quarantine (the agent watchdog): no IP leaves the VM — not
        // off-subnet, not the gateway (DNS), not peers. ARP still answers so
        // the link stays up for a release.
        if ethertype == 0x0800 || ethertype == 0x86DD, isQuarantined(src) { return .consumed }

        // ---- IPv6 ----
        // The firewall + MiTM are IPv4-only, so routable IPv6 egress is an
        // uninspected, unfilterable bypass. Drop global-unicast v6 on an
        // INSPECTED VM (transparent proxy on, or an egress policy set); the
        // guest falls back to the filtered IPv4. Link-local / multicast
        // (ND / RA / DHCPv6) pass so v6 autoconfig still works.
        if ethertype == 0x86DD {
            guard VMNetSwitch.isGlobalUnicastV6Dst(buf, n) else { return .pass }
            let g = portGovernance(src)
            guard let pid = g.pid, g.inspected else { return .pass }
            fireEgress(port: src, profileID: pid, dstIP: 0, hostnames: [],
                       proto: 41, dport: 0, denied: true, policy: nil)
            return .consumed      // drop
        }

        // ---- IPv4 ----
        guard ethertype == 0x0800, n >= 14 + 20 else { return .pass }
        let ihl = Int(buf[14] & 0x0F) * 4
        guard ihl >= 20, n >= 14 + ihl else { return .pass }
        let dstIP = VMNetSwitch.u32(buf, 14 + 16)
        // On-subnet. macOS sends it the native way: vmnet's subnet is closed.
        // Here every frame that isn't a peer's goes to passt, which NATs it
        // into a host connect() to that address on the server's own network
        // (the gateway's on any port, any unleased .x). So only a leased
        // peer and the gateway's DNS pass; a subnet broadcast reaches the
        // peers only; anything else is refused, for every port.
        if (dstIP & subnetMask) == (gatewayIP & subnetMask) {
            return closesSubnet ? onSubnet(buf, n, dstIP, src) : .pass
        }

        let g = portGovernance(src)
        guard let pid = g.pid else { return .pass }          // non-session → native

        // Outbound volume per VM, for the watchdog's exfiltration signal
        // (counted here, independent of the proxy's own accounting).
        lock.withLock { egressBytes[src, default: 0] &+= UInt64(n) }

        let hostnames = dnsCache.names(for: dstIP)
        let ipProto = buf[14 + 9]
        // An IP fragment (MF set, or a non-zero fragment offset) can't be
        // filtered or inspected as a whole.
        let fragmented = (VMNetSwitch.u16(buf, 14 + 6) & 0x3FFF) != 0
        let l4 = fragmented ? nil : VMNetSwitch.offSubnetL4(buf, n)
        let dport = l4?.2 ?? 0

        // Close the transports that would skip the firewall + MiTM on an
        // inspected VM: any IP fragment, and QUIC / HTTP-3 (UDP :443).
        if g.inspected,
           VMNetSwitch.isEgressBypassTransport(fragmented: fragmented, ipProto: ipProto, dport: dport) {
            fireEgress(port: src, profileID: pid, dstIP: dstIP, hostnames: hostnames,
                       proto: ipProto, dport: dport, denied: true, policy: nil)
            return .consumed      // drop QUIC / fragment
        }

        // Non-TCP/UDP protocols (ICMP / GRE / SCTP / 6in4) can't be filtered
        // by the L4 rules or MiTM'd; they stay on the native path.
        guard let (proto, _, _) = l4 else { return .pass }

        let ep: EgressPolicy.Proto = proto == 6 ? .tcp : .udp
        let now = Date()
        var verdict = g.policy?.verdict(ip: dstIP, hostnames: hostnames, proto: ep, port: dport, now: now) ?? .allow
        // `policy.local` (the OpenShell advisor) is answered by the MiTM itself.
        if proto == 6, dport == 80, dstIP == EgressPolicy.advisorAddress, g.policy?.openShell != nil,
           g.interceptor != nil {
            verdict = .allow
        }

        // An OpenShell policy is keyed by hostname, which the snooped DNS
        // cache may not hold for this address: on an intercepted port the
        // MiTM re-decides with the TLS SNI / Host header (and fails closed on
        // flows that carry neither), so the flow is handed over.
        // Never an always-blocked address (loopback, the metadata address,
        // unspecified): no hostname allows it, and handed over, the guest's
        // connect() would succeed before the MiTM dropped the flow.
        if verdict == .deny, VMNetSwitch.defersDenialToInterception(
               proto: proto, dport: dport, dstIP: dstIP,
               policyDefers: g.policy?.defersToInterception(port: dport) == true,
               intercepted: g.interceptor != nil && g.interceptPorts.contains(dport)) {
            verdict = .allow
        }

        // Binary identity (strict sandbox + an OpenShell policy's `binaries`):
        // a new TCP connection the MiTM won't see is decided for the
        // executable that opened it. The first SYN is held while the guest's
        // attestor answers (the guest retransmits it); later packets of an
        // allowed connection pass on the remembered decision. No gate (or no
        // attestor): denied.
        var deniedExe: String? = nil
        if proto == 6, let policy = g.policy, policy.enforceBinaries,
           !(g.interceptor != nil && g.interceptPorts.contains(dport)) {
            let sport = VMNetSwitch.u16(buf, 14 + ihl)
            let key = AttestedFlow(port: src, sport: sport, dstIP: dstIP, dport: dport)
            // A new connection, or one allowed under a policy that has since
            // changed, asks the attestor.
            // A new SYN on the tuple is another connection: the allow
            // remembered for an earlier one there doesn't carry over.
            if Self.isSyn(buf, n) { forgetAttested(key) }
            let standing = Self.isSyn(buf, n) ? Attestation.unknown : attestation(key)
            if Self.isSyn(buf, n) || standing == .stale {
                guard let gate = identityGate else {
                    fireEgress(port: src, profileID: pid, dstIP: dstIP, hostnames: hostnames,
                               proto: proto, dport: dport, denied: true, policy: g.policy, ep: ep, now: now)
                    if Self.isSyn(buf, n) { inject(src, VMNetSwitch.buildTCPReset(buf, n)) }
                    return .consumed
                }
                // The SYN's ISN; a re-decision asks under the one the flow
                // was allowed with (no other connection's answer).
                let isn = Self.isSyn(buf, n) ? VMNetSwitch.u32(buf, 14 + ihl + 4) : attestedISN(key)
                switch gate(pid, sport, dstIP, dport, isn, hostnames, policy) {
                case nil:      return .consumed                  // attestation in flight
                case let d? where d.verdict == .deny:
                    verdict = .deny; deniedExe = d.exe
                default:       verdict = .allow; rememberAttested(key, isn: isn)
                }
            } else if standing == .current {
                verdict = .allow
            }
        }

        let tcpFlags = proto == 6 ? Self.tcpFlags(buf, n) : nil
        if verdict == .deny {
            // Any TCP segment but a fresh SYN belongs to a flow that was open.
            let midFlow = tcpFlags.map { VMNetSwitch.denyReset(tcpFlags: $0) != .syn } ?? false
            fireEgress(port: src, profileID: pid, dstIP: dstIP, hostnames: hostnames,
                       proto: proto, dport: dport, denied: true, policy: g.policy, ep: ep, now: now,
                       midFlow: midFlow, exe: deniedExe)
            if proto == 6 {
                switch VMNetSwitch.denyReset(tcpFlags: tcpFlags) {
                case .syn:                                     // fail the connect fast
                    inject(src, VMNetSwitch.buildTCPReset(buf, n))
                case .established:
                    // Allowed when it opened, denied now: cut it rather than
                    // let it hang, and drop the MiTM's half of a diverted flow
                    // so its upstream connection closes too.
                    inject(src, VMNetSwitch.buildTCPReset(buf, n, established: true))
                    if let intercept = g.interceptor, g.interceptPorts.contains(dport) {
                        intercept.flowDenied(portID: src.portID,
                                             ipPacket: [UInt8](UnsafeBufferPointer(start: buf + 14, count: n - 14)))
                    }
                case .none:
                    break
                }
            }
            return .consumed                                   // dropped
        }

        // Allow verdicts are only worth a row when the firewall is actually on.
        if VMNetSwitch.reportsAllowedFlows(g.policy) {
            fireEgress(port: src, profileID: pid, dstIP: dstIP, hostnames: hostnames,
                       proto: proto, dport: dport, denied: false, policy: g.policy, ep: ep, now: now,
                       newConnection: VMNetSwitch.denyReset(tcpFlags: tcpFlags) == .syn)
        }

        // Allowed: divert intercepted TCP into the MiTM (which re-checks the
        // host + `web` rules); otherwise the switch forwards it.
        if let intercept = g.interceptor, proto == 6, g.interceptPorts.contains(dport) {
            let ipPacket = [UInt8](UnsafeBufferPointer(start: buf + 14, count: n - 14))
            intercept.handleDivertedPacket(portID: src.portID, profileID: pid, ipPacket: ipPacket)
            return .consumed
        }
        return .pass
    }

    /// An on-subnet IPv4 frame from `src` (see decide).
    // @port-skip linux-only: the closed subnet vmnet gives macOS, kept on a switch whose uplink is passt
    private func onSubnet(_ buf: UnsafeMutablePointer<UInt8>, _ n: Int, _ dstIP: UInt32, _ src: MAC) -> Action {
        // A peer VM, a cluster's LoadBalancer address, the subnet broadcast:
        // to the peers only, never the uplink (an unknown MAC is flooded to
        // the peers, and a frame to the guest's own address or to a peer's
        // behind the gateway's MAC would otherwise reach passt).
        if dstIP == gatewayIP | ~subnetMask { return .peersOnly }
        if dstIP != gatewayIP, isLeased(dstIP, src) || isReserved(dstIP) { return .peersOnly }
        let l4 = VMNetSwitch.offSubnetL4(buf, n)
        if dstIP == gatewayIP, let l4, l4.2 == 53 { return .pass }          // DNS (passt forwards it)
        // Refused: answered at once for a TCP connect, reported for a session port.
        if let l4, l4.0 == 6, Self.isSyn(buf, n) { inject(src, VMNetSwitch.buildTCPReset(buf, n)) }
        if let pid = portGovernance(src).pid {
            fireEgress(port: src, profileID: pid, dstIP: dstIP, hostnames: [],
                       proto: l4?.0 ?? buf[14 + 9], dport: l4?.2 ?? 0, denied: true, policy: nil)
        }
        return .consumed
    }

    /// A port's egress governance, snapshotted under the lock. `interceptor`
    /// is nil when the port opted out of transparent interception.
    /// `inspected` gates the bypass drops: the VM is MiTM-intercepted OR
    /// carries an active egress policy.
    // @port VMNetSwitch.portGovernance(_: Int) h=09b195e7e9762a55 @b1189dfc4
    private func portGovernance(_ src: MAC)
        -> (pid: UUID?, policy: EgressPolicy?, interceptor: (any VMNetTCPInterceptor)?,
            interceptPorts: Set<UInt16>, inspected: Bool) {
        lock.withLock {
            guard let g = governance[src] else { return (nil, nil, nil, [], false) }
            let interceptor = g.interceptDisabled ? nil : interception?.interceptor
            let inspected = interceptor != nil || (g.policy?.isActive ?? false)
            // An OpenShell policy inspects its L7 endpoints on whatever port
            // they use, not only 80/443.
            let base = interception?.ports ?? []
            var ports = interceptor == nil ? base : base.union(g.policy?.inspectedPorts ?? [])
            if interceptor != nil, let extra = profileInterceptPorts[g.profileID] { ports.formUnion(extra) }
            return (g.profileID, g.policy, interceptor, ports, inspected)
        }
    }

    /// Report a new flow, deduped per (port, destination, port, proto) — the
    /// destination being the looked-up name, else the IP — separately for
    /// allow vs deny, so a state change re-logs.
    // @port VMNetSwitch.fireEgress(portID: Int, profileID: UUID?, dstIP: UInt32, hostnames: [String], proto: UInt8, port: UInt16, denied: Bool, policy: EgressPolicy?, ep: EgressPolicy.Proto, now: Date, midFlow: Bool, newConnection: Bool, exe: String?) h=ac39b62a21aaed23 @49959cbb
    private func fireEgress(port: MAC, profileID: UUID, dstIP: UInt32, hostnames: [String],
                            proto: UInt8, dport: UInt16, denied: Bool,
                            policy: EgressPolicy?, ep: EgressPolicy.Proto = .any, now: Date = Date(),
                            midFlow: Bool = false, newConnection: Bool = false, exe: String? = nil) {
        let name = hostnames.first ?? ""
        var key = EgressKey(port: port, name: name, dstIP: name.isEmpty ? dstIP : 0,
                            // A dying flow's trailing segments dedupe apart
                            // from fresh connections.
                            dstPort: dport, proto: (denied ? proto | 0x80 : proto) | (midFlow ? 0x40 : 0))
        key.exe = denied ? exe : nil
        let fresh: Bool = lock.withLock {
            guard now.timeIntervalSince(egressSeen[key] ?? .distantPast) >= Self.egressReportEvery else { return false }
            // Pruned at most once a second, and capped: a guest flooding fresh
            // destinations can't make every report scan the whole table, nor
            // grow it without bound (a dropped entry only means one more report).
            if egressSeen.count > 8192, now.timeIntervalSince(egressSeenPruned) >= 1 {
                egressSeen = egressSeen.filter { now.timeIntervalSince($0.value) < Self.egressReportEvery }
                egressSeenPruned = now
            }
            if egressSeen.count > Self.egressSeenCap { egressSeen.removeAll(keepingCapacity: true) }
            egressSeen[key] = now
            return true
        }
        guard fresh else {
            if newConnection, !denied {
                var event = VMNetSwitch.EgressEvent.of(profileID: profileID, dstIP: dstIP, hostnames: hostnames,
                                                       proto: proto, port: dport, denied: false)
                event.rule = policy?.firstMatch(ip: dstIP, hostnames: hostnames, proto: ep, port: dport, now: now)?.text
                event.isRepeat = true
                observer(event)
            }
            return
        }
        var event = VMNetSwitch.EgressEvent.of(profileID: profileID, dstIP: dstIP, hostnames: hostnames,
                                               proto: proto, port: dport, denied: denied)
        event.midFlow = midFlow
        if denied { event.exe = exe }
        if let policy {
            event.rule = policy.firstMatch(ip: dstIP, hostnames: hostnames, proto: ep, port: dport, now: now)?.text
        } else {
            event.byPolicy = false
        }
        observer(event)
    }

    // @port VMNetSwitch.rememberAttested(_: AttestedFlow, isn: UInt32?) h=e9782951d72feab3 @62ecb8fd
    private func rememberAttested(_ k: AttestedFlow, isn: UInt32?) {
        lock.withLock {
            attestedFlows[k] = (Date(), policyGeneration[k.port] ?? 0, isn)
            if attestedFlows.count > 8192 {                 // drop the stalest half
                let cut = attestedFlows.values.map(\.at).sorted()[attestedFlows.count / 2]
                attestedFlows = attestedFlows.filter { $0.value.at > cut }
            }
        }
    }

    // @port VMNetSwitch.forgetAttested(_: AttestedFlow) h=75a292fb86ad792d @4b9686a5
    private func forgetAttested(_ k: AttestedFlow) {
        lock.withLock { attestedFlows[k] = nil }
    }

    // @port VMNetSwitch.attestedISN(_: AttestedFlow) h=1375644c640a762a @62ecb8fd
    private func attestedISN(_ k: AttestedFlow) -> UInt32? {
        lock.withLock { attestedFlows[k]?.isn }
    }

    /// A flow's standing: allowed under the current policy, allowed under an
    /// older one (must be re-attested before another packet passes), or unknown.
    private enum Attestation { case current, stale, unknown }

    // @port VMNetSwitch.attestation(_: AttestedFlow) h=fcdc617eb32c2586 @62ecb8fd
    private func attestation(_ k: AttestedFlow) -> Attestation {
        lock.withLock {
            guard let entry = attestedFlows[k] else { return .unknown }
            guard entry.generation == (policyGeneration[k.port] ?? 0) else { return .stale }
            attestedFlows[k] = (Date(), entry.generation, entry.isn)
            return .current
        }
    }

    // @port-skip linux-only: VMNetSwitch.tcpFlags (shared) on this file's pointer
    private static func tcpFlags(_ buf: UnsafeMutablePointer<UInt8>, _ n: Int) -> UInt8? {
        VMNetSwitch.tcpFlags(buf, n)
    }

    // @port-skip linux-only: VMNetSwitch.isTCPSyn (shared) on this file's pointer
    private static func isSyn(_ buf: UnsafeMutablePointer<UInt8>, _ n: Int) -> Bool {
        VMNetSwitch.isTCPSyn(buf, n)
    }
}

extension SwitchEgressFirewall.Governance {
    /// A session VM's port governance, from its workspace (macOS: the
    /// attachPort arguments UbuntuSandboxVM passes).
    // @port-skip linux-only: UbuntuSandboxVM's attachPort(profileID:egressPolicy:interceptDisabled:) arguments
    init(_ profile: Profile) {
        self.init(profileID: profile.id, policy: profile.resolvedEgressPolicy,
                  interceptDisabled: profile.effectiveDisableTransparentProxy)
    }
}

extension MAC {
    /// The port id an interceptor keys a VM's flows by (macOS: the switch's
    /// port index): the MAC's 48 bits, unique per attached VM.
    // @port-skip linux-only: the Linux switch keys ports by MAC
    var portID: Int { Int(truncatingIfNeeded: raw) }
}
