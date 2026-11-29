import Foundation
@preconcurrency import Security
import Crypto
import _CryptoExtras
import X509
import SwiftASN1

// MARK: - Endpoint keys

/// The key both registries file an upstream under: the lowercased host,
/// then `:port` unless it's 443 -- what `KubeconfigEntry.hostPattern`
/// gives for `https://h` and `https://h:6443`, with an explicit `:443`
/// folded onto the bare form (same endpoint). One key per endpoint, so a
/// registration never writes into another context's slot and a lookup
/// never falls back to one.
/// An IPv6 literal is keyed unbracketed on 443 and bracketed with any other
/// port (`[2001:db8::1]:6443`), whichever form the host arrived in (CONNECT's
/// authority is bracketed, a URL's host is not).
func endpointKey(host: String, port: Int) -> String {
    port == 443 ? HostAuthority.bare(host) : HostAuthority.format(host: host, port: port)
}

/// A registration's `host[:port]` as an `endpointKey`.
func endpointKey(_ hostPattern: String) -> String {
    let (host, port) = TokenSwapper.splitScope(hostPattern.lowercased())
    return endpointKey(host: host, port: port ?? 443)
}

// MARK: - SecIdentity registry

/// Per-host client identity table the proxy hands to URLSession when
/// the upstream API server asks for client-cert auth (Kubernetes,
/// internal mTLS APIs, etc.). Keyed by `endpointKey` -- the host, with
/// its port unless 443 -- and looked up the same way, exactly.
public final class ClientIdentityRegistry: @unchecked Sendable {
    private let lock = NSLock()

    public struct Entry: Sendable {
        public let identity: SecIdentity
        /// Stable consent ID for the originating credential. nil = no
        /// gate; the proxy hands the identity to URLSession without
        /// prompting.
        public let consentCredentialID: String?
        public let consentDisplayName: String?
        public init(identity: SecIdentity,
                    consentCredentialID: String? = nil,
                    consentDisplayName: String? = nil) {
            self.identity = identity
            self.consentCredentialID = consentCredentialID
            self.consentDisplayName = consentDisplayName
        }
    }

    /// Per-profile, per-host map. We key by profile so two profiles
    /// pointing at the same cluster URL with different creds don't
    /// stomp on each other.
    private var perProfile: [UUID: [String: Entry]] = [:]

    public init() {}

    public func setIdentity(_ identity: SecIdentity, host: String, profileID: UUID,
                            consentCredentialID: String? = nil,
                            consentDisplayName: String? = nil) {
        let entry = Entry(identity: identity,
                          consentCredentialID: consentCredentialID,
                          consentDisplayName: consentDisplayName)
        lock.lock(); defer { lock.unlock() }
        perProfile[profileID, default: [:]][endpointKey(host)] = entry
    }

    public func clearAll(for profileID: UUID) {
        lock.lock(); defer { lock.unlock() }
        perProfile.removeValue(forKey: profileID)
    }

    /// Replace a profile's identities in ONE locked swap. Clearing and
    /// re-adding them one by one left a gap a handshake on the proxy's
    /// queue could hit -- no client certificate for that request (Finding
    /// CWE-362, "Live kube trust rebuild drops the cluster CA and client
    /// cert between lock acquisitions").
    public func replaceAll(_ identities: [(host: String, entry: Entry)], for profileID: UUID) {
        var byHost: [String: Entry] = [:]
        for (host, entry) in identities { byHost[endpointKey(host)] = entry }
        lock.lock(); defer { lock.unlock() }
        perProfile[profileID] = byHost.isEmpty ? nil : byHost
    }

    /// The identity registered for this endpoint -- `host` and `port` as
    /// the connection dials them. Never another port's: a `host:8443`
    /// context's certificate isn't presented to `host:6443` or `host`.
    public func entry(for host: String, port: Int, profileID: UUID) -> Entry? {
        let key = endpointKey(host: host, port: port)
        lock.lock(); defer { lock.unlock() }
        return perProfile[profileID]?[key]
    }

    /// Compatibility shortcut for code that only needs the SecIdentity.
    public func identity(for host: String, port: Int, profileID: UUID) -> SecIdentity? {
        return entry(for: host, port: port, profileID: profileID)?.identity
    }
}

// MARK: - Cluster CA trust registry

