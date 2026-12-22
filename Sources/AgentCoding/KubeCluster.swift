import Foundation
import Observation
#if canImport(Glibc)
import Glibc    // open / write / rename / unlink
#endif

// MARK: - Kubernetes clusters (shared models)
//
// A Kubernetes cluster is a SHARED machine resource: a set of node VMs
// bromure boots next to the workspaces on the same virtual LAN, running k3s,
// with the cluster's kubeconfig handed to every workspace the cluster's
// access list allows. These models are pure Foundation + Observation so the
// iOS/visionOS client compiles them and the fat-client mirror can reconcile
// the host's `/state` snapshot into the same store the local sidebar reads.
//
// Persisted: `KubeCluster` (spec, node records, access list) in
// ~/Library/Application Support/BromureAC/kube/clusters.json.
// Runtime: `KubeClusterStatus` (phase, probe, load-balancer endpoints) —
// owned by the host's `KubeClusterEngine`, mirrored to clients.

/// How Services of type LoadBalancer get an address.
public enum KubeLoadBalancerKind: String, Codable, CaseIterable, Sendable {
    /// Bromure's own: the cluster stays on the internal VM LAN, and each
    /// LoadBalancer port is published on this Mac's physical LAN address —
    /// the host listens there and relays into the cluster. Reachable from
    /// the LAN, the Mac, and every workspace.
    case bromure
    /// MetalLB in Layer-2 mode with a pool carved out of the VM subnet.
    /// Reachable from the workspaces and this Mac only.
    case metallb
    /// No LoadBalancer implementation (NodePort / ClusterIP only).
    case none

    public var displayName: String {
        switch self {
        case .bromure: return "Bromure LAN load balancer"
        case .metallb: return "MetalLB, VM network only"
        case .none:    return "None (NodePort only)"
        }
    }

    /// What each choice means, for the sheet and the agents' briefing.
    public var summary: String {
        switch self {
        case .bromure:
            return "Published on this Mac's LAN address by port, or on spare LAN addresses from a pool. Reachable from your LAN, this Mac and the workspaces."
        case .metallb:
            return "Layer-2 MetalLB hands out addresses from the VM network (a range kept out of its DHCP). Reachable from the workspaces and this Mac; nothing is exposed on your LAN."
        case .none:
            return "Services of type LoadBalancer stay pending; use NodePort or ClusterIP."
        }
    }
}

/// A Synology NAS providing persistent volumes through Synology's CSI
/// driver (iSCSI LUNs or SMB shares carved out of a DSM volume). The DSM
/// password is never in this record — it's kept encrypted next to the
/// cluster and only ever lands in the cluster's own Secret.
public struct KubeSynologySpec: Codable, Equatable, Sendable {
    public enum TransportKind: String, Codable, CaseIterable, Sendable {
        case iscsi, smb
        public var displayName: String { self == .iscsi ? "iSCSI (block LUNs)" : "SMB (shared folders)" }
    }
    /// DSM address (IP or hostname).
    public var host: String = ""
    /// DSM management port: 5000 (HTTP) or 5001 (HTTPS).
    public var port: Int = 5000
    public var https: Bool = false
    public var username: String = ""
    /// DSM volumes to carve storage from, comma-separated ("/volume1,
    /// /volume3") — one storage class per volume, the first one default.
    /// Empty = one class without a location: the driver then picks a DSM
    /// volume with free space itself (the documented default).
    public var location: String = ""
    public var protocolKind: TransportKind = .iscsi
    public var fsType: String = "ext4"

    public init() {}

    public var isConfigured: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The driver's `client-info.yml` (DSM connection details).
    public func clientInfoYAML(password: String) -> String {
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        return """
        ---
        clients:
          - host: \(q(host.trimmingCharacters(in: .whitespaces)))
            port: \(port)
            https: \(https ? "true" : "false")
            username: \(q(username.trimmingCharacters(in: .whitespaces)))
            password: \(q(password))

        """
    }

    /// The DSM volumes named in `location`, normalized ("/volumeN").
    public var volumes: [String] {
        location.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix("/") ? $0 : "/" + $0 }
    }

    /// Storage class names the cluster gets: `bromure-synology` when the
    /// driver picks the volume, else `bromure-synology-<volume>` each.
    public var storageClassNames: [String] {
        let v = volumes
        return v.isEmpty ? ["bromure-synology"] : v.map { "bromure-synology-" + $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() }
    }

    /// Secret holding the SMB mount credentials (node-stage secret).
    public static let smbSecretName = "synology-smb-credentials"
    public static let namespace = "synology-csi"

    /// The StorageClasses the cluster gets, one per volume (or one unpinned
    /// class), the first one default. Multi-document YAML.
    public func storageClassesYAML() -> String {
        let dsm = host.trimmingCharacters(in: .whitespaces)
        let names = storageClassNames
        let locs: [String?] = volumes.isEmpty ? [nil] : volumes
        var docs: [String] = []
        for (i, loc) in locs.enumerated() {
            var params = "  fsType: '\(fsType)'\n  dsm: '\(dsm)'\n  protocol: '\(protocolKind.rawValue)'\n"
            if let loc { params += "  location: '\(loc)'\n" }
            if protocolKind == .smb {
                params += "  csi.storage.k8s.io/node-stage-secret-name: '\(Self.smbSecretName)'\n"
                params += "  csi.storage.k8s.io/node-stage-secret-namespace: '\(Self.namespace)'\n"
            }
            docs.append("""
            apiVersion: storage.k8s.io/v1
            kind: StorageClass
            metadata:
              name: \(names[i])
              annotations:
                storageclass.kubernetes.io/is-default-class: "\(i == 0 ? "true" : "false")"
            provisioner: csi.san.synology.com
            parameters:
            \(params.trimmingCharacters(in: .newlines))
            reclaimPolicy: Delete
            allowVolumeExpansion: true
            volumeBindingMode: Immediate
            """)
        }
        return docs.joined(separator: "\n---\n") + "\n"
    }
}

/// The local cloud emulators a cluster can host: the floci family
/// (floci-io on GitHub, MIT), one Deployment each behind a LoadBalancer
/// Service on its own port, state on the cluster's default storage class.
/// The node script installs them by `rawValue`; the probe reports them
/// under the same key.
public enum KubeCloudEmulator: String, Codable, CaseIterable, Sendable, Identifiable {
    case aws, azure, gcp, oci

    public var id: String { rawValue }

    /// The floci project (also the image, namespace, Deployment and
    /// Service name in the cluster).
    public var project: String {
        switch self {
        case .aws:   return "floci"
        case .azure: return "floci-az"
        case .gcp:   return "floci-gcp"
        case .oci:   return "floci-oci"
        }
    }
    public var namespace: String { project }
    public var serviceName: String { project }

    /// The Docker Hub repository ("floci/floci-az").
    public var repository: String { "floci/" + project }

    /// "floci/floci-az:0.13.0"
    public func image(tag: String) -> String { repository + ":" + tag }

