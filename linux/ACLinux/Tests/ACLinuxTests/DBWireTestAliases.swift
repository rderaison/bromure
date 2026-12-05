import Foundation
import NIOSSL
import SwiftASN1
import SandboxEngine
@testable import ACLinux

// The macOS names the shared database-proxy tests (symlinked from
// Tests/AgentCodingTests) use, on the Linux proxy's pieces.

/// macOS's UpstreamPinning.connect: a blocking dial.
enum UpstreamPinning {
    typealias IPAddress = OpenShellPolicy.IPAddress
    static func connect(_ addresses: [IPAddress], port: Int) throws -> Int32 {
        try MitmProxy.connectBlocking(addresses, port: port)
    }
}

/// macOS's CertCache, as the tests use it: a guest-side TLS identity per
/// host (here the NIOSSL server context of a Bromure-CA leaf, no ALPN, as
/// the database proxy presents it).
final class CertCache: @unchecked Sendable {
    private let ca: BromureCA
    init(ca: BromureCA) { self.ca = ca }
    func identity(for host: String) throws -> WireTLSIdentity {
        let (leaf, key) = try ACLinux.CertCache.mintLeaf(for: host, ca: ca)
        var ser = DER.Serializer()
        try ser.serialize(leaf)
        let cfg = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try NIOSSLCertificate(bytes: ser.serializedBytes, format: .der)),
                               .certificate(try NIOSSLCertificate(bytes: Array(ca.certificatePEM.utf8), format: .pem))],
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(key.pemRepresentation.utf8), format: .pem)))
        return try NIOSSLContext(configuration: cfg)
    }
}