/// Per-host root-CA table the proxy hands to URLSession when an
/// upstream uses a cert that doesn't chain to the macOS system trust
/// store (e.g. a private k8s API server with its own CA). Keyed by
/// `endpointKey` and looked up exactly. When an entry is present, the
/// registered PEM is the *only* anchor used to evaluate that host's
/// server cert.
public final class ClusterCATrustRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var perProfile: [UUID: [String: SecCertificate]] = [:]

    public init() {}

    /// Parse a PEM bundle and register the first cert. PEMs that fail
    /// to parse log to stderr and fall back to system trust.
    public func setCA(pem: String, host: String, profileID: UUID) {
        guard let cert = Self.parseFirstCertPEM(pem) else {
            FileHandle.standardError.write(Data(
                "[mitm] cluster CA parse failed for host=\(host) — falling back to system trust\n".utf8))
            return
        }
        lock.lock(); defer { lock.unlock() }
        perProfile[profileID, default: [:]][endpointKey(host)] = cert
    }

    public func clearAll(for profileID: UUID) {
        lock.lock(); defer { lock.unlock() }
        perProfile.removeValue(forKey: profileID)
    }

    /// Replace a profile's cluster CAs in ONE locked swap, every PEM parsed
    /// first -- a lookup never sees the profile cleared (an empty slot is
    /// system trust for that handshake: Finding CWE-362, "Live kube trust
    /// rebuild drops the cluster CA and client cert between lock
    /// acquisitions"). A host whose new PEM doesn't parse keeps the CA it
    /// had, rather than falling back to system trust. Each endpoint has
    /// its own key and nothing else writes it, so that CA is always its
    /// own -- never a context's this rebuild removed, or another port's on
    /// the same name (Findings CWE-295, "A failed cluster-CA parse
    /// republishes a removed context's CA on the bare host" and "Portless
    /// kube CA parse failure republishes another context's certificate").
    /// With no previous CA of its own it stays unpinned, as a new host would.
    public func replaceAll(_ cas: [(pem: String, host: String)], for profileID: UUID) {
        var parsed: [String: SecCertificate] = [:]
        var failed: [String] = []
        for (pem, host) in cas {
            let key = endpointKey(host)
            guard let cert = Self.parseFirstCertPEM(pem) else { failed.append(key); continue }
            parsed[key] = cert
        }
        lock.lock(); defer { lock.unlock() }
        let previous = perProfile[profileID] ?? [:]
        for key in failed where parsed[key] == nil {
            FileHandle.standardError.write(Data(
                "[mitm] cluster CA parse failed for host=\(key) — keeping its previous CA\n".utf8))
            parsed[key] = previous[key]
        }
        perProfile[profileID] = parsed.isEmpty ? nil : parsed
    }

    /// The CA pinned for this endpoint -- `host` and `port` as the
    /// connection dials them -- and only that one: a `host:8443` context's
    /// CA never anchors a handshake to `host` (443) or `host:6443`.
    public func ca(for host: String, port: Int, profileID: UUID) -> SecCertificate? {
        let key = endpointKey(host: host, port: port)
        lock.lock(); defer { lock.unlock() }
        return perProfile[profileID]?[key]
    }

    /// PEM bundle → DER → SecCertificate (first cert). Handles both
    /// single-cert PEMs and bundles with multiple BEGIN/END blocks
    /// concatenated (intermediate + root).
    private static func parseFirstCertPEM(_ pem: String) -> SecCertificate? {
        let begin = "-----BEGIN CERTIFICATE-----"
        let end   = "-----END CERTIFICATE-----"
        guard let beginRange = pem.range(of: begin),
              let endRange   = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex)
        else { return nil }
        let body = pem[beginRange.upperBound..<endRange.lowerBound]
            .components(separatedBy: .whitespacesAndNewlines).joined()
        guard let der = Data(base64Encoded: body) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }
}

// MARK: - User-pinned upstream certificate fingerprints

/// Trust decision for an upstream the user pinned by certificate fingerprint
/// (Guardrails → Trusted upstream certificates; GitHub issue #65). Shared by
/// the URLSession path (`ClientCertChallengeDelegate`) and the raw upgrade
/// path (`TLSClientStream`) so `kubectl exec` / WebSockets reach the same
/// verdict as ordinary requests.
public enum PinnedUpstreamCertificate {
    /// SHA-256 (lowercase hex) of the leaf certificate `trust` carries.
    public static func leafFingerprint(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        return TrustedUpstreamCertificate.fingerprint(
            ofDER: SecCertificateCopyData(leaf) as Data)
    }