    /// A pin as the owner typed it — a bare tag ("2.1.0") or a full image
    /// reference (anything with a "/") — as the image to run; nil when
    /// empty (or malformed), meaning the latest release at setup.
    public func imageReference(pin: String?) -> String? {
        guard let pin = pin?.trimmingCharacters(in: .whitespaces), !pin.isEmpty, Self.isValidPin(pin) else { return nil }
        return pin.contains("/") ? pin : image(tag: pin)
    }

    /// A pin is a tag or an image reference: ASCII letters, digits and
    /// `. _ - : / @` only — no spaces, commas or "=" (the node script gets
    /// the emulators as a `kind=image` comma list). Empty is fine.
    public static func isValidPin(_ pin: String?) -> Bool {
        guard let pin = pin?.trimmingCharacters(in: .whitespaces), !pin.isEmpty else { return true }
        return pin.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-:/@".unicodeScalars.contains($0))
        }
    }

    /// The port the emulator answers on (floci's upstream defaults).
    public var port: Int {
        switch self {
        case .aws:   return 4566
        case .azure: return 4577
        case .gcp:   return 4588
        case .oci:   return 4599
        }
    }

    /// The cloud, as people name it.
    public var cloudName: String {
        switch self {
        case .aws:   return "AWS"
        case .azure: return "Azure"
        case .gcp:   return "Google Cloud"
        case .oci:   return "Oracle Cloud"
        }
    }

    /// "AWS emulator" — the add-on's name in the UI (a localization key).
    public var displayName: String { cloudName + " emulator" }

    /// "AWS emulator (floci)" — the sheet's toggle (a localization key).
    public var toggleLabel: String { displayName + " (" + project + ")" }

    /// Short tag for one-line summaries.
    public var shortName: String {
        switch self {
        case .aws:   return "AWS"
        case .azure: return "Azure"
        case .gcp:   return "GCP"
        case .oci:   return "OCI"
        }
    }

    /// The headline services it emulates (there are more) — product names,
    /// so not localized.
    public var services: String {
        switch self {
        case .aws:   return "S3, DynamoDB, SQS, SNS, Lambda, API Gateway, Step Functions, EventBridge, Cognito"
        case .azure: return "Blob, Queue and Table Storage, Cosmos DB, Key Vault, Service Bus, Event Hubs, Event Grid, Functions, Azure SQL, App Configuration"
        case .gcp:   return "Cloud Storage, Pub/Sub, Firestore, Datastore, Secret Manager, Cloud KMS, Cloud Run, Cloud Functions, Cloud Tasks, Cloud SQL, BigQuery"
        case .oci:   return "Object Storage, Queue, Streaming, Vault, KMS, Secrets, Functions, Identity, OKE"
        }
    }

    /// The services that spawn containers on the node's Docker (best effort).
    public var containerBackedServices: String {
        switch self {
        case .aws:   return "Lambda, RDS, …"
        case .azure: return "Functions, Event Hubs, Cosmos DB engines, …"
        case .gcp:   return "Cloud Run, Cloud SQL, Managed Kafka, …"
        case .oci:   return "Functions, OKE, …"
        }
    }

    /// Shell line that points the cloud's CLI and SDKs at `endpoint`.
    public func clientSetup(endpoint: String) -> String {
        switch self {
        case .aws:
            return "export AWS_ENDPOINT_URL=\(endpoint) AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1"
        case .azure:
            return "export AZURE_STORAGE_CONNECTION_STRING=\"DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=\(Self.azuriteKey);BlobEndpoint=\(endpoint)/devstoreaccount1;QueueEndpoint=\(endpoint)/devstoreaccount1;TableEndpoint=\(endpoint)/devstoreaccount1\""
        case .gcp:
            let host = Self.hostPort(endpoint)
            return "export STORAGE_EMULATOR_HOST=\(endpoint) PUBSUB_EMULATOR_HOST=\(host) FIRESTORE_EMULATOR_HOST=\(host) DATASTORE_EMULATOR_HOST=\(host) SECRET_MANAGER_EMULATOR_HOST=\(host) FIREBASE_AUTH_EMULATOR_HOST=\(host) GOOGLE_CLOUD_PROJECT=floci-local"
        case .oci:
            return "oci --endpoint \(endpoint) os ns get   # any ~/.oci profile with any RSA key; region us-ashburn-1, namespace floci-local"
        }
    }

    /// The credentials story, one sentence (a localization key).
    public var credentialsNote: String {
        switch self {
        case .aws:   return "Any credentials work (a 12-digit access key id selects an account)."
        case .azure: return "The Azurite development account (devstoreaccount1 and its well-known key) works; credentials aren't validated. Cosmos DB, Key Vault and the other services answer under per-service paths of the same endpoint."
        case .gcp:   return "No credentials needed once the emulator variables are set; the default project is floci-local."
        case .oci:   return "Any OCI profile with any RSA key works (signatures are parsed, never verified); the default tenancy is ocid1.tenancy.oc1..flocilocal…, region us-ashburn-1."
        }
    }

    /// Azurite's well-known development storage key, which floci-az accepts.
    static let azuriteKey = "Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMh0=="

    /// "host:port" of an http(s) URL — what the Google emulator variables want.
    static func hostPort(_ url: String) -> String {
        var s = url
        for prefix in ["http://", "https://"] where s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        return s
    }
}

/// What the user tunes when creating a cluster.
public struct KubeClusterSpec: Codable, Equatable, Sendable {
    /// Total nodes. Node 1 is the control plane (and schedules workloads
    /// too); the others join as agents.
    public var nodeCount: Int = 1
    public var cpusPerNode: Int = 2
    public var memoryGBPerNode: Int = 4
    /// Longhorn distributed block storage (iSCSI-backed) on a dedicated
    /// data disk per node.
    public var storageEnabled: Bool = true
    /// Size of each node's data disk (sparse — only used blocks cost space).
    public var storageDiskGB: Int = 40
    /// MetalLB by default: addresses on the VM network, nothing published
    /// on the Mac's LAN unless the owner picks the LAN load balancer.
    /// (Records saved without the key predate the choice and keep the LAN
    /// load balancer they were created with — see `init(from:)`.)
    public var loadBalancer: KubeLoadBalancerKind = .metallb
    /// Keep k3s's bundled Traefik ingress controller.
    public var ingress: Bool = true
    /// Bromure LB only: spare addresses on the Mac's LAN handed to Services
    /// of type LoadBalancer ("10.0.0.20-10.0.0.29", "10.0.0.32/28", or a
    /// comma list). The host answers ARP for them itself, MetalLB-style;
    /// without a pool every Service shares the Mac's own address by port.
    public var lanPool: String? = nil
    /// Persistent volumes on a Synology NAS (Synology CSI). When set, its
    /// storage class becomes the default; Longhorn stays available by name.
    public var synology: KubeSynologySpec? = nil
    /// The local cloud emulators (`KubeCloudEmulator`): floci for AWS,
    /// floci-az for Azure, floci-gcp for Google Cloud, floci-oci for Oracle
    /// Cloud — each a Deployment behind a LoadBalancer Service on its port.
    public var awsEmulator: Bool = false
    public var azureEmulator: Bool = false
    public var gcpEmulator: Bool = false
    public var ociEmulator: Bool = false
    /// Per-emulator pin (`KubeCloudEmulator.rawValue` → a tag such as
    /// "2.1.0", or a full image reference). Absent = the latest release on
    /// Docker Hub, looked up when the cluster is set up; nothing is pinned
    /// in bromure itself.
    public var emulatorVersions: [String: String] = [:]

