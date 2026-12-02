import ACWindows
import Foundation
import NIOConcurrencyHelpers
import SandboxEngine

/// The profile's Network Isolation (macOS: NetworkFilter on the VM's
/// attachment, LANIsolationRules): every frame the VM sends goes through
/// here on its way to the uplink (passt/gvproxy), and is dropped when the
/// profile forbids it:
/// - Isolate from Local Network: private and link-local IPv4 (10/8,
///   172.16/12, 192.168/16, 169.254/16), ULA and link-local IPv6, ARP for
///   them; except the session's own gateway (its NAT and DNS) and the
///   profile's VPN server (its address and port), as on macOS.
/// - Restrict Outgoing Ports: TCP and UDP only to the allowed ports (and the
///   VPN's), DNS (UDP 53) always.
/// The policy is the claimed profile's (a warm VM gets it at claim).
final class FilteredUplink: Uplink, @unchecked Sendable {
    struct Policy: Sendable {
        var isolateLAN = false
        var ports: [ClosedRange<UInt16>]?   // nil: any port
        var vpnEndpoints: Set<Endpoint> = []
        var vpnPorts: [UInt16] = []
        var gateway: UInt32 = 0xC0A8_4001     // the switch's 192.168.64.1
    }
    struct Endpoint: Hashable, Sendable { var ip: UInt32; var port: UInt16 }

    let inner: any Uplink
    private let policy = NIOLockedValueBox(Policy())
    private let dropped = NIOLockedValueBox(0)
    var log: ((String) -> Void)?

    init(_ inner: any Uplink) { self.inner = inner }

    func set(_ p: Policy) { policy.withLockedValue { $0 = p } }

    // MARK: Uplink, through to the real one

    var name: String { inner.name }
    var inbound: FrameSequence { inner.inbound }
    var isWritable: Bool { inner.isWritable }
    var stats: FramePortStats { inner.stats }
    var gatewayMAC: String? { inner.gatewayMAC }
    var mtu: Int { inner.mtu }
    var natsSubnet: Bool { inner.natsSubnet }
    func setReceiver(_ r: (@Sendable (inout Data) -> Void)?, batchEnd: (@Sendable () -> Void)?) {
        inner.setReceiver(r, batchEnd: batchEnd)
    }
    func close() async { await inner.close() }
    func flush() { inner.flush() }

    @discardableResult func send(_ frame: Data) -> FrameSendResult {
        allowed(frame) ? inner.send(frame) : .dropped
    }
    func sendWaiting(_ frame: Data) async {
        if allowed(frame) { await inner.sendWaiting(frame) }
    }
    @discardableResult func sendDeferred(_ frame: Data) -> FrameSendResult {
        allowed(frame) ? inner.sendDeferred(frame) : .dropped
    }

    // MARK: The decision

    private func allowed(_ f: Data) -> Bool {
        let p = policy.withLockedValue { $0 }
        guard p.isolateLAN || p.ports != nil else { return true }
        let ok = f.withUnsafeBytes { Self.decide($0, p) }
        if !ok {
            let n = dropped.withLockedValue { $0 += 1; return $0 }
            if n <= 5 || n % 500 == 0 { log?("network: \(n) frame(s) blocked by the profile's network isolation") }
        }
        return ok
    }