    /// Whether the upstream's leaf certificate is one the user pinned for
    /// this host. Only the LEAF counts: the rest of a presented chain is
    /// whatever the server chose to send, and matching a CA cert it merely
    /// includes (without checking signatures) would let an impostor append
    /// the genuine CA to its own chain. An exact leaf pin needs no chain,
    /// name or validity check — it is the certificate the user vouched for.
    public static func matches(_ trust: SecTrust, fingerprints: Set<String>, host: String) -> Bool {
        guard !fingerprints.isEmpty, let fp = leafFingerprint(trust) else { return false }
        guard fingerprints.contains(fp) else {
            FileHandle.standardError.write(Data(
                "[mitm] \(host): leaf certificate \(fp) is not a pinned certificate for this host — using normal validation\n".utf8))
            return false
        }
        FileHandle.standardError.write(Data(
            "[mitm] \(host): leaf certificate matches a user-pinned fingerprint — trusted\n".utf8))
        return true
    }
}

// MARK: - Pinned cluster-CA trust evaluation

/// Server-trust evaluation against a user-pinned cluster CA, shared by
/// the two upstream TLS paths: `ClientCertChallengeDelegate` (URLSession,
/// used for ordinary requests) and `TLSClientStream` (the raw
/// HTTP-upgrade fast path used by `kubectl exec`). Both must reach the
/// same verdict — a host that `kubectl get` can talk to is a host
/// `kubectl exec` must be able to talk to.
public enum PinnedClusterTrust {
    /// Evaluate `trust` for `host`, anchored exclusively at `ca`.
    /// Returns true iff the server cert chains to the pinned CA and
    /// binds to `host`.
    public static func evaluate(_ trust: SecTrust, ca: SecCertificate, host: String) -> Bool {
        // Anchor exclusively against the user-supplied CA — the private
        // k8s root almost never chains to macOS's bundled roots, and
        // falling back would defeat the override.
        SecTrustSetAnchorCertificates(trust, [ca] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        // Use the SSL policy with hostname binding. BasicX509 alone would
        // let any cert chained to the same pinned CA satisfy a request for
        // any hostname under that CA — fine for single-cert clusters, fatal
        // for any cluster with kubelet / etcd / sibling-API certs under the
        // same root. Apple's max-validity / CT restrictions only apply when
        // chaining to system roots; against a custom anchor with
        // anchorCertificatesOnly=true the long self-signed cluster cert
        // lifetimes are accepted.
        let policy = SecPolicyCreateSSL(true, host as CFString)
        SecTrustSetPolicies(trust, [policy] as CFArray)
        var err: CFError?
        if SecTrustEvaluateWithError(trust, &err) { return true }
        if acceptPinnedDespiteValidityPeriod(trust, host: host) {
            // The user explicitly pinned this cluster CA, so Apple's 398-day
            // SSL max-validity policy shouldn't reject the long-lived
            // self-signed kube-apiserver cert it issued. We re-checked with a
            // Basic X.509 policy (chain-to-pinned-anchor + not expired,
            // *without* the SSL-only 398-day rule) plus a best-effort
            // hostname match, so this isn't a blanket bypass.
            FileHandle.standardError.write(Data(
                "[mitm] \(host): cert chains to the pinned cluster CA (Basic X.509 ok); accepting despite Apple's 398-day SSL max-validity rule\n".utf8))
            return true
        }
        let reason = (err as Error?).map { "\($0)" } ?? "unknown"
        FileHandle.standardError.write(Data(
            "[mitm] trust eval failed for \(host) using registered CA: \(reason)\n".utf8))
        return false
    }

    /// Accept a server cert that the SSL policy rejected *only* because of
    /// Apple's 398-day max-validity rule (which can fire on any cert in the
    /// chain — the long-lived self-signed cluster CA or the API server leaf).
    ///
    /// We re-evaluate the same trust (anchors still pinned to the user's
    /// cluster CA) with a **Basic X.509** policy, which checks chain-to-anchor
    /// and per-cert temporal validity (expired / not-yet-valid) but does NOT
    /// apply the SSL-only 398-day span rule. If that passes, the cert really
    /// does chain to the CA the user pinned for this host and isn't expired.
    /// Basic X.509 skips hostname binding, so we re-add it ourselves
    /// (best-effort) against the leaf's SANs — only refusing on a positive
    /// mismatch, never on a parsing gap.
    static func acceptPinnedDespiteValidityPeriod(_ trust: SecTrust, host: String) -> Bool {
        let basic = SecPolicyCreateBasicX509()
        SecTrustSetPolicies(trust, [basic] as CFArray)
        var err: CFError?
        guard SecTrustEvaluateWithError(trust, &err) else { return false }
        // Index 0 of the evaluated chain is the leaf. (SecTrustGetCertificateAtIndex
        // was deprecated in macOS 12; SecTrustCopyCertificateChain is the
        // replacement and returns the full chain leaf-first.)
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return true }
        return hostnameMatch(leaf, host: host) != .mismatch
    }