    public init() {}

    /// The emulators switched on, in `KubeCloudEmulator.allCases` order.
    public var emulators: [KubeCloudEmulator] { KubeCloudEmulator.allCases.filter { self[$0] } }

    /// The image an emulator is pinned to; nil = the latest release.
    public func emulatorImage(_ kind: KubeCloudEmulator) -> String? {
        kind.imageReference(pin: emulatorVersions[kind.rawValue])
    }

    /// Pin (or, with an empty string, unpin) an emulator's version.
    public mutating func setEmulatorVersion(_ version: String?, for kind: KubeCloudEmulator) {
        let v = version?.trimmingCharacters(in: .whitespaces) ?? ""
        emulatorVersions[kind.rawValue] = v.isEmpty ? nil : v
    }

    public subscript(emulator: KubeCloudEmulator) -> Bool {
        get {
            switch emulator {
            case .aws:   return awsEmulator
            case .azure: return azureEmulator
            case .gcp:   return gcpEmulator
            case .oci:   return ociEmulator
            }
        }
        set {
            switch emulator {
            case .aws:   awsEmulator = newValue
            case .azure: azureEmulator = newValue
            case .gcp:   gcpEmulator = newValue
            case .oci:   ociEmulator = newValue
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case nodeCount, cpusPerNode, memoryGBPerNode, storageEnabled, storageDiskGB,
             loadBalancer, ingress, lanPool, synology, awsEmulator, azureEmulator, gcpEmulator, ociEmulator,
             emulatorVersions
    }

    /// Every field has a default so specs saved before a field existed (and
    /// partial specs from the API) still decode.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeCount = try c.decodeIfPresent(Int.self, forKey: .nodeCount) ?? 1
        cpusPerNode = try c.decodeIfPresent(Int.self, forKey: .cpusPerNode) ?? 2
        memoryGBPerNode = try c.decodeIfPresent(Int.self, forKey: .memoryGBPerNode) ?? 4
        storageEnabled = try c.decodeIfPresent(Bool.self, forKey: .storageEnabled) ?? true
        storageDiskGB = try c.decodeIfPresent(Int.self, forKey: .storageDiskGB) ?? 40
        loadBalancer = try c.decodeIfPresent(KubeLoadBalancerKind.self, forKey: .loadBalancer) ?? .bromure
        ingress = try c.decodeIfPresent(Bool.self, forKey: .ingress) ?? true
        lanPool = try c.decodeIfPresent(String.self, forKey: .lanPool)
        synology = try c.decodeIfPresent(KubeSynologySpec.self, forKey: .synology)
        awsEmulator = try c.decodeIfPresent(Bool.self, forKey: .awsEmulator) ?? false
        azureEmulator = try c.decodeIfPresent(Bool.self, forKey: .azureEmulator) ?? false
        gcpEmulator = try c.decodeIfPresent(Bool.self, forKey: .gcpEmulator) ?? false
        ociEmulator = try c.decodeIfPresent(Bool.self, forKey: .ociEmulator) ?? false
        emulatorVersions = try c.decodeIfPresent([String: String].self, forKey: .emulatorVersions) ?? [:]
    }

    /// Any storage add-on that needs the iSCSI initiator on the nodes.
    public var needsISCSI: Bool { storageEnabled || synology?.isConfigured == true }

    public static let nodeRange = 1...8
    public static let cpuRange = 1...16
    public static let memoryRange = 2...64
    public static let storageRange = 10...2000

    /// Longhorn replica count that fits the cluster (never more than the
    /// node count; three is Longhorn's own default).
    public var storageReplicas: Int { max(1, min(3, nodeCount)) }

    /// Clamp every field into its supported range (the sheet's steppers do,
    /// but a fat client / API caller may not).
    public var clamped: KubeClusterSpec {
        var s = self
        s.nodeCount = min(max(s.nodeCount, Self.nodeRange.lowerBound), Self.nodeRange.upperBound)
        s.cpusPerNode = min(max(s.cpusPerNode, Self.cpuRange.lowerBound), Self.cpuRange.upperBound)
        s.memoryGBPerNode = min(max(s.memoryGBPerNode, Self.memoryRange.lowerBound), Self.memoryRange.upperBound)
        s.storageDiskGB = min(max(s.storageDiskGB, Self.storageRange.lowerBound), Self.storageRange.upperBound)
        return s
    }
}

/// Which workspaces get the cluster's kubeconfig (`~/.kube/config` in their
/// VM). `.all` includes workspaces created later; `.only` is an explicit
/// allow-list and must never be empty — at least one workspace can always
/// reach a cluster.
public enum KubeWorkspaceAccess: Codable, Equatable, Sendable {
    case all
    case only(Set<UUID>)

    public func allows(_ profileID: UUID) -> Bool {
        switch self {
        case .all: return true
        case .only(let ids): return ids.contains(profileID)
        }
    }

    /// Drop a deleted workspace. An allow-list that would become empty falls
    /// back to `.all` (the "at least one workspace" rule).
    public func removing(_ profileID: UUID) -> KubeWorkspaceAccess {
        guard case .only(var ids) = self else { return self }
        ids.remove(profileID)
        return ids.isEmpty ? .all : .only(ids)
    }

    private enum CodingKeys: String, CodingKey { case mode, ids }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "all"
        if mode == "only" {
            let ids = try c.decodeIfPresent([UUID].self, forKey: .ids) ?? []
            self = ids.isEmpty ? .all : .only(Set(ids))
        } else {
            self = .all
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .all:
            try c.encode("all", forKey: .mode)
        case .only(let ids):
            try c.encode("only", forKey: .mode)
            try c.encode(ids.sorted { $0.uuidString < $1.uuidString }, forKey: .ids)
        }
    }
}

public enum KubeNodeRole: String, Codable, Sendable {
    case server, agent
}

/// One node VM. `id` doubles as the synthetic profile id the VM boots under
/// (stable across boots: it keys the disk, MAC and machine identifier).
public struct KubeNodeRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var role: KubeNodeRole
    public var index: Int
    /// Last DHCP address the guest reported; the switch keeps leases per
    /// MAC so it rarely moves, but the engine re-checks on every boot.
    public var lastIP: String?

    public init(id: UUID = UUID(), name: String, role: KubeNodeRole, index: Int, lastIP: String? = nil) {
        self.id = id
        self.name = name
        self.role = role
        self.index = index
        self.lastIP = lastIP
    }
}