    static func decide(_ b: UnsafeRawBufferPointer, _ p: Policy) -> Bool {
        guard b.count >= 14 else { return true }
        func u16(_ o: Int) -> UInt16 { UInt16(b[o]) << 8 | UInt16(b[o + 1]) }
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3]) }
        switch u16(12) {
        case 0x0806:  // ARP: its target address (ports don't apply)
            guard p.isolateLAN, b.count >= 42 else { return true }
            return allowsIPv4(u32(38), port: nil, p)
        case 0x0800:
            guard b.count >= 34 else { return true }
            let ihl = Int(b[14] & 0x0F) * 4
            let proto = b[23]
            var port: UInt16?
            if proto == 6 || proto == 17, b.count >= 14 + ihl + 4 { port = u16(14 + ihl + 2) }
            if p.isolateLAN && !allowsIPv4(u32(30), port: port, p) { return false }
            return allowsPort(proto, port, p)
        case 0x86DD:
            guard b.count >= 54 else { return true }
            let next = b[20]
            var port: UInt16?
            if (next == 6 || next == 17), b.count >= 58 { port = u16(54 + 2) }
            if p.isolateLAN {
                let first = b[38], second = b[39]
                // fc00::/7 (unique local), fe80::/10 (link local)
                if first & 0xFE == 0xFC || (first == 0xFE && second & 0xC0 == 0x80) {
                    // Neighbour discovery and router solicitation stay (ICMPv6).
                    if next != 58 { return false }
                }
            }
            return allowsPort(next, port, p)
        default:
            return true
        }
    }

    static let privateRanges: [(UInt32, UInt32)] = [
        (0x0A00_0000, 0xFF00_0000),  // 10.0.0.0/8
        (0xAC10_0000, 0xFFF0_0000),  // 172.16.0.0/12
        (0xC0A8_0000, 0xFFFF_0000),  // 192.168.0.0/16
        (0xA9FE_0000, 0xFFFF_0000),  // 169.254.0.0/16 (link-local)
    ]

    static func allowsIPv4(_ ip: UInt32, port: UInt16?, _ p: Policy) -> Bool {
        if ip == p.gateway { return true }
        if p.vpnEndpoints.contains(where: { $0.ip == ip && (port == nil || $0.port == port) }) { return true }
        return !privateRanges.contains { ip & $0.1 == $0.0 }
    }

    static func allowsPort(_ proto: UInt8, _ port: UInt16?, _ p: Policy) -> Bool {
        guard let ranges = p.ports, proto == 6 || proto == 17, let port else { return true }
        if proto == 17 && port == 53 { return true }
        if p.vpnPorts.contains(port) { return true }
        return ranges.contains { $0.contains(port) }
    }

    // MARK: From the profile

    /// "80, 443, 8000-9000" (macOS's allowedPorts).
    static func parsePorts(_ spec: String) -> [ClosedRange<UInt16>] {
        spec.split(separator: ",").compactMap { part in
            let t = part.trimmingCharacters(in: .whitespaces)
            let ends = t.split(separator: "-", maxSplits: 1).map { UInt16($0.trimmingCharacters(in: .whitespaces)) }
            if ends.count == 1, let a = ends[0] { return a...a }
            if ends.count == 2, let a = ends[0], let b = ends[1], a <= b { return a...b }
            return nil
        }
    }

    static func policy(for c: VMConfig) -> Policy {
        var p = Policy()
        p.isolateLAN = c.isolateFromLAN
        if let spec = c.allowedPorts { p.ports = parsePorts(spec) }
        // The configured VPN must reach its server (macOS: vpnEndpointAddresses / Ports).
        func ipv4(_ s: String) -> UInt32? {
            let parts = s.split(separator: ".").compactMap { UInt8($0) }
            return parts.count == 4 ? parts.reduce(0) { $0 << 8 | UInt32($1) } : nil
        }
        switch c.vpnMode {
        case .none:
            break
        case .cloudflareWarp:
            p.vpnPorts = [2408]
        case .wireGuard:
            for line in (c.wireGuardConfig ?? "").split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.lowercased().hasPrefix("endpoint"), let eq = t.firstIndex(of: "=") else { continue }
                let v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                guard let colon = v.lastIndex(of: ":"), let port = UInt16(v[v.index(after: colon)...]) else { continue }
                p.vpnPorts.append(port)
                if let ip = ipv4(String(v[..<colon])) { p.vpnEndpoints.insert(.init(ip: ip, port: port)) }
            }
            if p.vpnPorts.isEmpty { p.vpnPorts = [51820] }
        case .ikev2:
            p.vpnPorts = [500, 4500]
            if let ip = (c.ikev2Server?.trimmingCharacters(in: .whitespaces)).flatMap(ipv4) {
                p.vpnEndpoints = [.init(ip: ip, port: 500), .init(ip: ip, port: 4500)]
            }
        case .openVPN:
            let lines = (c.openVPNConfig ?? "").split(whereSeparator: \.isNewline).map {
                $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            }
            var defaultPort: UInt16 = 1194
            for t in lines where t.count >= 2 && t[0].lowercased() == "port" { defaultPort = UInt16(t[1]) ?? defaultPort }
            for t in lines where t.count >= 2 && t[0].lowercased() == "remote" {
                let port = t.count >= 3 ? (UInt16(t[2]) ?? defaultPort) : defaultPort
                p.vpnPorts.append(port)
                if let ip = ipv4(t[1]) { p.vpnEndpoints.insert(.init(ip: ip, port: port)) }
            }
            if p.vpnPorts.isEmpty { p.vpnPorts = [1194] }
        }
        return p
    }
}