    private enum HostMatch { case match, mismatch, noSANs }

    /// Best-effort hostname/IP match against the leaf cert's SANs. Returns
    /// `.noSANs` (treated as acceptable) when we can't read SANs, so a parsing
    /// limitation never blocks a connection that already chained to the pinned
    /// CA.
    private static func hostnameMatch(_ cert: SecCertificate, host: String) -> HostMatch {
        guard let values = SecCertificateCopyValues(
                cert, [kSecOIDSubjectAltName] as CFArray, nil) as? [CFString: Any],
              let san = values[kSecOIDSubjectAltName] as? [CFString: Any],
              let entries = san[kSecPropertyKeyValue] as? [[CFString: Any]] else {
            return .noSANs
        }
        let target = host.lowercased()
        let targetIsIP = target.allSatisfy { $0.isNumber || $0 == "." || $0 == ":" }
        var sawAny = false
        for entry in entries {
            guard let value = (entry[kSecPropertyKeyValue] as? String)?.lowercased() else { continue }
            let label = (entry[kSecPropertyKeyLabel] as? String)?.lowercased() ?? ""
            sawAny = true
            if targetIsIP {
                if label.contains("ip"), value == target { return .match }
            } else if label.contains("dns") || label.contains("name") {
                if value == target { return .match }
                if value.hasPrefix("*.") {
                    let suffix = value.dropFirst(1)            // ".example.com"
                    if target.hasSuffix(suffix),
                       !target.dropLast(suffix.count).contains(".") { return .match }
                }
            }
        }
        return sawAny ? .mismatch : .noSANs
    }
}

// MARK: - Kubeconfig materialization + secret extraction

/// Builds the synthetic kubeconfig file we drop into the VM and
/// registers the matching real credentials with the proxy.
@MainActor
public final class KubeconfigMaterializer {
    public init() {}

    /// One materialized kubeconfig: the YAML to drop in the VM, plus
    /// the swap-map / identity entries the proxy needs to substitute
    /// real credentials on the wire.
    public struct Materialized: Sendable {
        public var yaml: String
        public var bearerSwaps: [BearerSwap]
        public var clientIdentities: [ClientIdentitySpec]
        public var execContexts: [ExecContext]
        /// Per-host CA PEMs the proxy must trust when talking to the
        /// upstream API server. Empty when the cluster's API server uses
        /// a publicly-trusted cert (rare for on-prem k8s, common for
        /// managed services).
        public var clusterCAs: [(host: String, caPEM: String)]
    }

    public struct ClientIdentitySpec: Sendable {
        public let host: String
        public let identity: SecIdentity
        public let consentCredentialID: String?
        public let consentDisplayName: String?
    }

    public struct BearerSwap: Sendable {
        public let host: String
        public let fakeToken: String
        public let realToken: String
        /// `ConsentBroker` ID when the source kubeconfig entry is
        /// flagged for approval; nil = no gate.
        public let consentCredentialID: String?
        public let consentDisplayName: String?
    }

    public struct ExecContext: Sendable, Equatable {
        public let entryID: UUID
        public let host: String
        public let fakeToken: String
        public let command: String
        public let args: [String]
        public let refreshSeconds: Int
    }