/// The persisted cluster record.
public struct KubeCluster: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var spec: KubeClusterSpec
    public var access: KubeWorkspaceAccess
    public var nodes: [KubeNodeRecord]
    /// Boot the cluster when bromure launches.
    public var autoStart: Bool
    /// Set once provisioning finished at least once — a cluster that never
    /// got there is re-provisioned on the next start instead of just booted.
    public var provisioned: Bool
    /// MetalLB pool ("a.b.c.d-a.b.c.e"), reserved on the switch's DHCP.
    public var metallbRange: String?

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(),
                spec: KubeClusterSpec, access: KubeWorkspaceAccess = .all,
                nodes: [KubeNodeRecord] = [], autoStart: Bool = true,
                provisioned: Bool = false, metallbRange: String? = nil) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.spec = spec
        self.access = access
        self.nodes = nodes
        self.autoStart = autoStart
        self.provisioned = provisioned
        self.metallbRange = metallbRange
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, spec, access, nodes, autoStart, provisioned, metallbRange
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        spec = try c.decodeIfPresent(KubeClusterSpec.self, forKey: .spec) ?? KubeClusterSpec()
        access = try c.decodeIfPresent(KubeWorkspaceAccess.self, forKey: .access) ?? .all
        nodes = try c.decodeIfPresent([KubeNodeRecord].self, forKey: .nodes) ?? []
        autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? true
        provisioned = try c.decodeIfPresent(Bool.self, forKey: .provisioned) ?? false
        metallbRange = try c.decodeIfPresent(String.self, forKey: .metallbRange)
    }

    /// DNS-label-safe form of the name: node hostnames, kubeconfig context
    /// names and the on-disk folder all derive from it.
    public var slug: String { Self.slug(for: name) }

    public static func slug(for name: String) -> String {
        var out = ""
        var lastDash = true
        for ch in name.lowercased().unicodeScalars {
            if (ch.value >= 97 && ch.value <= 122) || (ch.value >= 48 && ch.value <= 57) {
                out.unicodeScalars.append(ch)
                lastDash = false
            } else if !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty { out = "cluster" }
        if let first = out.first, first.isNumber { out = "k-" + out }
        return String(out.prefix(24))
    }

    /// Hostname of node `index` (1-based).
    public func nodeName(index: Int) -> String { "k8s-\(slug)-\(index)" }

    public var server: KubeNodeRecord? { nodes.first { $0.role == .server } }
    public var serverIP: String? { server?.lastIP }

    /// The kubeconfig context name workspaces see for this cluster.
    public var contextName: String { slug }
}

/// Right-click / "⋯" actions on a cluster's sidebar row.
public enum KubeRowAction: Sendable {
    case start, stop, restart, delete, access
}

// MARK: - Container registries

/// A private Docker registry (registry:2) in its own small VM on the VM
/// LAN, shared by the workspaces (docker push) and the clusters (image
/// pulls). Reachable as `<vm ip>:<port>` over plain HTTP — workspaces get
/// it as an insecure registry, clusters as a containerd mirror.
public struct KubeRegistry: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var access: KubeWorkspaceAccess
    public var memoryGB: Int
    /// Sparse data disk holding the image layers.
    public var diskGB: Int
    public var port: Int
    /// The VM (a single machine record; `id` is its synthetic profile id).
    public var node: KubeNodeRecord
    public var autoStart: Bool
    public var provisioned: Bool

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(),
                access: KubeWorkspaceAccess = .all, memoryGB: Int = 1, diskGB: Int = 40,
                port: Int = 5000, node: KubeNodeRecord? = nil, autoStart: Bool = true,
                provisioned: Bool = false) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.access = access
        self.memoryGB = memoryGB
        self.diskGB = diskGB
        self.port = port
        self.node = node ?? KubeNodeRecord(name: "registry-" + KubeCluster.slug(for: name), role: .server, index: 1)
        self.autoStart = autoStart
        self.provisioned = provisioned
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, access, memoryGB, diskGB, port, node, autoStart, provisioned
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        access = try c.decodeIfPresent(KubeWorkspaceAccess.self, forKey: .access) ?? .all
        memoryGB = try c.decodeIfPresent(Int.self, forKey: .memoryGB) ?? 1
        diskGB = try c.decodeIfPresent(Int.self, forKey: .diskGB) ?? 40
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 5000
        node = try c.decodeIfPresent(KubeNodeRecord.self, forKey: .node)
            ?? KubeNodeRecord(name: "registry-" + KubeCluster.slug(for: name), role: .server, index: 1)
        autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? true
        provisioned = try c.decodeIfPresent(Bool.self, forKey: .provisioned) ?? false
    }

    public var slug: String { KubeCluster.slug(for: name) }
    /// "<ip>:<port>" once the VM has an address.
    public var address: String? { node.lastIP.map { "\($0):\(port)" } }

    public static let memoryRange = 1...16
    public static let diskRange = 10...2000
}

// MARK: - Signal / WhatsApp connector (a managed machine, like a registry)

/// The small VM that links the Switchboard to the user's phone: Signal
/// (signal-cli-rest-api) and WhatsApp (GOWA) under docker, a relay turning
/// their messages into an inbox the host drains. One per Mac. Engine side:
/// MessagingConnectorEngine.swift; guest side: vm-setup/bromure-msgbridge.*.
public struct MessagingConnector: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var memoryGB: Int
    /// The VM's RAM in MB (nil = 512): Ubuntu + docker + Signal's native
    /// build + GOWA + the relay fit comfortably.
    public var memoryMB: Int?
    public var effectiveMemoryMB: Int { memoryMB ?? 512 }
    /// Sparse data disk holding the account keys and message stores.
    public var diskGB: Int
    public var node: KubeNodeRecord
    public var autoStart: Bool
    public var provisioned: Bool
    public var signal: ConnectorChannel?
    public var whatsapp: ConnectorChannel?
    /// A Slack app of the user's (Socket Mode). Set once its tokens check
    /// out; `connected` only after the user paired their Slack account with
    /// a one-time code — until then nobody reaches the Switchboard on it.
    public var slack: ConnectorChannel?

    public init(id: UUID = UUID(), name: String = "Signal / WhatsApp", createdAt: Date = Date(),
                memoryGB: Int = 2, diskGB: Int = 4, node: KubeNodeRecord? = nil,
                autoStart: Bool = true, provisioned: Bool = false) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.memoryGB = memoryGB
        self.diskGB = diskGB
        self.node = node ?? KubeNodeRecord(name: "connector", role: .server, index: 1)
        self.autoStart = autoStart
        self.provisioned = provisioned
    }

    public var channels: [ConnectorChannel] { [signal, whatsapp, slack].compactMap { $0 }.filter(\.connected) }

    public func channel(_ kind: ConnectorChannel.Kind) -> ConnectorChannel? {
        switch kind {
        case .signal: return signal
        case .whatsapp: return whatsapp
        case .slack: return slack
        }
    }

    public mutating func setChannel(_ kind: ConnectorChannel.Kind, _ ch: ConnectorChannel?) {
        switch kind {
        case .signal: signal = ch
        case .whatsapp: whatsapp = ch
        case .slack: slack = ch
        }
    }
}

