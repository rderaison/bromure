import Foundation

/// One VM the daemon knows about, persisted across daemon restarts.
// @port-skip linux-only: the Linux daemon's VM record (macOS keeps sessions in memory, profiles on disk)
public struct VMRecord: Codable, Sendable, Equatable {
    // @port-skip linux-only: VM states
    public enum State: String, Codable, Sendable {
        case starting, running, suspended, stopped
    }

    public var id: String
    public var name: String
    public var machine: String
    public var cid: UInt32
    public var mac: String
    public var state: State
    public var ip: String?
    public var cpus: Int
    public var memoryMiB: Int
    public var createdAt: Date
    public var bootedAt: Date?
    /// The suspend state file (with its overlay identity sidecar).
    public var statePath: String?
    /// The running Firecracker, so a restarted daemon can re-adopt it: its pid, its
    /// start time (/proc/<pid>/stat, against pid reuse), and the address the
    /// switch leased the VM.
    public var pid: Int32?
    public var pidStart: UInt64?
    public var lease: String?
    /// The VM's own home size in GiB (nil: the daemon's default); a raise
    /// grows home.img at the next cold boot.
    public var homeGB: Int?
    /// A registration sign-in's throwaway VM (LinuxRegistration): no
    /// workspace, never listed, never taken back by a restarted daemon.
    public var registration: Bool?
    /// A machine of a Kubernetes cluster, registry or connector: the owner's
    /// id. Never a workspace, never listed as one; taken back by a
    /// restarted daemon like any VM.
    public var kube: String?
    /// The managed machine's data disk (data.img, vdc) in GiB, if it has one.
    public var dataDiskGB: Int?
    /// Host folders shared into a managed machine at /mnt/bromure-share-<N>
    /// (virtiofs tags share-1...; the base image's fstab slots), read-write.
    /// macOS: KubeClusterEngine.MachineSpec.folders (a disk-repair rescue's).
    public var folders: [String]?
    /// A disk-repair rescue's: the id of the machine whose disks it checks
    /// (that machine's folder is shared in read-write). Never taken back by
    /// a restarted daemon (ended and removed at startup), and while it
    /// exists that machine may not start or be removed.
    public var rescueFor: String?

    /// Not a workspace: a sign-in VM or a cluster's machine.
    // @port-skip linux-only: VM record
    public var managed: Bool { registration == true || kube != nil }

    // partial: 8 chars of the dashed id vs macOS's 12 dashless hex (describe() uses the 12-char form)
    // @port ACAppDelegate.static shortID(_: Profile.ID) h=d358735644e44312 @d3ebbda2
    public var shortId: String { String(id.prefix(8)) }

    /// The VM as a `/state` workspace row (macOS: a profile), the shape a
    /// fat client's sidebar reads: `state` running, booting, suspended or off.
    // partial: no profile fields (tool, accent, auth, fonts, tokens, disk sizes)
    // partial: from the VM record's state (running/starting/suspended/off), not the saved-state file
    // @port ACAppDelegate.runState(for: Profile, cached: Bool) h=007e98433a3d5668 @0c733b453
    public var workspaceJSON: JSONValue {
        let s: String
        switch state {
        // Memory saver is shutting it down: off already, as far as its
        // sessions go — a message now resumes (and the wake waits the stop
        // out) instead of being typed into a machine about to power off.
        case .running where UUID(uuidString: id).map(LinuxMemorySaver.isShuttingDown) == true: s = "off"
        case .running: s = "running"
        case .starting: s = "booting"
        case .suspended: s = "suspended"
        default: s = "off"
        }
        // macOS's id, as /state's `vms` sends it (Daemon.wireID): a client
        // finds a workspace's VM, and its tabs, by comparing them as is.
        return ["id": .string(UUID(uuidString: id)?.uuidString ?? id), "name": .string(name), "state": .string(s),
                "memoryGB": .number(Double(memoryMiB) / 1024), "cpuCount": .number(Double(cpus))]
    }

    /// The macOS vmEntry's core keys (`id`, `shortId`, `name`, `state`, `ip`,
    /// `cpuCount`, `memoryGB`, `bootedAt`, `macAddress`) plus Linux ones.
    // partial: uptimeSeconds here is Date() − bootedAt; Daemon.vmEntry replaces it from a monotonic clock for a VM this daemon booted (one taken back from a previous daemon keeps the wall clock's)
    // @port RunningSession.var uptime h=fe2c238cd5249c6a @d3ebbda2
    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(id), "shortId": .string(shortId), "name": .string(name),
            "state": .string(state.rawValue), "machine": .string(machine),
            "cid": .number(Double(cid)), "macAddress": .string(mac),
            "cpuCount": .number(Double(cpus)), "memoryGB": .number(Double(memoryMiB) / 1024),
            "ip": ip.map(JSONValue.string) ?? .null,
            "bootedAt": bootedAt.map { .number($0.timeIntervalSince1970.rounded()) } ?? .null,
        ]
        if let homeGB { o["homeGB"] = .number(Double(homeGB)) }
        if state == .running, let b = bootedAt { o["uptimeSeconds"] = .number(Date().timeIntervalSince(b).rounded()) }
        return .object(o)
    }
}