    /// Walk the profile's kubeconfigs, build a single combined YAML,
    /// hand back the swap entries + client identities. Pure function —
    /// callers thread the result into the swap map / identity registry
    /// / exec poller before VM start.
    ///
    /// `reusingExec`: the exec contexts in force (a live refresh). An exec
    /// entry whose plugin, arguments and host are unchanged keeps its fake,
    /// so the guest's kubeconfig keeps naming the token the poller already
    /// resolved rather than a new one with nothing behind it yet.
    public func materialize(profile: Profile,
                            bromureCAPEM: String,
                            directClusters: [KubeDirectCluster] = [],
                            reusingExec: [ExecContext] = []) -> Materialized {
        var contexts: [String] = []
        var clusters: [String] = []
        var users: [String] = []
        var bearerSwaps: [BearerSwap] = []
        var identities: [ClientIdentitySpec] = []
        var execContexts: [ExecContext] = []
        var clusterCAs: [(String, String)] = []

        // Bromure-run clusters (sibling node VMs on the VM LAN): real CA +
        // admin cert, reached directly — the switch never intercepts
        // on-subnet traffic, so nothing here is proxied or swapped.
        for direct in directClusters {
            let ctx = direct.contextName
            clusters.append("""
            - name: \(ctx)
              cluster:
                server: \(direct.serverURL)
                certificate-authority-data: \(direct.caData)
            """)
            contexts.append("""
            - name: \(ctx)
              context:
                cluster: \(ctx)
                user: \(ctx)-admin
            """)
            users.append("""
            - name: \(ctx)-admin
              user:
                client-certificate-data: \(direct.clientCertData)
                client-key-data: \(direct.clientKeyData)
            """)
        }

        for entry in profile.kubeconfigs {
            let safeName = entry.name.isEmpty ? entry.id.uuidString.prefix(8).lowercased() : entry.name
            let cluster = "cluster-\(safeName)"
            let user    = "user-\(safeName)"

            // The VM kubeconfig MUST trust the proxy's cert (signed by
            // Bromure CA), not the upstream cluster's own CA — kubectl
            // talks to the proxy, not the API server directly. The
            // cluster's real CA, when supplied, is forwarded separately
            // so the proxy can verify the upstream API server.
            let caData = Data(bromureCAPEM.utf8).base64EncodedString()
            if !entry.caCertPEM.isEmpty, !entry.hostPattern.isEmpty {
                clusterCAs.append((entry.hostPattern, entry.caCertPEM))
            }

            // Cluster block
            clusters.append("""
            - name: \(cluster)
              cluster:
                server: \(entry.serverURL)
                certificate-authority-data: \(caData)
            """)

            // Context block
            var ctxBody = "    cluster: \(cluster)\n    user: \(user)"
            if !entry.namespace.isEmpty {
                ctxBody += "\n    namespace: \(entry.namespace)"
            }
            contexts.append("""
            - name: \(safeName)
              context:
            \(ctxBody)
            """)

            let consentID: String? = entry.requireApproval
                ? ConsentCredentialID.kubeconfig(entry.id) : nil
            let consentDisplay = entry.name.isEmpty
                ? "kubeconfig context" : "kubeconfig “\(entry.name)”"

            // User block — swap by auth flavour.
            switch entry.auth {
            case .bearerToken(let realToken):
                let fake = makeFakeToken()
                bearerSwaps.append(BearerSwap(
                    host: entry.tokenScope,
                    fakeToken: fake, realToken: realToken,
                    consentCredentialID: consentID,
                    consentDisplayName: consentDisplay))
                users.append("""
                - name: \(user)
                  user:
                    token: \(fake)
                """)

            case .clientCert(let certPEM, let keyPEM):
                // Real cert + key get registered with the proxy as
                // a SecIdentity for upstream mTLS. The VM gets a
                // throwaway pair so kubectl can load valid PEM.
                if let id = makeSecIdentity(certPEM: certPEM, keyPEM: keyPEM) {
                    identities.append(ClientIdentitySpec(
                        host: entry.hostPattern,
                        identity: id,
                        consentCredentialID: consentID,
                        consentDisplayName: consentDisplay))
                }
                let throwaway = makeThrowawayClientCert(commonName: user)
                let throwawayCert = Data(throwaway.cert.utf8).base64EncodedString()
                let throwawayKey  = Data(throwaway.key.utf8).base64EncodedString()
                users.append("""
                - name: \(user)
                  user:
                    client-certificate-data: \(throwawayCert)
                    client-key-data: \(throwawayKey)
                """)

            case .execPlugin(let cmd, let args, let secs):
                // Treat exec as a token-auth in the synthetic
                // kubeconfig — VM never actually runs the exec
                // plugin, the host poller does. Initial fake is a
                // placeholder; the poller updates the real value
                // before kubectl needs it.
                let fake = reusingExec.first {
                    $0.entryID == entry.id && $0.host == entry.tokenScope && $0.command == cmd && $0.args == args
                }?.fakeToken ?? makeFakeToken()
                bearerSwaps.append(BearerSwap(
                    host: entry.tokenScope,
                    fakeToken: fake, realToken: "",
                    consentCredentialID: consentID,
                    consentDisplayName: consentDisplay))
                execContexts.append(ExecContext(
                    entryID: entry.id,
                    host: entry.tokenScope,
                    fakeToken: fake,
                    command: cmd, args: args,
                    refreshSeconds: max(60, secs)))
                users.append("""
                - name: \(user)
                  user:
                    token: \(fake)
                """)
            }
        }

        // Imported contexts keep the current-context slot they always had; a
        // bromure cluster takes it only when nothing was imported.
        let firstCtx = (profile.kubeconfigs.first?.name).map { $0.isEmpty ? "" : $0 }
            ?? directClusters.first?.contextName ?? ""
        let yaml = """
        apiVersion: v1
        kind: Config
        # Generated by Bromure Agentic Coding — do not edit.
        # Real credentials live on the macOS host; this file holds
        # synthetic stand-ins. The MITM proxy substitutes real values
        # on the wire when the VM talks to these clusters.
        current-context: \(firstCtx)
        clusters:
        \(clusters.joined(separator: "\n"))
        contexts:
        \(contexts.joined(separator: "\n"))
        users:
        \(users.joined(separator: "\n"))
        """

        return Materialized(yaml: yaml, bearerSwaps: bearerSwaps,
                            clientIdentities: identities,
                            execContexts: execContexts,
                            clusterCAs: clusterCAs)
    }