/// One messaging channel of the connector, as the user set it up.
public struct ConnectorChannel: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case signal, whatsapp, slack
        public var displayName: String {
            switch self {
            case .signal: return "Signal"
            case .whatsapp: return "WhatsApp"
            case .slack: return "Slack"
            }
        }
    }
    /// ownNumber: the Switchboard is its own contact (a number registered or
    /// linked for it); the user writes to it from `userAddress`.
    /// linked: the connector is a linked device of the user's own account;
    /// the conversation is their Note to Self / "Message yourself" chat.
    public enum Mode: String, Codable, Sendable { case ownNumber, linked }
    public var kind: Kind
    public var mode: Mode
    /// The account the connector runs: a Signal number (+15551234567) or a
    /// WhatsApp JID (15551234567@s.whatsapp.net) once known.
    public var account: String?
    /// Who may talk to the Switchboard (own-number mode): the user's number or
    /// JID. Linked mode: the account itself (Note to Self).
    public var allowed: [String]
    public var connected: Bool
    /// Slack: the workspace's name (and id), as its token reported them.
    public var workspace: String?
    public var workspaceID: String?

    public init(kind: Kind, mode: Mode, account: String? = nil, allowed: [String] = [], connected: Bool = false,
                workspace: String? = nil, workspaceID: String? = nil) {
        self.kind = kind
        self.mode = mode
        self.account = account
        self.allowed = allowed
        self.connected = connected
        self.workspace = workspace
        self.workspaceID = workspaceID
    }

    /// Where replies go: the user (own number) or the account itself (linked).
    public var replyAddress: String? {
        mode == .linked ? account : allowed.first
    }
}

/// What the connector VM reports (`bromure-msgbridge.sh probe`).
public struct MessagingConnectorInfo: Codable, Equatable, Sendable {
    public var signalUp: Bool
    public var signalAccounts: [String]
    public var whatsappUp: Bool
    public var whatsappLoggedIn: Bool
    public var whatsappConnected: Bool
    public var inboxPending: Int
    public var at: String
    /// Slack's Socket Mode link (nil from a relay that predates Slack).
    public var slackConfigured: Bool?
    public var slackConnected: Bool?
    public var slackError: String?

    public static func decode(_ data: Data) -> MessagingConnectorInfo? {
        try? JSONDecoder().decode(MessagingConnectorInfo.self, from: data)
    }
}

/// What the registry VM reports (`bromure-registry.sh probe`).
public struct KubeRegistryInfo: Codable, Equatable, Sendable {
    public struct Repository: Codable, Equatable, Identifiable, Sendable {
        public var id: String { name }
        public var name: String
        public var tags: [String]
    }
    public var reachable: Bool
    public var repositories: [Repository]
    public var diskUsedBytes: Int64
    public var diskTotalBytes: Int64
    public var at: String

    private enum CodingKeys: String, CodingKey { case reachable, repositories, diskUsedBytes, diskTotalBytes, at }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        repositories = try c.decodeIfPresent([Repository].self, forKey: .repositories) ?? []
        diskUsedBytes = try c.decodeIfPresent(Int64.self, forKey: .diskUsedBytes) ?? 0
        diskTotalBytes = try c.decodeIfPresent(Int64.self, forKey: .diskTotalBytes) ?? 0
        at = try c.decodeIfPresent(String.self, forKey: .at) ?? ""
    }

    public static func decode(_ data: Data) -> KubeRegistryInfo? {
        try? JSONDecoder().decode(KubeRegistryInfo.self, from: data)
    }

    public var imageCount: Int { repositories.reduce(0) { $0 + $1.tags.count } }
}

// MARK: - Runtime status (host-owned, mirrored)

public enum KubeClusterPhase: String, Codable, Sendable {
    case stopped, creating, starting, running, stopping, error, deleting

    public var isBusy: Bool {
        switch self {
        case .creating, .starting, .stopping, .deleting: return true
        default: return false
        }
    }
    public var isUp: Bool { self == .running }

    public var displayName: String {
        switch self {
        case .stopped:  return "Stopped"
        case .creating: return "Setting up…"
        case .starting: return "Starting…"
        case .running:  return "Running"
        case .stopping: return "Stopping…"
        case .error:    return "Error"
        case .deleting: return "Deleting…"
        }
    }
}

/// One published LoadBalancer port on the host (Bromure LB mode).
public struct KubeLBEndpoint: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(namespace)/\(service):\(port)" }
    public var namespace: String
    public var service: String
    public var port: Int
    public var nodePort: Int
    public var protocolName: String
    /// The host really answers on `ip:port` (a LAN pool address) or on the
    /// Mac's own address when `ip` is nil.
    public var bound: Bool
    /// Why it isn't bound (port in use, UDP unsupported, …).
    public var error: String?
    /// The LAN address this Service was given from the cluster's pool — or,
    /// with `scope == "vm"`, its private address on the VM network.
    public var ip: String?
    /// "vm" when the address is private to the VM network (annotation
    /// `bromure.io/scope: vm`); nil = the Mac's LAN.
    public var scope: String?

    public init(namespace: String, service: String, port: Int, nodePort: Int,
                protocolName: String, bound: Bool, error: String? = nil, ip: String? = nil,
                scope: String? = nil) {
        self.namespace = namespace
        self.service = service
        self.port = port
        self.nodePort = nodePort
        self.protocolName = protocolName
        self.bound = bound
        self.error = error
        self.ip = ip
        self.scope = scope
    }

    public var isVMScoped: Bool { scope == "vm" }
}

/// Decoded output of `bromure-k8s-probe.py`. Field names match the JSON the
/// probe emits (see the script) — keep them in sync.
public struct KubeProbe: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Identifiable, Sendable {
        public var id: String { name }
        public var name: String
        public var ready: Bool
        public var roles: [String]
        public var ip: String
        public var version: String
        public var cpuCapacityM: Int
        public var memCapacityBytes: Int64
        public var cpuUsedM: Int
        public var memUsedBytes: Int64
        public var pods: Int
        public var unschedulable: Bool
        public var pressure: [String]