/// The daemon's VM list as JSON at `$XDG_STATE_HOME/bromure-ac/vms.json`,
/// rewritten atomically on every change.
// @port-skip linux-only: Linux daemon state persistence
public struct VMRegistry: Sendable {
    public let path: String
    public private(set) var records: [VMRecord] = []

    /// Whether the registry at `path` holds any VM, read only: loading one
    /// (init) settles the records and saves them, which only the daemon's
    /// own registry may do (its re-adoption needs their pids).
    // @port-skip linux-only: Linux daemon state persistence
    public static func hasRecords(path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path) else { return false }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        return !((try? dec.decode([VMRecord].self, from: data)) ?? []).isEmpty
    }

    /// The gateway (.1) of the /24 a running or suspended record's lease is
    /// on, read only: the subnet VMs still run on across a daemon restart. A
    /// suspended guest resumes with the address it had (its memory is the
    /// snapshot's): moving the subnet under it leaves it an address nothing
    /// routes. Only records `isAlive` confirms (as `init` checks them), and
    /// suspended ones whose snapshot is there: after a host reboot or a
    /// crash, a stale record pins nothing. A running VM's subnet first: it
    /// is the one the switch serves now.
    // @port-skip linux-only: Linux daemon state persistence
    public static func runningGateway(path: String, isAlive: (VMRecord) -> Bool) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .secondsSince1970
        let recs = (try? dec.decode([VMRecord].self, from: data)) ?? []
        let vmsDir = (path as NSString).deletingLastPathComponent + "/vms/"
        let running = recs.filter { ($0.state == .running || $0.state == .starting) && isAlive($0) }
        let suspended = recs.filter { $0.state == .suspended && FileManager.default.fileExists(atPath: vmsDir + $0.id + "/snapshot/vm.snap") }
        // The lease: `ip` is cleared at a suspend and at a load (it is the
        // live switch's view), the lease is what the guest was given.
        for r in running + suspended {
            let p = (r.lease ?? r.ip ?? "").split(separator: ".")
            if p.count == 4 { return p[0..<3].joined(separator: ".") + ".1" }
        }
        return nil
    }

    /// Loads the registry. VMs recorded as running or starting are marked
    /// stopped unless `isAlive` says their Firecracker is still there (the daemon
    /// re-adopts those). Suspended ones stay suspended while their snapshot
    /// is there.
    // @port-skip linux-only: Linux daemon state persistence
    public init(path: String, isAlive: (VMRecord) -> Bool = { _ in false }) {
        self.path = path
        if let data = FileManager.default.contents(atPath: path) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .secondsSince1970
            records = (try? dec.decode([VMRecord].self, from: data)) ?? []
        }
        var changed = false
        for i in records.indices where (records[i].state == .running || records[i].state == .starting) && !isAlive(records[i]) {
            records[i].state = .stopped
            records[i].pid = nil
            records[i].pidStart = nil
            records[i].ip = nil
            changed = true
        }
        // A suspended VM's snapshot is `<state>/vms/<id>/snapshot/vm.snap`
        // (Daemon.snapshotDir); without it, there's nothing to resume.
        let vmsDir = (path as NSString).deletingLastPathComponent + "/vms/"
        for i in records.indices where records[i].state == .suspended {
            let snap = vmsDir + records[i].id + "/snapshot/vm.snap"
            if !FileManager.default.fileExists(atPath: snap) {
                records[i].state = .stopped
                changed = true
            }
        }
        if changed { try? save() }
    }

    // @port-skip linux-only: Linux daemon state persistence
    public func save() throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .secondsSince1970
        try enc.encode(records).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// By id, name or short id (as macOS matches `/vms/{id}`): exactly
    /// first (id, name, short id), then the name in any case, then a unique
    /// id prefix (Docker style, dashes ignored).
    // partial: any VM, not only running ones; the 8-character short id too
    // @port ACAppDelegate.resolveRunningSessionID(_: String) h=2f017fce4128ac7e @d3ebbda2
    public func find(_ key: String) -> VMRecord? {
        if let r = findExact(key) { return r }
        // Past an exact match, only what a route serves: never a sign-in or
        // a rescue machine.
        let candidates = records.filter { $0.registration != true && $0.rescueFor == nil }
        if let r = candidates.first(where: { $0.name.lowercased() == key.lowercased() }) { return r }
        let k = key.replacingOccurrences(of: "-", with: "").lowercased()
        guard !k.isEmpty else { return nil }
        let matches = candidates.filter { $0.id.replacingOccurrences(of: "-", with: "").lowercased().hasPrefix(k) }
        return matches.count == 1 ? matches.first : nil
    }

    /// By its full id, its name, or its short id, in macOS's order (the id
    /// first, then the name, then the short id), exactly.
    // @port-skip linux-only: the exact half of find
    public func findExact(_ key: String) -> VMRecord? {
        records.first { $0.id.caseInsensitiveCompare(key) == .orderedSame }
            ?? records.first { $0.name == key }
            ?? records.first { $0.shortId == key }
    }

    // @port-skip linux-only: Linux daemon state persistence
    public mutating func upsert(_ r: VMRecord) throws {
        if let i = records.firstIndex(where: { $0.id == r.id }) { records[i] = r } else { records.append(r) }
        try save()
    }

    // @port-skip linux-only: Linux daemon state persistence
    public mutating func remove(id: String) throws {
        records.removeAll { $0.id == id }
        try save()
    }
}