    // MARK: - Fakes

    private func makeFakeToken() -> String {
        let bytes = randomBytes(32).map { String(format: "%02x", $0) }.joined()
        return "brm-k8s-\(bytes)"
    }

    /// Self-signed throwaway cert + matching key for the VM's
    /// kubeconfig. kubectl requires loadable PEM; the bytes never
    /// authenticate anything (the proxy doesn't ask for client
    /// certs and re-handshakes upstream with the real identity).
    private struct Throwaway {
        var cert: String
        var key: String
    }
    private func makeThrowawayClientCert(commonName: String) -> Throwaway {
        do {
            // ONE P256 key, used both for signing the cert AND for
            // the PEM we hand back. Two keys = mismatch + kubectl
            // rejects on load.
            let cryptoKey = P256.Signing.PrivateKey()
            let key = Certificate.PrivateKey(cryptoKey)
            let pubKey = Certificate.PublicKey(cryptoKey.publicKey)
            let subject = try DistinguishedName { CommonName(commonName) }
            let now = Date()
            let serial = Certificate.SerialNumber(bytes: Array(randomBytes(20)))
            let cert = try Certificate(
                version: .v3,
                serialNumber: serial,
                publicKey: pubKey,
                notValidBefore: now.addingTimeInterval(-60),
                notValidAfter:  now.addingTimeInterval(365 * 86_400),
                issuer: subject,
                subject: subject,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true, keyEncipherment: true))
                    try ExtendedKeyUsage([.clientAuth])
                },
                issuerPrivateKey: key
            )
            let certPEM = try cert.serializeAsPEM().pemString
            return Throwaway(cert: certPEM, key: cryptoKey.pemRepresentation)
        } catch {
            return Throwaway(
                cert: "-----BEGIN CERTIFICATE-----\nINVALID\n-----END CERTIFICATE-----\n",
                key: "-----BEGIN PRIVATE KEY-----\nINVALID\n-----END PRIVATE KEY-----\n")
        }
    }

    /// Build a SecIdentity from PEM cert + PEM key. PKCS#12 round-trip
    /// is the simplest cross-version path: assemble cert + key into a
    /// p12, import, fish out the identity. We use the SecIdentityCreate
    /// SPI from CertCache.swift instead — already proven.
    private func makeSecIdentity(certPEM: String, keyPEM: String) -> SecIdentity? {
        // Decode the PEM cert
        guard let certData = pemDecode(certPEM, marker: "CERTIFICATE"),
              let secCert = SecCertificateCreateWithData(nil, certData as CFData) else {
            return nil
        }
        guard let key = makeSecKey(keyPEM: keyPEM) else { return nil }

        guard let identity = bromure_SecIdentityCreate(nil, secCert, key) else {
            return nil
        }
        return identity.takeRetainedValue()
    }

    /// SecKeyCreateWithData takes PKCS#1 DER for RSA and X9.63
    /// (`04 || X || Y || K`) for EC, not SEC1 or PKCS#8 PEM.
    private func makeSecKey(keyPEM: String) -> SecKey? {
        let ecAttrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                        kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        let rsaAttrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                         kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        let candidates: [(Data, [CFString: Any])] = [
            ((try? P256.Signing.PrivateKey(pemRepresentation: keyPEM))?.x963Representation, ecAttrs),
            ((try? P384.Signing.PrivateKey(pemRepresentation: keyPEM))?.x963Representation, ecAttrs),
            ((try? P521.Signing.PrivateKey(pemRepresentation: keyPEM))?.x963Representation, ecAttrs),
            ((try? _RSA.Signing.PrivateKey(unsafePEMRepresentation: keyPEM))?.derRepresentation, rsaAttrs),
        ].compactMap { data, attrs in data.map { ($0, attrs) } }
        for (data, attrs) in candidates {
            if let k = SecKeyCreateWithData(data as CFData, attrs as CFDictionary, nil) { return k }
        }
        return nil
    }

    /// Strip `-----BEGIN X-----` / `-----END X-----` and base64-decode
    /// the body. Returns nil if the marker isn't found.
    private func pemDecode(_ pem: String, marker: String) -> Data? {
        let begin = "-----BEGIN \(marker)-----"
        let end   = "-----END \(marker)-----"
        guard let beginRange = pem.range(of: begin),
              let endRange   = pem.range(of: end, range: beginRange.upperBound..<pem.endIndex) else {
            return nil
        }
        let b64 = pem[beginRange.upperBound..<endRange.lowerBound]
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        return Data(base64Encoded: b64)
    }
}