        public var isControlPlane: Bool {
            roles.contains("control-plane") || roles.contains("master")
        }
        public var cpuPercent: Double? {
            guard cpuCapacityM > 0, cpuUsedM > 0 else { return nil }
            return min(100, Double(cpuUsedM) / Double(cpuCapacityM) * 100)
        }
        public var memPercent: Double? {
            guard memCapacityBytes > 0, memUsedBytes > 0 else { return nil }
            return min(100, Double(memUsedBytes) / Double(memCapacityBytes) * 100)
        }
    }

    public struct PodSummary: Codable, Equatable, Sendable {
        public var total: Int = 0
        public var running: Int = 0
        public var pending: Int = 0
        public var failed: Int = 0
        public var succeeded: Int = 0
        public var unknown: Int = 0
        public init() {}
    }

    public struct Pod: Codable, Equatable, Identifiable, Sendable {
        public var id: String { "\(namespace)/\(name)" }
        public var namespace: String
        public var name: String
        public var phase: String
        public var reason: String
        public var ready: Int
        public var containers: Int
        public var restarts: Int
        public var node: String
        public var createdAt: String
        public var isHealthy: Bool { phase == "Running" && ready == containers && reason.isEmpty }
    }

    public struct ServicePort: Codable, Equatable, Sendable {
        public var name: String
        public var port: Int
        public var nodePort: Int
        public var protocolName: String
        public var targetPort: String
        private enum CodingKeys: String, CodingKey {
            case name, port, nodePort, protocolName = "protocol", targetPort
        }
    }

    public struct Service: Codable, Equatable, Identifiable, Sendable {
        public var id: String { "\(namespace)/\(name)" }
        public var namespace: String
        public var name: String
        public var type: String
        public var clusterIP: String
        public var ports: [ServicePort]
        public var ingress: [String]
        public var lbClass: String
        /// Requested address (spec.loadBalancerIP / annotation), "" if none.
        public var lbIP: String?
        /// `bromure.io/scope` annotation: "vm" = private to the VM network,
        /// "lan" or nil = public on the Mac's LAN (Bromure load balancer).
        public var scope: String?
        public var isLoadBalancer: Bool { type == "LoadBalancer" }
        public var isVMScoped: Bool { scope == "vm" }
    }

    public struct PVC: Codable, Equatable, Identifiable, Sendable {
        public var id: String { "\(namespace)/\(name)" }
        public var namespace: String
        public var name: String
        public var phase: String
        public var storageClass: String
        public var capacityBytes: Int64
        public var requestBytes: Int64
        public var modes: [String]
        public var volume: String
    }

    public struct Deployments: Codable, Equatable, Sendable {
        public var total: Int = 0
        public var available: Int = 0
        public init() {}
    }

    public struct Longhorn: Codable, Equatable, Sendable {
        public struct Volume: Codable, Equatable, Identifiable, Sendable {
            public var id: String { name }
            public var name: String
            public var state: String
            public var robustness: String
            public var sizeBytes: Int64
            public var actualSizeBytes: Int64
            public var replicas: Int
            public var node: String
            public var pvc: String
            public var namespace: String
        }
        public struct Node: Codable, Equatable, Identifiable, Sendable {
            public var id: String { name }
            public var name: String
            public var ready: Bool
            public var schedulable: Bool
            public var storageMaximumBytes: Int64
            public var storageAvailableBytes: Int64
        }
        public var installed: Bool
        public var ready: Bool
        public var volumes: [Volume]
        public var nodes: [Node]

        public var storageMaximumBytes: Int64 { nodes.reduce(0) { $0 + $1.storageMaximumBytes } }
        public var storageAvailableBytes: Int64 { nodes.reduce(0) { $0 + $1.storageAvailableBytes } }
    }

    public struct Warning: Codable, Equatable, Identifiable, Sendable {
        public var id: String { "\(at)|\(object)|\(reason)" }
        public var at: String
        public var reason: String
        public var message: String
        public var object: String
        public var namespace: String
        public var count: Int
    }

    public var at: String
    public var reachable: Bool
    public var version: String
    public var full: Bool
    public var nodes: [Node]
    public var podSummary: PodSummary
    public var podsByNamespace: [String: Int]
    public var services: [Service]
    public var deployments: Deployments
    public var longhorn: Longhorn?
    /// Synology CSI driver state (present once its namespace exists).
    public var synology: AddOn?
    /// The cloud emulators' namespaces, keyed by `KubeCloudEmulator`
    /// rawValue ("aws", "azure", …), for those the cluster has.
    public var emulators: [String: AddOn]
    public var pods: [Pod]
    public var pvcs: [PVC]
    public var warnings: [Warning]
    public var probeMillis: Int

    public struct AddOn: Codable, Equatable, Sendable {
        public var installed: Bool
        public var ready: Bool
        public var pods: Int
        /// The Deployment's image (cloud emulators), e.g. "floci/floci:2.1.0".
        public var image: String?

        /// The tag of `image` ("2.1.0"), if it carries one.
        public var imageTag: String? {
            guard let image, let colon = image.lastIndex(of: ":") else { return nil }
            let tag = image[image.index(after: colon)...]
            return tag.isEmpty || tag.contains("/") ? nil : String(tag)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case at, reachable, version, full, nodes, podSummary, podsByNamespace, services,
             deployments, longhorn, synology, emulators, pods, pvcs, warnings, probeMillis
    }
    /// Probes from before the emulator family reported floci alone.
    private enum LegacyKeys: String, CodingKey { case floci }

    /// The emulator's state, if its namespace exists.
    public func emulator(_ kind: KubeCloudEmulator) -> AddOn? { emulators[kind.rawValue] }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decodeIfPresent(String.self, forKey: .at) ?? ""
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        full = try c.decodeIfPresent(Bool.self, forKey: .full) ?? false
        nodes = try c.decodeIfPresent([Node].self, forKey: .nodes) ?? []
        podSummary = try c.decodeIfPresent(PodSummary.self, forKey: .podSummary) ?? PodSummary()
        podsByNamespace = try c.decodeIfPresent([String: Int].self, forKey: .podsByNamespace) ?? [:]
        services = try c.decodeIfPresent([Service].self, forKey: .services) ?? []
        deployments = try c.decodeIfPresent(Deployments.self, forKey: .deployments) ?? Deployments()
        longhorn = try c.decodeIfPresent(Longhorn.self, forKey: .longhorn)
        synology = try c.decodeIfPresent(AddOn.self, forKey: .synology)
        emulators = try c.decodeIfPresent([String: AddOn].self, forKey: .emulators) ?? [:]
        if emulators.isEmpty,
           let legacy = try decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(AddOn.self, forKey: .floci) {
            emulators[KubeCloudEmulator.aws.rawValue] = legacy
        }
        pods = try c.decodeIfPresent([Pod].self, forKey: .pods) ?? []
        pvcs = try c.decodeIfPresent([PVC].self, forKey: .pvcs) ?? []
        warnings = try c.decodeIfPresent([Warning].self, forKey: .warnings) ?? []
        probeMillis = try c.decodeIfPresent(Int.self, forKey: .probeMillis) ?? 0
    }

    /// Merge a lightweight probe over a previous full one so the dashboard's
    /// heavy tables don't blink empty between full refreshes.
    public func mergingDetails(from previous: KubeProbe?) -> KubeProbe {
        guard !full, let previous, previous.full else { return self }
        var merged = self
        merged.pods = previous.pods
        merged.pvcs = previous.pvcs
        merged.warnings = previous.warnings
        if var lh = merged.longhorn, let prevLH = previous.longhorn {
            lh.volumes = prevLH.volumes
            merged.longhorn = lh
        }
        return merged
    }

    public var readyNodes: Int { nodes.filter(\.ready).count }
    public var cpuUsedM: Int { nodes.reduce(0) { $0 + $1.cpuUsedM } }
    public var cpuCapacityM: Int { nodes.reduce(0) { $0 + $1.cpuCapacityM } }
    public var memUsedBytes: Int64 { nodes.reduce(0) { $0 + $1.memUsedBytes } }
    public var memCapacityBytes: Int64 { nodes.reduce(0) { $0 + $1.memCapacityBytes } }
    public var cpuPercent: Double {
        guard cpuCapacityM > 0 else { return 0 }
        return min(100, Double(cpuUsedM) / Double(cpuCapacityM) * 100)
    }
    public var loadBalancerServices: [Service] { services.filter(\.isLoadBalancer) }

    public static func decode(_ data: Data) -> KubeProbe? {
        try? JSONDecoder().decode(KubeProbe.self, from: data)
    }
}