// MARK: - Exec poller

/// Background poller that runs each kubeconfig's exec plugin every
/// `refreshSeconds` and pushes the resulting token into the swap map.
/// Lifetime is bound to the session — start on launch, stop on close.
@MainActor
public final class ExecCredentialPoller {
    /// One task per workspace and kubeconfig entry. Keyed by the entry
    /// alone, a workspace's live refresh cancelled and took over another
    /// workspace's poller for an entry with the same id (a duplicated
    /// workspace's), whose token then froze until it expired (Finding
    /// CWE-362, "A live kubeconfig refresh cancels another workspace's
    /// exec poller when entry ids match").
    private struct Key: Hashable { let profileID: UUID; let entryID: UUID }
    /// A poller: its context, its generation, its task. Only the current
    /// generation writes a token: a run whose plugin outlived its poller
    /// (stopped or replaced while it ran) wrote its older token over the
    /// newer one on the same reused fake (Finding CWE-362, "A cancelled kube
    /// exec poll writes an older token onto the reused fake").
    private struct Running { let ctx: KubeconfigMaterializer.ExecContext; let generation: Int; let task: Task<Void, Never> }
    private let lock = NSLock()
    private var tasks: [Key: Running] = [:]
    private var generation = 0

    public init() {}

    /// Make `profileID`'s pollers `contexts`: one whose context is unchanged
    /// keeps running (a live push no longer overlaps two runs of its
    /// plugin), a changed one restarts, one no longer listed stops.
    public func sync(_ contexts: [KubeconfigMaterializer.ExecContext],
                     profileID: UUID,
                     swapper: TokenSwapper) {
        let keep = Set(contexts.map(\.entryID))
        lock.lock()
        for key in tasks.keys where key.profileID == profileID && !keep.contains(key.entryID) {
            tasks.removeValue(forKey: key)?.task.cancel()
        }
        lock.unlock()
        start(contexts, profileID: profileID, swapper: swapper)
    }