/// Everything about a cluster that isn't its saved record: lifecycle phase,
/// provisioning log, the last probe, and the load balancer's endpoints.
public struct KubeClusterStatus: Codable, Equatable, Sendable {
    public var phase: KubeClusterPhase = .stopped
    /// Error text (phase == .error) or a one-line progress note.
    public var message: String?
    /// Current provisioning step, e.g. "Installing k3s on k8s-dev-2".
    public var step: String?
    /// Tail of the provisioning/boot log (bounded).
    public var log: [String] = []
    public var probe: KubeProbe?
    public var lbEndpoints: [KubeLBEndpoint] = []
    /// The Mac's LAN address LoadBalancer services are published on.
    public var hostIP: String?
    /// Nodes whose VM is up (booted, shell reachable).
    public var nodesUp: Int = 0
    public var startedAt: Date?
    /// Registries: the address it answers on ("<ip>:<port>") and its catalog.
    public var address: String?
    public var registry: KubeRegistryInfo?
    /// Connector: the services and accounts its VM reports.
    public var connector: MessagingConnectorInfo?

    public init() {}

    public static let maxLogLines = 400

    public mutating func appendLog(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        log.append(trimmed)
        if log.count > Self.maxLogLines { log.removeFirst(log.count - Self.maxLogLines) }
    }
}

// MARK: - Store

/// The clusters the app knows about + their live status. Locally the
/// engine writes `status`; on a fat client both come from `/state` via
public extension KubeClusterStatus {
    /// Where a cloud emulator answers, once its Service has an address.
    /// `lan`: the load balancer's address (this Mac and its LAN — or the VM
    /// network under MetalLB). `vmNetwork`: the Service's NodePort on the
    /// control-plane node, which every workspace reaches directly.
    func emulatorEndpoints(_ kind: KubeCloudEmulator, for cluster: KubeCluster) -> (lan: String?, vmNetwork: String?) {
        guard cluster.spec[kind] else { return (nil, nil) }
        let ns = kind.namespace
        let port = kind.port
        var lan: String?
        if let ep = lbEndpoints.first(where: { $0.namespace == ns && $0.port == port && $0.bound }),
           let ip = ep.ip ?? hostIP {
            lan = "http://\(ip):\(ep.port)"
        }
        var vm: String?
        if let svc = probe?.services.first(where: { $0.namespace == ns && $0.name == kind.serviceName }) {
            if lan == nil, let ip = svc.ingress.first, !ip.isEmpty { lan = "http://\(ip):\(port)" }
            if let np = svc.ports.first(where: { $0.port == port })?.nodePort, np > 0, let node = cluster.serverIP {
                vm = "http://\(node):\(np)"
            }
        }
        return (lan, vm)
    }
}

/// `mirror` (no save — a mirror is a read model of another machine).
@MainActor
@Observable
public final class KubeClusterStore {
    public private(set) var clusters: [KubeCluster] = []
    public private(set) var registries: [KubeRegistry] = []
    /// At most one: the Signal / WhatsApp connector.
    public private(set) var connectors: [MessagingConnector] = []
    /// Keyed by cluster, registry OR connector id.
    public private(set) var status: [UUID: KubeClusterStatus] = [:]

    private let fileURL: URL?
    private let isMirror: Bool
    @ObservationIgnored private let snapshotMemo = EncodedRowMemo()
    private struct StatusRow: Equatable, Identifiable { let id: UUID; let status: KubeClusterStatus }

    /// `mirror: true` → in-memory only, fed by `mirror(...)`. Otherwise
    /// persisted at `fileURL` (default: BromureAC/kube/clusters.json).
    public init(mirror: Bool = false, fileURL: URL? = nil) {
        isMirror = mirror
        if mirror {
            self.fileURL = nil
        } else if let fileURL {
            self.fileURL = fileURL
        } else {
            self.fileURL = Self.defaultDirectory.appendingPathComponent("clusters.json")
        }
        load()
    }

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BromureAC", isDirectory: true)
            .appendingPathComponent("kube", isDirectory: true)
    }

    public func cluster(_ id: UUID) -> KubeCluster? { clusters.first { $0.id == id } }
    public func registry(_ id: UUID) -> KubeRegistry? { registries.first { $0.id == id } }
    public func connector(_ id: UUID) -> MessagingConnector? { connectors.first { $0.id == id } }
    public var connector: MessagingConnector? { connectors.first }

    public func upsert(_ connector: MessagingConnector) {
        if let i = connectors.firstIndex(where: { $0.id == connector.id }) {
            connectors[i] = connector
        } else {
            connectors.append(connector)
        }
        save()
    }

    public func removeConnector(_ id: UUID) {
        connectors.removeAll { $0.id == id }
        status[id] = nil
        save()
    }
    public func status(_ id: UUID) -> KubeClusterStatus { status[id] ?? KubeClusterStatus() }

    /// Clusters whose kubeconfig this workspace receives.
    public func clusters(for profileID: UUID) -> [KubeCluster] {
        clusters.filter { $0.access.allows(profileID) }
    }

    /// Registries this workspace may push to.
    public func registries(for profileID: UUID) -> [KubeRegistry] {
        registries.filter { $0.access.allows(profileID) }
    }

    public func upsert(_ registry: KubeRegistry) {
        if let i = registries.firstIndex(where: { $0.id == registry.id }) {
            registries[i] = registry
        } else {
            registries.append(registry)
        }
        save()
    }

    public func removeRegistry(_ id: UUID) {
        registries.removeAll { $0.id == id }
        status[id] = nil
        save()
    }

    public func upsert(_ cluster: KubeCluster) {
        if let i = clusters.firstIndex(where: { $0.id == cluster.id }) {
            clusters[i] = cluster
        } else {
            clusters.append(cluster)
        }
        save()
    }

    public func remove(_ id: UUID) {
        clusters.removeAll { $0.id == id }
        status[id] = nil
        save()
    }

    /// A workspace was deleted: drop it from every allow-list.
    public func workspaceDeleted(_ profileID: UUID) {
        var changed = false
        for i in clusters.indices {
            let next = clusters[i].access.removing(profileID)
            if next != clusters[i].access { clusters[i].access = next; changed = true }
        }
        for i in registries.indices {
            let next = registries[i].access.removing(profileID)
            if next != registries[i].access { registries[i].access = next; changed = true }
        }
        if changed { save() }
    }

    /// Engine-side status update. Skips the write when nothing changed so
    /// observers don't churn on every probe tick.
    public func setStatus(_ id: UUID, _ update: (inout KubeClusterStatus) -> Void) {
        var s = status[id] ?? KubeClusterStatus()
        update(&s)
        if status[id] != s { status[id] = s }
    }

    /// Fat-client mirror: replace clusters, registries + status from a
    /// `/state` snapshot.
    public func mirror(clusters newClusters: [KubeCluster], status newStatus: [UUID: KubeClusterStatus],
                       registries newRegistries: [KubeRegistry] = [],
                       connectors newConnectors: [MessagingConnector] = []) {
        if clusters != newClusters { clusters = newClusters }
        if registries != newRegistries { registries = newRegistries }
        if connectors != newConnectors { connectors = newConnectors }
        if status != newStatus { status = newStatus }
    }

    // MARK: Persistence

    private struct FilePayload: Codable {
        var version = 1
        var clusters: [KubeCluster]
        var registries: [KubeRegistry]?
        var connectors: [MessagingConnector]?
    }

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let payload = try? dec.decode(FilePayload.self, from: data) {
            clusters = payload.clusters
            registries = payload.registries ?? []
            connectors = payload.connectors ?? []
        }
    }

    private func save() {
        guard !isMirror, let fileURL else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(FilePayload(clusters: clusters, registries: registries,
                                                     connectors: connectors)) else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The owner's alone from its first byte (clusters, their nodes and
        // access lists): made 0600 beside it, then moved into place.
        let tmp = fileURL.path + ".tmp-\(getpid())"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count, rename(tmp, fileURL.path) == 0 else { unlink(tmp); return }
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: Wire form (the /state snapshot)

    /// `[String: Any]` for the control server's snapshot: the records as
    /// stored plus each cluster's status.
    /// Read twice a second while a client is connected: a record is encoded
    /// again only once it changed.
    public func snapshot() -> [String: Any] {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        func dict<T: Encodable>(_ v: T) -> [String: Any]? {
            guard let data = try? enc.encode(v),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        return [
            "clusters": snapshotMemo.rows(clusters, "clusters", encode: dict),
            "registries": snapshotMemo.rows(registries, "registries", encode: dict),
            "connectors": snapshotMemo.rows(connectors, "connectors", encode: dict),
            "status": Dictionary(uniqueKeysWithValues: snapshotMemo.rows(
                status.map { StatusRow(id: $0.key, status: $0.value) }, "status") { r in
                    dict(r.status).map { (r.id.uuidString, $0) }
                }),
        ]
    }

    /// The connectors in a `snapshot()` (older servers send none).
    public static func decodeConnectors(_ payload: [String: Any]) -> [MessagingConnector] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return ((payload["connectors"] as? [[String: Any]]) ?? []).compactMap { obj in
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
            return try? dec.decode(MessagingConnector.self, from: data)
        }
    }

    /// Decode a snapshot produced by `snapshot()` (on the mirroring client).
    public static func decodeSnapshot(_ payload: [String: Any])
        -> (clusters: [KubeCluster], status: [UUID: KubeClusterStatus], registries: [KubeRegistry]) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        func decode<T: Decodable>(_ obj: Any, _ type: T.Type) -> T? {
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
            return try? dec.decode(T.self, from: data)
        }
        let clusters = ((payload["clusters"] as? [[String: Any]]) ?? [])
            .compactMap { decode($0, KubeCluster.self) }
        let registries = ((payload["registries"] as? [[String: Any]]) ?? [])
            .compactMap { decode($0, KubeRegistry.self) }
        var status: [UUID: KubeClusterStatus] = [:]
        for (k, v) in (payload["status"] as? [String: Any]) ?? [:] {
            guard let id = UUID(uuidString: k), let s = decode(v, KubeClusterStatus.self) else { continue }
            status[id] = s
        }
        return (clusters, status, registries)
    }
}

/// The containerd registry configuration (`/etc/rancher/k3s/registries.yaml`)
/// that lets a cluster pull from the bromure registries over plain HTTP.
public enum KubeRegistriesConfig {
    public static func yaml(addresses: [String]) -> String {
        guard !addresses.isEmpty else { return "mirrors: {}\n" }
        var out = "mirrors:\n"
        for a in addresses {
            out += "  \"\(a)\":\n    endpoint:\n      - \"http://\(a)\"\n"
        }
        out += "configs:\n"
        for a in addresses {
            out += "  \"\(a)\":\n    tls:\n      insecure_skip_verify: true\n"
        }
        return out
    }
}

// MARK: - Kubeconfig helpers (pure)

/// The direct-access kubeconfig material for one bromure cluster, as handed
/// to the workspace materializer: real CA + admin client cert, server URL on
/// the VM LAN. (No proxy indirection — the workspace reaches the node
/// straight over the switch, which the MITM never intercepts on-subnet.)
public struct KubeDirectCluster: Equatable, Sendable {
    public var contextName: String
    public var serverURL: String
    /// base64 DER, exactly as a kubeconfig carries it.
    public var caData: String
    public var clientCertData: String
    public var clientKeyData: String

    public init(contextName: String, serverURL: String, caData: String,
                clientCertData: String, clientKeyData: String) {
        self.contextName = contextName
        self.serverURL = serverURL
        self.caData = caData
        self.clientCertData = clientCertData
        self.clientKeyData = clientKeyData
    }

    /// Parse k3s's `/etc/rancher/k3s/k3s.yaml` (a flat, single-context file
    /// with inline `*-data` fields) without a YAML dependency, pointing the
    /// server at `serverIP`. Returns nil if any field is missing.
    public static func fromK3sYAML(_ yaml: String, contextName: String, serverIP: String) -> KubeDirectCluster? {
        func field(_ key: String) -> String? {
            for raw in yaml.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix(key + ":") else { continue }
                let value = line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
            return nil
        }
        guard let ca = field("certificate-authority-data"),
              let cert = field("client-certificate-data"),
              let key = field("client-key-data") else { return nil }
        return KubeDirectCluster(contextName: contextName,
                                 serverURL: "https://\(serverIP):6443",
                                 caData: ca, clientCertData: cert, clientKeyData: key)
    }

    /// A standalone kubeconfig for this cluster alone (the host-side copy the
    /// dashboard offers to copy, and what the fat client can hand a user).
    public var standaloneYAML: String {
        """
        apiVersion: v1
        kind: Config
        current-context: \(contextName)
        clusters:
        - name: \(contextName)
          cluster:
            server: \(serverURL)
            certificate-authority-data: \(caData)
        contexts:
        - name: \(contextName)
          context:
            cluster: \(contextName)
            user: \(contextName)-admin
        users:
        - name: \(contextName)-admin
          user:
            client-certificate-data: \(clientCertData)
            client-key-data: \(clientKeyData)

        """
    }
}