    public func start(_ contexts: [KubeconfigMaterializer.ExecContext],
                      profileID: UUID,
                      swapper: TokenSwapper) {
        lock.lock(); defer { lock.unlock() }
        for ctx in contexts {
            let key = Key(profileID: profileID, entryID: ctx.entryID)
            if let running = tasks[key], running.ctx == ctx { continue }
            tasks[key]?.task.cancel()
            generation += 1
            let gen = generation
            let task = Task { [weak self, weak swapper] in
                guard self != nil else { return }
                while !Task.isCancelled {
                    let token = await Self.runExec(command: ctx.command, args: ctx.args)
                    if let token, let swapper, let self {
                        // Checked and written under one lock: a run that
                        // outlived its poller writes nothing.
                        self.ifCurrent(key, gen) {
                            Self.updateSwap(swapper: swapper,
                                            profileID: profileID,
                                            host: ctx.host,
                                            fake: ctx.fakeToken,
                                            real: token)
                            FileHandle.standardError.write(Data(
                                "[k8s-exec] refreshed token for \(ctx.host) (\(ctx.command))\n".utf8))
                        }
                    }
                    try? await Task.sleep(for: .seconds(Double(ctx.refreshSeconds)))
                }
            }
            tasks[key] = Running(ctx: ctx, generation: gen, task: task)
        }
    }

    private func ifCurrent(_ key: Key, _ gen: Int, _ write: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard tasks[key]?.generation == gen, !Task.isCancelled else { return }
        write()
    }

    /// Stop one workspace's pollers, and only its: a workspace closing
    /// used to stop every running workspace's exec-credential refresh.
    public func stopAll(profileID: UUID) {
        lock.lock(); defer { lock.unlock() }
        for key in tasks.keys where key.profileID == profileID {
            tasks.removeValue(forKey: key)?.task.cancel()
        }
    }

    /// The kubeconfig entries being refreshed for `profileID`.
    public func entries(for profileID: UUID) -> Set<UUID> {
        lock.lock(); defer { lock.unlock() }
        return Set(tasks.keys.filter { $0.profileID == profileID }.map(\.entryID))
    }

    public func stopAll() {
        lock.lock(); defer { lock.unlock() }
        for (_, r) in tasks { r.task.cancel() }
        tasks.removeAll()
    }

    /// Spawn the exec plugin, decode its `ExecCredential` JSON, return
    /// the token. nil on any failure (network, JSON, missing token).
    private static func runExec(command: String, args: [String]) async -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: command)
        p.arguments = args
        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr
        do {
            try p.run()
        } catch {
            FileHandle.standardError.write(Data(
                "[k8s-exec] failed to spawn \(command): \(error)\n".utf8))
            return nil
        }
        // Wait off-thread.
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                p.waitUntilExit()
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let status = json["status"] as? [String: Any],
                      let token = status["token"] as? String,
                      !token.isEmpty else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: token)
            }
        }
    }

    /// Replace the entry in the swap map for `(profileID, fake)` with
    /// the new real value. Uses the swapper's existing setMap surface
    /// since there's no per-entry mutator.
    private static func updateSwap(swapper: TokenSwapper, profileID: UUID,
                                   host: String, fake: String, real: String) {
        // We don't have public access to the current map — a simple
        // additive setEntry would let us avoid this dance. For v1
        // we let the proxy's runtime swap-map carry the latest value
        // by appending; old entries with the same fake get
        // overwritten by the lookup-by-fake nature of the swap.
        // The entry as the map has it (consent gate, header, paths), with the
        // new token. One the map no longer has (the kubeconfig was removed)
        // isn't put back. Atomic: a mint or a refresh landing meanwhile is
        // kept (`updateMap`).
        swapper.updateMap(for: profileID) { current in
            var entries = current
            guard let prior = entries.first(where: { $0.fake == fake && $0.host == host }) else { return nil }
            entries.removeAll { $0.fake == fake && $0.host == host }
            entries.append(prior.withReal(real))
            return entries
        }
    }
}

// MARK: - SecIdentity SPI bridge

// Declared again here because the one in CertCache.swift is private
// to that file. @_silgen_name with same target → linker collapses
// them, so two identical declarations are safe.
@_silgen_name("SecIdentityCreate")
private func bromure_SecIdentityCreate(
    _ allocator: CFAllocator?,
    _ certificate: SecCertificate,
    _ privateKey: SecKey
) -> Unmanaged<SecIdentity>?
