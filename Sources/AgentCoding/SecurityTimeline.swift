import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto   // swift-crypto: the same API off Apple platforms
#endif
import Observation

/// A live, on-device record of what Bromure's security engines actually did —
/// every credential swap, firewall verdict, package check, prompt-injection
/// scan, and credential use — surfaced as a single chronological table in the
/// Security Timeline window.
///
/// Fed by tapping `BACEventEmitter` BEFORE its cloud-upload gate, so it works
/// for EVERY workspace (enrolled or not, private or not): the window is a local
/// view of the user's own machine, distinct from the enrolled-only telemetry
/// that goes to bromure.io.
///
/// Always recorded: every event this Mac's engines produce is appended to a
/// daily log on disk (`security-timeline/<yyyy-MM-dd>.jsonl` in the support
/// folder, kept 90 days) and the window reloads the most recent ones at
/// launch — it used to be memory-only and came up empty after every restart.
/// A fat client's mirrored hosts are kept apart (`remote`), each in its own
/// bucket: they no longer overwrite this Mac's own events.
@MainActor
@Observable
public final class SecurityTimeline {
    public static let shared = SecurityTimeline(directory: SecurityTimeline.defaultDirectory())

    /// How a decision reads at a glance — drives the row's colour.
    public enum Decision: Sendable, Equatable {
        case allowed    // let through / signed / passed (green)
        case blocked    // denied / rejected / stripped  (red)
        case info       // a transformation, neither pass nor block (blue)

        /// Stable string used on the fat-client mirror wire.
        var wire: String {
            switch self {
            case .allowed: return "allowed"
            case .blocked: return "blocked"
            case .info:    return "info"
            }
        }
        init(wire: String) {
            switch wire {
            case "blocked": self = .blocked
            case "allowed": self = .allowed
            default:        self = .info
            }
        }
    }

    public struct Event: Identifiable, Sendable {
        public let id = UUID()
        /// The row this event stands for across coalescing, restarts and the
        /// fat-client mirror: the id of the event the row started as (nil =
        /// this one's). A coalesced row is a new Event each time it folds a
        /// repeat; this stays.
        public var rowID: UUID? = nil
        public var stableID: UUID { rowID ?? id }
        /// Where the row sits in its host's timeline: a number that only
        /// grows as rows are added (a repeat folded in moves the row to the
        /// end, with a new one). Retention follows this order, not the
        /// rows' times, which a clock set back makes go backwards. nil = a
        /// host that doesn't number its rows.
        public var seq: Int? = nil
        public let time: Date
        /// The engine that fired ("Firewall", "Credential brokering", …).
        public let engine: String
        /// What it saw (the host, package, snippet, key…).
        public let condition: String
        /// What it decided ("blocked", "swapped in oai_…", "signed"…).
        public let decision: String
        public let kind: Decision
        public let profileID: UUID
        /// The workspace's name when it happened (nil: unknown).
        public var workspace: String? = nil
        /// Where it happened: nil = this Mac, else a mirrored host's name.
        public var machine: String? = nil
        /// How many things it covers when it's more than one (PII values
        /// swapped in one request); nil = one.
        public var count: Int? = nil
        /// The raw event, kept for the rows that open into a detail view
        /// (a network flow's full lineage, an agent's reasoning).
        public var eventType: String? = nil
        public var detail: [String: AnyJSON]? = nil
        /// Repeats of a routine event (same credential swapped in for the same
        /// host) share this key and fold into one row with a `count` (B40).
        public var coalesceKey: String? = nil
        /// A logged batch of repeats (`append` holds them and writes one
        /// line): the first one's time. Folding measures the gap from the
        /// row to it, as it would for the first raw repeat; `time` is the
        /// last one's. nil = one event.
        public var firstTime: Date? = nil
        /// How many refused attempts the row stands for, when the engine
        /// folds them itself (a guest-sandbox denial: the guest's own count on
        /// the first row; the extra denials on a "×N more" row). nil = one.
        public var denials: Int? = nil
        /// A connection-level firewall verdict, structured — what the row's
        /// quick actions (allow / block / switch the rule off) work from.
        public var firewall: Firewall? = nil
        /// A package a reputation check blocked that the user may let
        /// through: what the row's "Always allow" action adds.
        public var package: PackageRef? = nil
    }

    /// `ecosystem:name`, as the supply-chain allowlists write it.
    public struct PackageRef: Sendable, Equatable {
        public let ecosystem: String
        public let name: String
        public var allowlistEntry: String { "\(ecosystem):\(name)" }
        init(ecosystem: String, name: String) { self.ecosystem = ecosystem; self.name = name }
        init?(wire: String?) {
            guard let wire, let i = wire.firstIndex(of: ":"), i != wire.startIndex,
                  wire.index(after: i) != wire.endIndex else { return nil }
            ecosystem = String(wire[..<i]); name = String(wire[wire.index(after: i)...])
        }
    }

    /// Event types whose rows keep their raw data (`detail`).
    nonisolated static let detailedTypes: Set<String> = ["net.flow", "agent.reasoning"]

    nonisolated static func foundation(_ d: [String: AnyJSON]) -> Any? {
        (try? JSONEncoder().encode(d)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
    nonisolated static func anyJSON(_ v: Any?) -> [String: AnyJSON]? {
        guard let v, JSONSerialization.isValidJSONObject(v),
              let data = try? JSONSerialization.data(withJSONObject: v) else { return nil }
        return try? JSONDecoder().decode([String: AnyJSON].self, from: data)
    }

    /// The destination and deciding rule of a firewall connection verdict.
    public struct Firewall: Sendable, Equatable {
        /// The hostname (DNS-snooped name, SNI, CONNECT host); nil for a flow
        /// to a bare IP.
        public var host: String?
        public var ip: String?
        public var port: Int?
        /// "tcp" / "udp" (or "ipv6" for the v6 drop).
        public var proto: String?
        /// The deciding rule's text (`EgressPolicy.Rule.text`); nil = the
        /// default action decided.
        public var rule: String?
        public var denied: Bool
        /// False for drops that aren't a ruleset decision (IPv6 / QUIC / IP
        /// fragments) — nothing a rule change would alter.
        public var byPolicy: Bool
        /// The destination's other DNS names (CNAME targets, other names
        /// seen for its address) — `host` is the one the guest asked for.
        public var aliases: [String] = []
        /// The program the guest's attestor named for a denied connection,
        /// as decided: what this block's Allow grants.
        public var exe: String? = nil

        public init(host: String?, ip: String?, port: Int?, proto: String?, rule: String?,
                    denied: Bool, byPolicy: Bool, aliases: [String] = [], exe: String? = nil) {
            self.host = host; self.ip = ip; self.port = port; self.proto = proto
            self.rule = rule; self.denied = denied; self.byPolicy = byPolicy
            self.aliases = aliases; self.exe = exe
        }

        var wire: [String: Any] {
            var d: [String: Any] = ["denied": denied, "byPolicy": byPolicy]
            if !aliases.isEmpty { d["aliases"] = aliases }
            if let host { d["host"] = host }
            if let ip { d["ip"] = ip }
            if let port { d["port"] = port }
            if let proto { d["proto"] = proto }
            if let rule { d["rule"] = rule }
            if let exe { d["exe"] = exe }
            return d
        }

        init?(wire d: [String: Any]?) {
            guard let d else { return nil }
            self.init(host: d["host"] as? String, ip: d["ip"] as? String, port: d["port"] as? Int,
                      proto: d["proto"] as? String, rule: d["rule"] as? String,
                      denied: d["denied"] as? Bool ?? false, byPolicy: d["byPolicy"] as? Bool ?? false,
                      aliases: d["aliases"] as? [String] ?? [], exe: d["exe"] as? String)
        }
    }

    /// A routine row folds into an earlier one with the same `coalesceKey`
    /// seen within this long (sliding: each repeat restarts it).
    nonisolated static let coalesceWindow: TimeInterval = 10 * 60

    /// Fold `e` into `events` (oldest first): a repeat of a recent row with the
    /// same `coalesceKey` (same profile) replaces it — moved to the end, time
    /// bumped, count incremented — instead of adding a row. True when it
    /// folded.
    /// `keepFirst`: the merged row keeps the first occurrence's time as its
    /// `firstTime`, so folding it again (`load`, a day at a time) measures
    /// from there, as folding its raw lines would.
    @discardableResult
    nonisolated static func coalesce(_ e: Event, into events: inout [Event], keepFirst: Bool = false) -> Bool {
        if let key = e.coalesceKey {
            // Look back a bounded number of rows; routine repeats are recent.
            let lowerBound = max(0, events.count - 500)
            let start = e.firstTime ?? e.time
            var i = events.count - 1
            while i >= lowerBound {
                let old = events[i]
                if old.time < start.addingTimeInterval(-coalesceWindow) { break }
                if old.coalesceKey == key, old.profileID == e.profileID, old.machine == e.machine {
                    var merged = Event(time: e.time, engine: e.engine, condition: e.condition,
                                       decision: e.decision, kind: e.kind, profileID: e.profileID,
                                       workspace: e.workspace ?? old.workspace, machine: e.machine,
                                       count: saturatingSum(old.count ?? 1, e.count ?? 1))
                    merged.coalesceKey = key
                    merged.rowID = old.stableID
                    merged.firewall = e.firewall ?? old.firewall
                    merged.package = e.package ?? old.package
                    merged.eventType = e.eventType ?? old.eventType
                    merged.detail = e.detail ?? old.detail
                    if keepFirst { merged.firstTime = old.firstTime ?? old.time }
                    events.remove(at: i)
                    events.append(merged)
                    return true
                }
                i -= 1
            }
        }
        events.append(e)
        return false
    }

    /// This Mac's events, oldest first (the most recent `cap` in memory; the
    /// full history is on disk).
    public private(set) var events: [Event] = []
    /// Mirrored hosts' events (fat client), by host name.
    public private(set) var remote: [String: [Event]] = [:]
    /// The host behind each of `remote`'s keys (its id): what the window
    /// calls it is made from these.
    private(set) var machineHosts: [String: RemoteHost] = [:]

    func noteMachine(_ key: String, host: RemoteHost) {
        if machineHosts[key] != host { machineHosts[key] = host }
    }

    /// What the window calls a machine: this Mac (nil), else the host's
    /// label, unique among every host it has rows from (saved or a peer).
    func machineLabel(_ key: String?) -> String {
        guard let key else { return NSLocalizedString("This Mac", comment: "security timeline") }
        guard let host = machineHosts[key] else { return key }
        return Self.machineLabels(Array(machineHosts.values))[host.id] ?? key
    }

    /// Hosts' labels, unique among them: the name (or address); with the
    /// address and port when another host has the same name; then, for any
    /// label still shared (a name spelled like another's addressed label,
    /// two records of one machine), the id too.
    nonisolated static func machineLabels(_ hosts: [RemoteHost]) -> [UUID: String] {
        func base(_ h: RemoteHost) -> String { h.name.isEmpty ? h.address : h.name }
        var bases: [String: Int] = [:]
        for h in hosts { bases[base(h), default: 0] += 1 }
        var out: [UUID: String] = [:]
        for h in hosts { out[h.id] = bases[base(h)] == 1 ? base(h) : "\(base(h)) (\(h.address):\(h.port))" }
        for pass in 0..<2 {
            var counts: [String: Int] = [:]
            for v in out.values { counts[v, default: 0] += 1 }
            for h in hosts where (counts[out[h.id] ?? ""] ?? 0) > 1 {
                out[h.id] = "\(out[h.id] ?? base(h)) · \(pass == 0 ? String(h.id.uuidString.prefix(8)) : h.id.uuidString)"
            }
        }
        return out
    }
    private static let cap = 5000
    /// The next row's `seq`. Starts over at each launch: `epoch` says which.
    private var nextSeq = 0
    /// This run of the timeline: a fat client compares `seq`s only between
    /// rows of the same one.
    public let epoch = UUID().uuidString
    /// Days of history kept on disk (Preferences › Tracing › Security
    /// history): 0 = forever. Unset = 90.
    nonisolated static let retentionKey = "securityTimeline.retentionDays"
    nonisolated static var retentionDays: Int {
        UserDefaults.standard.object(forKey: retentionKey) == nil ? 90 : UserDefaults.standard.integer(forKey: retentionKey)
    }
    /// The time range the Overview counts and the Timeline opens on, in hours:
    /// 0 = all history. Unset = 24.
    nonisolated static let defaultRangeKey = "securityTimeline.defaultRangeHours"
    nonisolated static var defaultRangeHours: Int {
        UserDefaults.standard.object(forKey: defaultRangeKey) == nil ? 24 : UserDefaults.standard.integer(forKey: defaultRangeKey)
    }
    /// The ranges offered, in hours (0 = all).
    nonisolated static let rangeChoices = [1, 24, 168, 720, 0]
    nonisolated static func rangeTitle(hours: Int) -> String {
        switch hours {
        case 1:   return NSLocalizedString("Last hour", comment: "security time range")
        case 24:  return NSLocalizedString("Last 24 hours", comment: "security time range")
        case 168: return NSLocalizedString("Last 7 days", comment: "security time range")
        case 720: return NSLocalizedString("Last 30 days", comment: "security time range")
        default:  return NSLocalizedString("All history", comment: "security time range")
        }
    }

    /// Apply a changed retention now (not only at the next launch).
    public func pruneNow() {
        guard let dir = directory else { return }
        io.async { Self.prune(dir) }
    }

    /// This Mac's and every mirrored host's events, oldest first.
    public var allEvents: [Event] {
        guard !remote.isEmpty else { return events }
        return (events + remote.values.flatMap { $0 }).sorted { $0.time < $1.time }
    }

    /// A workspace's name, for the rows (set by the app).
    @ObservationIgnored public var workspaceName: @MainActor (UUID) -> String? = { _ in nil }

    /// Where the daily logs go; nil keeps the timeline in memory only
    /// (tests).
    private let directory: URL?
    private let io = DispatchQueue(label: "io.bromure.security-timeline", qos: .utility)
    /// Events before this were cleared from the view (still on disk).
    private static let clearedAtKey = "securityTimeline.clearedAt"

    public init(directory: URL?) {
        self.directory = directory
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clearedAt = UserDefaults.standard.double(forKey: Self.clearedAtKey)
        Self.recoverJournal(in: directory)
        events = Self.load(from: directory, limit: Self.cap, after: clearedAt)
        for i in events.indices { events[i].seq = nextSeq; nextSeq += 1 }
        let dir = directory
        io.async { Self.prune(dir); Self.redactLegacyPreviews(in: dir) }
    }

    /// The app's timeline: persisted in the support folder, except in a test
    /// run (which must never write the user's history).
    private static func defaultDirectory() -> URL? {
        let testing = isTestRun()
        guard !testing else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("BromureAC/security-timeline", isDirectory: true)
    }

    /// Record a raw `BACEventEmitter` event. Callable from any thread (the
    /// proxy fires these off the main actor); it hops to the main actor to
    /// mutate. Non-security event types (file/command/tool/llm activity) map
    /// to nil and are ignored — this is a security view, not an activity log.
    nonisolated public func record(profileID: UUID, eventType: String,
                                   eventData: [String: AnyJSON]) {
        guard var e = Self.map(profileID: profileID, eventType: eventType,
                               eventData: eventData, now: Date()) else { return }
        if Self.detailedTypes.contains(eventType) { e.eventType = eventType; e.detail = eventData }
        // A sandbox denial keeps its path and program: the Sandbox drawer
        // offers to allow the path from it.
        if eventType == "sentry.event", case .string("sandbox_denial")? = eventData["category"] {
            e.eventType = eventType; e.detail = eventData
        }
        Task { @MainActor in self.append(e) }
    }

    /// Append an event of this Mac's: into the view and onto the disk log.
    public func append(_ e: Event) {
        var e = e
        if e.workspace == nil { e.workspace = workspaceName(e.profileID) }
        // Routine repeats fold into one row; `load` folds the disk log the
        // same way.
        let folded = Self.coalesce(e, into: &events)
        // The new (or moved) row is the last one: numbered after every other.
        events[events.count - 1].seq = nextSeq
        nextSeq += 1
        if events.count > Self.cap { events.removeFirst(events.count - Self.cap) }
        // A repeat isn't a line of its own: a busy client's connections to
        // one allowed host wrote a line each -- thousands a day for one row
        // (Finding: "Deduplicated allowed connections evict distinct
        // timeline events on restart"). Repeats wait a moment and go down
        // as one line with their count; a new row writes them first, so
        // the log stays in order and a row never folds into a later one.
        if folded, let key = e.coalesceKey, directory != nil {
            holdRepeat(e, key: "\(e.profileID.uuidString)|\(key)")
        } else {
            flushRepeats()
            persist(e)
        }
    }

    /// Repeats folded since the last write, by row: the latest, the
    /// first's time, how many, and the batch's id (its line carries it).
    private struct HeldRepeats { var last: Event; var first: Date; var count: Int; var batch = UUID() }
    private var heldRepeats: [String: HeldRepeats] = [:] {
        didSet { journalHeld() }
    }
    private var repeatFlushScheduled = false
    /// How long a repeat may wait to be written.
    nonisolated static let repeatFlushDelay: TimeInterval = 5

    private func holdRepeat(_ e: Event, key: String) {
        if var h = heldRepeats[key] {
            h.last = e
            h.count = saturatingSum(h.count, e.count ?? 1)
            heldRepeats[key] = h
        } else {
            heldRepeats[key] = HeldRepeats(last: e, first: e.time, count: e.count ?? 1)
        }
        guard !repeatFlushScheduled else { return }
        repeatFlushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.repeatFlushDelay * 1_000_000_000))
            guard let self else { return }
            self.repeatFlushScheduled = false
            self.flushRepeats()
        }
    }

    /// Write the held repeats: one line a row, oldest first.
    func flushRepeats() {
        guard !heldRepeats.isEmpty else { return }
        let held = heldRepeats.values.sorted { $0.last.time < $1.last.time }
        // In flight until their lines are on disk: the journal keeps them
        // meanwhile (see `Journal`), however many flushes overlap.
        if directory != nil {
            let lines = held.compactMap { h in
                Self.line(Self.repeatLine(h.last, first: h.first, count: h.count), batch: h.batch).map { (h.batch, $0) }
            }
            journal.lock.lock()
            journal.inFlight.append(contentsOf: lines)
            journal.lock.unlock()
        }
        for h in held { persist(Self.repeatLine(h.last, first: h.first, count: h.count), batch: h.batch) }
        heldRepeats.removeAll()
    }

    // The repeats held for those few seconds are journaled as they come, so
    // a crash, a force quit or a power cut doesn't lose them: only a normal
    // quit ran the flush (Finding CWE-778, "Buffered security timeline
    // repeats disappear on an unclean exit"). The journal is rewritten whole;
    // the next launch logs whatever of it the log lacks.
    // One per process (`repeats.pending.<pid>`): a headless agent and the
    // app can share this folder, and one's journal is never the other's.
    nonisolated static let journalPrefix = "repeats.pending."
    nonisolated static var journalName: String { journalPrefix + String(getpid()) }
    /// What the journal must hold: every batch flushed whose line isn't
    /// written yet, then every batch held. A batch leaves `inFlight` only
    /// once its line is in the log, so no rewrite -- whenever it runs --
    /// drops one the log doesn't have.
    private final class Journal: @unchecked Sendable {
        let lock = NSLock()
        var inFlight: [(batch: UUID, line: Data)] = []
        var held = Data()
        var queued = false
    }
    private let journal = Journal()

    /// The held batches, into the journal.
    private func journalHeld() {
        guard directory != nil else { return }
        var lines = Data()
        for h in heldRepeats.values.sorted(by: { $0.last.time < $1.last.time }) {
            if let l = Self.line(Self.repeatLine(h.last, first: h.first, count: h.count), batch: h.batch) { lines.append(l) }
        }
        journal.lock.lock()
        journal.held = lines
        journal.lock.unlock()
        scheduleJournalWrite()
    }

    /// Rewrite the journal: once per turn of the io queue, however many
    /// changes came in meanwhile (it writes the latest).
    private func scheduleJournalWrite() {
        guard let directory else { return }
        Self.scheduleJournalWrite(journal, to: directory.appendingPathComponent(Self.journalName),
                                  on: io, trace: diskTrace)
    }

    private nonisolated static func scheduleJournalWrite(_ j: Journal, to url: URL, on io: DispatchQueue,
                                                         trace: (@Sendable (String) -> Void)?) {
        j.lock.lock()
        let enqueue = !j.queued
        j.queued = true
        j.lock.unlock()
        guard enqueue else { return }
        io.async {
            j.lock.lock()
            var now = Data()
            for f in j.inFlight { now.append(f.line) }
            now.append(j.held)
            j.queued = false
            j.lock.unlock()
            if now.isEmpty { try? FileManager.default.removeItem(at: url) } else { try? now.write(to: url, options: .atomic) }
            trace?(now.isEmpty ? "journal-removed" : "journal")
        }
    }

    /// A flushed batch's line is in the log: it can leave the journal.
    private nonisolated static func logged(_ batch: UUID, _ j: Journal, url: URL, io: DispatchQueue,
                                           trace: (@Sendable (String) -> Void)?) {
        j.lock.lock()
        j.inFlight.removeAll { $0.batch == batch }
        j.lock.unlock()
        scheduleJournalWrite(j, to: url, on: io, trace: trace)
    }

    /// At launch, before the log is read: the journals left by runs that
    /// didn't get to write their repeats (a process that is gone; this pid's
    /// is a previous one's -- this one hasn't written yet). Each line goes to
    /// its day's log unless that log already has its batch (a crash after
    /// the write).
    nonisolated static func recoverJournal(in directory: URL) {
        // One recovery at a time: the app and a headless agent launching
        // together would both log a dead run's journal.
        // Not without it: the journals stay for the next launch.
        let lockFD = open(directory.appendingPathComponent("repeats.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { return }
        defer { close(lockFD) }
        while flock(lockFD, LOCK_EX) != 0 {
            guard errno == EINTR else { return }
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(journalPrefix) }
        for name in names {
            guard let pid = Int32(name.dropFirst(journalPrefix.count)) else { continue }
            if pid != getpid(), kill(pid, 0) == 0 || errno != ESRCH { continue }   // still running
            recoverJournal(at: directory.appendingPathComponent(name), in: directory)
        }
    }

    /// The journal goes only once every line of it is in its day's log --
    /// appended durably now, or found there whole. A line that couldn't be
    /// (a full disk, a log that won't open) keeps the journal for the next
    /// launch; it used to be deleted regardless, and those security events
    /// were gone from the log for good (Finding CWE-778, "Recovery deletes
    /// buffered repeat journal after a failed log write").
    private nonisolated static func recoverJournal(at url: URL, in directory: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        var logged: [String: Set<String>] = [:]   // by day log: the batches in it
        var allIn = true
        for raw in data.split(separator: 0x0A) {
            let line = Data(raw)
            guard let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let t = d["t"] as? Double, let batch = d["b"] as? String, UUID(uuidString: batch) != nil else { continue }
            let file = directory.appendingPathComponent(dayFormatter.string(from: Date(timeIntervalSince1970: t)) + ".jsonl")
            let present = logged[file.path] ?? loggedBatches(in: file)
            logged[file.path] = present
            if present.contains(batch) { continue }
            var out = line
            out.append(0x0A)
            if appendLines(out, to: file, durable: true) {
                logged[file.path]?.insert(batch)
            } else {
                allIn = false
            }
        }
        if allIn { try? FileManager.default.removeItem(at: url) }
    }

    /// The batches a day's log holds as `load` reads it: a record that
    /// parses as an event (`event(fromLine:)`, as the loader requires), the
    /// last one too, newline or not. A torn line (a write cut short) naming a
    /// batch is not that batch logged; a whole record whose newline didn't
    /// make it is -- the loader shows it, and replaying it counted the batch
    /// twice (Finding CWE-682, "Recovery counts a newline-truncated batch
    /// twice"). The next append adds the missing newline (`appendLines`).
    nonisolated static func loggedBatches(in file: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: file) else { return [] }
        var out: Set<String> = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let record = data[start..<end]
            if end > start, event(fromLine: record) != nil,
               let d = try? JSONSerialization.jsonObject(with: record) as? [String: Any],
               let b = d["b"] as? String { out.insert(b) }
            start = end + (end < data.endIndex ? 1 : 0)
        }
        return out
    }

    /// Append whole lines to a day's log: true only when all of `data` is
    /// there (and, `durable`, synced). O_APPEND: the app and the login agent
    /// share these logs, and each write lands at the end as it is then, never
    /// over the other's line. A write that fails is left as it is -- never
    /// cut back, which could cut the other process's line written since --
    /// and a log ending mid-line gets a newline first, so the next line
    /// doesn't run into the torn one (`loggedBatches` counts a tail only when it's a whole event).
    nonisolated static func appendLines(_ data: Data, to file: URL, durable: Bool) -> Bool {
        let fd = open(file.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let end = lseek(fd, 0, SEEK_END)
        guard end >= 0 else { return false }
        var out = data
        if end > 0 {
            var last: UInt8 = 0
            guard pread(fd, &last, 1, end - 1) == 1 else { return false }
            if last != 0x0A { out.insert(0x0A, at: out.startIndex) }
        }
        let ok = out.withUnsafeBytes { buf -> Bool in
            var written = 0
            while written < buf.count {
                let n = write(fd, buf.baseAddress! + written, buf.count - written)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        return ok && (!durable || fsync(fd) == 0)
    }

    /// At quit: the held repeats on disk before the app goes.
    public func flushForQuit() {
        flushRepeats()
        io.sync {}
        io.sync {}   // and the journal rewrite each logged batch queued: none left behind
    }

    /// What's queued for the disk, written (tests).
    func waitForDisk() { io.sync {} }
    /// Tests: hold the disk queue, to see the order its writes go in.
    func pauseDisk() { io.suspend() }
    func resumeDisk() { io.resume() }
    /// Tests: each disk write, as it's done ("log", "journal", "journal-removed").
    var diskTrace: (@Sendable (String) -> Void)?

    /// The line for `count` repeats of a row, the last being `last`.
    nonisolated static func repeatLine(_ last: Event, first: Date, count: Int) -> Event {
        var e = last
        e.count = count > 1 ? count : nil
        if count > 1 { e.firstTime = first }
        return e
    }

    /// Clear the window. The log on disk stays (it's the audit trail); the
    /// cleared events just don't come back at the next launch.
    public func clear() {
        flushRepeats()   // the audit trail keeps them
        events.removeAll()
        remote.removeAll()
        fetched.removeAll()
        // The next mirror is news again (it refills the hosts' buckets, as before).
        lastMirror.removeAll()
        mirrorRowEvents.removeAll()
        // The next delta is a full copy again: it refills the hosts' buckets.
        synced.removeAll()
        // The hosts' own totals go with their rows: the Overview counted
        // them after the rows were gone, and kept them while the host was
        // away. The next head brings them back with the rows (Finding:
        // "Clear leaves remote security totals visible after events are
        // removed").
        remoteTotals.removeAll()
        if directory != nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.clearedAtKey)
        }
    }

    // MARK: - Disk

    nonisolated static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// `batch`: a held repeats' line, so a journal entry (see `recoverJournal`)
    /// knows it reached the log.
    nonisolated static func line(_ e: Event, batch: UUID? = nil) -> Data? {
        var d: [String: Any] = ["t": e.time.timeIntervalSince1970, "e": e.engine, "c": e.condition,
                                "d": e.decision, "k": e.kind.wire, "p": e.profileID.uuidString]
        if let w = e.workspace { d["w"] = w }
        if let n = e.count { d["n"] = n }
        if let t = e.eventType, let x = e.detail.flatMap(foundation) { d["y"] = t; d["x"] = x }
        if let ck = e.coalesceKey { d["ck"] = ck }
        if let t0 = e.firstTime { d["t0"] = t0.timeIntervalSince1970 }
        if let dn = e.denials { d["dn"] = dn }
        if let fw = e.firewall { d["fw"] = fw.wire }
        if let pk = e.package { d["pk"] = pk.allowlistEntry }
        d["rid"] = e.stableID.uuidString
        if let batch { d["b"] = batch.uuidString }
        guard var data = try? JSONSerialization.data(withJSONObject: d) else { return nil }
        data.append(0x0A)
        return data
    }

    nonisolated static func event(fromLine line: Data) -> Event? {
        guard let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let t = d["t"] as? Double, let engine = d["e"] as? String,
              let condition = d["c"] as? String, let decision = d["d"] as? String else { return nil }
        // Rows written before fingerprints carry "sk-a…kUyU" previews of real
        // secrets: never show (or re-export) those characters.
        var e = Event(time: Date(timeIntervalSince1970: t), engine: engine,
                      condition: SecretFingerprint.redactLegacy(condition),
                      decision: SecretFingerprint.redactLegacy(decision),
                      kind: Decision(wire: d["k"] as? String ?? ""),
                      profileID: (d["p"] as? String).flatMap(UUID.init) ?? UUID(),
                      workspace: d["w"] as? String, count: d["n"] as? Int,
                      eventType: d["y"] as? String, detail: anyJSON(d["x"]))
        e.coalesceKey = (d["ck"] as? String).map(SecretFingerprint.redactLegacy)
        e.denials = d["dn"] as? Int
        e.firstTime = (d["t0"] as? Double).map { Date(timeIntervalSince1970: $0) }
        e.firewall = Firewall(wire: d["fw"] as? [String: Any])
        e.package = PackageRef(wire: d["pk"] as? String)
        // A row logged before rows had ids: one derived from what it says,
        // the same at every load. A fresh one each launch made the row a
        // stranger to a fat client that fetched it before the restart: its
        // next repeat came back under another id and counted twice (Finding:
        // "Legacy timeline rows duplicate after a host restart and repeat").
        e.rowID = (d["rid"] as? String).flatMap(UUID.init) ?? legacyRowID(e)
        return e
    }

    /// A stable id for a logged row without one: a hash of its persisted
    /// fields, as read (redacted -- the log's one rewrite redacts them too).
    nonisolated static func legacyRowID(_ e: Event) -> UUID {
        let fields: [String] = ["legacy-row", String(e.time.timeIntervalSince1970.bitPattern), e.engine,
                                e.condition, e.decision, e.kind.wire, e.profileID.uuidString,
                                e.coalesceKey ?? "", e.workspace ?? "", e.count.map(String.init) ?? ""]
        var b = Array(SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50   // a name-based UUID (version 5 layout)
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Rewrite the daily logs so no legacy secret preview stays on disk.
    /// Idempotent; only files that change are rewritten (atomically).
    nonisolated static func redactLegacyPreviews(in directory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".jsonl") {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8), text.contains("…") else { continue }
            var changed = false
            var out = Data()
            for raw in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                let lineData = Data(raw)
                if let d = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    var m = d
                    for k in ["c", "d", "ck"] {
                        if let s = d[k] as? String {
                            let r = SecretFingerprint.redactLegacy(s)
                            if r != s { m[k] = r; changed = true }
                        }
                    }
                    if let enc = try? JSONSerialization.data(withJSONObject: m) { out.append(enc) } else { out.append(lineData) }
                } else {
                    out.append(lineData)
                }
                out.append(0x0A)
            }
            if changed { try? out.write(to: url, options: .atomic) }
        }
    }

    private func persist(_ e: Event, batch: UUID? = nil) {
        guard let directory, let data = Self.line(e, batch: batch) else { return }
        let trace = diskTrace
        let file = directory.appendingPathComponent(Self.dayFormatter.string(from: e.time) + ".jsonl")
        let (j, io, url) = (journal, io, directory.appendingPathComponent(Self.journalName))
        io.async {
            // Not written: a repeats batch stays in the journal (the next
            // launch logs it). Whole or not at all, and a batch synced
            // before it leaves the journal (`appendLines`).
            let wrote = Self.appendLines(data, to: file, durable: batch != nil)
            trace?(batch == nil ? "log" : "log-repeats")
            if let batch, wrote { Self.logged(batch, j, url: url, io: io, trace: trace) }
        }
    }

    /// The most recent `limit` rows (newer than `after`), oldest first,
    /// reading the daily logs newest first. The limit counts rows, folded:
    /// counting lines, a log of one row's thousands of repeats filled it,
    /// and the distinct decisions before them didn't come back (Finding:
    /// "Deduplicated allowed connections evict distinct timeline events on
    /// restart").
    ///
    /// A day at a time, each line parsed once: a day's lines fold into its
    /// rows as they are read, and those rows fold in before the newer days'
    /// (bounded: fewer than `limit` of them, or the loading is done). It used
    /// to keep every raw line of every day read and refold them all after
    /// each day -- with logs written before repeats were batched, thousands
    /// of one row's lines a day over 90 days of retention, at launch, on the
    /// main thread (Finding: "Timeline startup replays unbounded historical
    /// repeat logs"). Rows keep their first occurrence's time while folding
    /// (`keepFirst`), so a row a day's first lines continue folds as before.
    nonisolated static func load(from directory: URL, limit: Int, after: TimeInterval) -> [Event] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }.sorted(by: >)
        // A day before the window was cleared has nothing to show.
        let clearedDay = after > 0 ? dayFormatter.string(from: Date(timeIntervalSince1970: after)) : nil
        var newer: [Event] = []   // the rows of the days read so far, oldest first
        for name in files {
            if let clearedDay, String(name.dropLast(6)) < clearedDay { break }
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
            // Folded as parsed while the day is in time order (the usual
            // case: no day's lines held twice); from scratch, sorted, once a
            // line is older than the one before it (`chronological`).
            var rows: [Event] = []
            var last: Date?
            let inOrder = eachEvent(in: data, after: after) { e in
                if let last, e.time < last { return false }
                last = e.time
                coalesce(e, into: &rows, keepFirst: true)
                return true
            }
            if !inOrder {
                rows = []
                for e in chronological(data, after: after) { coalesce(e, into: &rows, keepFirst: true) }
            }
            guard !rows.isEmpty else { continue }
            for e in newer { coalesce(e, into: &rows, keepFirst: true) }
            newer = rows
            if newer.count >= limit { break }
        }
        return Array(newer.suffix(limit))
    }

    /// A day log's events newer than `after`, in time order -- not file
    /// order. The app and the login agent share these logs, and a dead run's
    /// journal is replayed by the next launch (`recoverJournal`): its older
    /// repeats land after the other process's newer lines. Folded in file
    /// order, the older row showed after the newer one, and its look-back
    /// (`coalesce`) could merge rows further apart than its window -- a wrong
    /// count, a distinct decision hidden (Finding: "Journal replay appends
    /// old repeat batches after newer shared-log events"). Equal times keep
    /// their file order.
    nonisolated static func chronological(_ data: Data, after: TimeInterval) -> [Event] {
        var out: [Event] = []
        _ = eachEvent(in: data, after: after) { out.append($0); return true }
        return out.enumerated().sorted { a, b in
            a.element.time != b.element.time ? a.element.time < b.element.time : a.offset < b.offset
        }.map(\.element)
    }

    /// A day log's events newer than `after`, in file order, to `body` --
    /// until it returns false (then false).
    nonisolated static func eachEvent(in data: Data, after: TimeInterval, _ body: (Event) -> Bool) -> Bool {
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            if end > start, let e = event(fromLine: data[start..<end]), e.time.timeIntervalSince1970 > after {
                guard body(e) else { return false }
            }
            start = end + (end < data.endIndex ? 1 : 0)
        }
        return true
    }

    /// Drop daily logs past the retention window.
    nonisolated static func prune(_ directory: URL, now: Date = Date()) {
        let days = retentionDays
        guard days > 0 else { return }   // kept forever
        let cutoff = dayFormatter.string(from: now.addingTimeInterval(-Double(days) * 86400))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".jsonl") && String(name.dropLast(6)) < cutoff {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - Fat-client mirror

    /// The security engines (credential broker, firewall, guardrails, MiTM)
    /// run on the HOST, so the host owns the live timeline. A fat client mirrors
    /// a remote host and runs no engines of its own — its local store would
    /// stay empty and the Security Timeline window blank. These two methods
    /// ship the host's recent decisions over `/state` and rebuild them on the
    /// client so the window works there too.

    /// Serialize the most recent events for the `/state` snapshot. Bounded —
    /// the window is a "what just happened" view, not the full 5000-cap history.
    public func mirrorRows(limit: Int = mirrorLimit, since: Date? = nil) -> [[String: Any]] {
        if since == nil, limit == Self.mirrorLimit { return mirroredRows() }
        let pool = since.map { t in events.filter { $0.time >= t } } ?? events
        return pool.suffix(limit).map(Self.wire)
    }

    public nonisolated static let mirrorLimit = 750

    /// The live mirror's rows as last encoded. The state feed asks for them
    /// twice a second, and they change only when a row is added.
    @ObservationIgnored private var mirrorMemo: (mark: SyncMark, bySeq: [Int: [String: Any]], rows: [[String: Any]])?

    private func mirroredRows() -> [[String: Any]] {
        let mark = SyncMark(epoch: epoch, last: lastSeq, oldest: oldestRetainedSeq)
        if let m = mirrorMemo, m.mark == mark { return m.rows }
        // A row that changes gets a new number (`append`), so one with a
        // known number is as it was.
        let known = mirrorMemo?.bySeq ?? [:]
        var bySeq: [Int: [String: Any]] = [:]
        let rows = events.suffix(Self.mirrorLimit).map { e -> [String: Any] in
            let row = e.seq.flatMap { known[$0] } ?? Self.wire(e)
            if let s = e.seq { bySeq[s] = row }
            return row
        }
        mirrorMemo = (mark, bySeq, rows)
        return rows
    }

    /// A row as the host sends it to a fat client (mirror, history, delta).
    nonisolated static func wire(_ e: Event) -> [String: Any] {
            var r: [String: Any] = [
                "t": e.time.timeIntervalSince1970,
                "engine": e.engine,
                "condition": e.condition,
                "decision": e.decision,
                "kind": e.kind.wire,
                "profileID": e.profileID.uuidString,
            ]
            if let w = e.workspace { r["workspace"] = w }
            if let n = e.count { r["count"] = n }
            if let t = e.eventType, let x = e.detail.flatMap(Self.foundation) { r["type"] = t; r["detail"] = x }
            if let ck = e.coalesceKey { r["ck"] = ck }
            r["rid"] = e.stableID.uuidString
            if let sq = e.seq { r["sq"] = sq }
            if let dn = e.denials { r["dn"] = dn }
            if let fw = e.firewall { r["fw"] = fw.wire }
            if let pk = e.package { r["pk"] = pk.allowlistEntry }
            return r
    }

    /// A host's events in the last `hours` (0 = all it holds), as many as its
    /// own window counts (the in-memory cap): what a fat client's Security
    /// window fetches, so its numbers are the server's. The live mirror is
    /// only the most recent rows.
    public func historyRows(hours: Int) -> [[String: Any]] {
        mirrorRows(limit: Self.cap, since: hours > 0 ? Date().addingTimeInterval(-Double(hours) * 3600) : nil)
    }

    /// Rebuild a mirrored host's events from its snapshot (fat client). The
    /// host is authoritative for its own bucket, which this replaces; this
    /// Mac's events and other hosts' are left alone.
    /// What the host still holds (its in-memory cap prunes from the front):
    /// `oldestSeq` with its `epoch`, the first row it holds; fetched rows
    /// before it are gone on the host and go here too. An older host sends
    /// only `oldestRetained`, its first row's time.
    public func applyMirror(_ rows: [[String: Any]], host: String, oldestRetained: Date? = nil,
                            oldestSeq: Int? = nil, epoch: String? = nil) {
        let input = MirrorInput(rows: rows as NSArray, oldestRetained: oldestRetained, oldestSeq: oldestSeq,
                                epoch: epoch, historyVersion: historyVersion[host] ?? 0)
        if let last = lastMirror[host], last.historyVersion == input.historyVersion,
           last.oldestRetained == oldestRetained, last.oldestSeq == oldestSeq, last.epoch == epoch,
           last.rows.isEqual(to: rows) {
            return
        }
        // Decoded afresh only for rows not in the last mirror.
        let known = mirrorRowEvents[host] ?? [:]
        var decoded: [MirrorRowKey: Event] = [:]
        decoded.reserveCapacity(rows.count)
        var mirror: [Event] = []
        mirror.reserveCapacity(rows.count)
        for r in rows {
            let key = MirrorRowKey(r)
            // A row seen twice in one mirror is two events: one id each.
            if decoded[key] == nil, let e = known[key] {
                decoded[key] = e
                mirror.append(e)
            } else if let e = Self.events([r], host: host).first {
                if decoded[key] == nil { decoded[key] = e }
                mirror.append(e)
            }
        }
        mirrorRowEvents[host] = decoded
        defer { lastMirror[host] = MirrorInput(rows: input.rows, oldestRetained: oldestRetained, oldestSeq: oldestSeq,
                                               epoch: epoch, historyVersion: historyVersion[host] ?? 0) }
        // No rows: the host holds none -- its bucket empties, history too.
        if mirror.isEmpty {
            if fetched[host] != nil { historyVersion[host, default: 0] += 1 }
            fetched[host] = nil; fetchedEpoch[host] = nil
        }
        let retention: Retention
        if let oldestSeq, let epoch {
            // Numbers from another run of the host (it restarted since the
            // fetch) say nothing about these rows: none dropped until a new
            // fetch replaces them (`historyIsStale`).
            retention = fetchedEpoch[host] == epoch ? .sequence(oldestSeq) : .unknown
        } else {
            retention = .time(oldestRetained)
        }
        if let history = fetched[host] {
            switch retention {
            case .sequence(let first): fetched[host] = history.filter { $0.seq.map { $0 >= first } ?? true }
            case .time(let t?):        fetched[host] = history.filter { $0.time >= t }
            case .time(nil), .unknown: break
            }
        }
        remote[host] = Self.merged(history: fetched[host] ?? [], mirror: mirror, retention: retention)
    }

    /// The host's history was fetched from an earlier run of it (or from a
    /// host that didn't say which): fetch it again.
    public func historyIsStale(host: String, epoch: String?) -> Bool {
        guard let epoch, fetched[host] != nil else { return false }
        return fetchedEpoch[host] != epoch
    }

    /// The oldest event this Mac holds in memory (what its window counts
    /// from), for an older fat client's mirror: nil with none. Not the
    /// oldest TIME: a clock set back puts later rows before it.
    public var oldestRetained: Date? { events.first?.time }   // oldest first; a repeat moves to the end
    /// The first row this Mac holds in memory, by `seq` (with `epoch`).
    public var oldestRetainedSeq: Int? { events.first?.seq }

    /// A host's history for the window's range, as last fetched (fat
    /// client): the mirror merges into this one, not into earlier mirrors,
    /// so rows the host has since pruned don't linger.
    @ObservationIgnored private var fetched: [String: [Event]] = [:]
    /// The run of the host each fetched history came from.
    @ObservationIgnored private var fetchedEpoch: [String: String] = [:]

    /// The last mirror applied per host, as it came (rows and retention
    /// words) and against which fetched history: the same again changes
    /// nothing, so it isn't decoded, merged or published again. A fat client
    /// gets one with every snapshot, several a second, and rebuilding it each
    /// time redrew the open timeline window from scratch -- most of the main
    /// thread while typing.
    private struct MirrorInput {
        let rows: NSArray
        let oldestRetained: Date?
        let oldestSeq: Int?
        let epoch: String?
        let historyVersion: Int
    }
    @ObservationIgnored private var lastMirror: [String: MirrorInput] = [:]
    /// Bumped when a host's fetched history is replaced.
    @ObservationIgnored private var historyVersion: [String: Int] = [:]
    /// The events the last mirror's rows decoded to, by row: an unchanged row
    /// keeps its event -- and its `id`, so the window's table sees one new
    /// row, not all of them replaced -- and isn't redacted again.
    @ObservationIgnored private var mirrorRowEvents: [String: [MirrorRowKey: Event]] = [:]

    /// A mirror row as a dictionary key. `NSDictionary.hash` is its entry
    /// count, so keyed directly every row of a mirror fell in one bucket and
    /// each lookup compared it with all the others, value by value: hundreds
    /// of thousands of dictionary comparisons per snapshot, most of the fat
    /// client's main thread (scrolling the session list barely moved). The
    /// hash is the row's own identity -- its id, time, number and counts --
    /// and equality is still the whole row.
    struct MirrorRowKey: Hashable {
        let row: NSDictionary
        private let hash: Int

        init(_ row: [String: Any]) {
            self.row = row as NSDictionary
            var h = Hasher()
            h.combine(row.count)
            h.combine(row["rid"] as? String)
            h.combine(row["t"] as? Double)
            h.combine(row["sq"] as? Int)
            h.combine(row["count"] as? Int)
            h.combine(row["dn"] as? Int)
            hash = h.finalize()
        }

        static func == (a: Self, b: Self) -> Bool { a.hash == b.hash && a.row.isEqual(b.row) }
        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
    }

    // MARK: - Fat-client sync: deltas and the host's totals

    /// A fat client used to get the host's last 750 rows with every `/state`
    /// snapshot, several a second, and to rebuild its counts from them: the
    /// same rows over and over, and numbers that could differ from the host's
    /// (its clock, its range, its locale's engine names). Now each snapshot
    /// carries only `head()`: which run of the host, the last row it numbered,
    /// the first it still holds, and its own totals for each range. The client
    /// asks `/security-timeline?after=` for the rows it hasn't got
    /// (`deltaBody`), and shows the host's totals as they are.

    /// The last row this Mac numbered (nil before the first).
    public var lastSeq: Int? { nextSeq > 0 ? nextSeq - 1 : nil }

    @ObservationIgnored private var totalsMemo: (mark: SyncMark, from: Date, until: Date, wire: [String: Any])?

    /// What `/state` says of this Mac's timeline: cheap, and the same while
    /// nothing changes.
    public func head(now: Date = Date()) -> [String: Any] {
        let mark = SyncMark(epoch: epoch, last: lastSeq, oldest: oldestRetainedSeq)
        if let t = totalsMemo, t.mark == mark, t.from <= now, now <= t.until {
            // counted already: no row came, or grew too old for a range
        } else {
            totalsMemo = (mark, now, Totals.unchangedUntil(events, now: now), Totals.wire(Totals.byRange(events, now: now)))
        }
        var h: [String: Any] = ["epoch": epoch, "totals": totalsMemo?.wire ?? [:]]
        if let lastSeq { h["last"] = lastSeq }
        if let first = oldestRetainedSeq { h["oldest"] = first }
        return h
    }

    /// The rows numbered after `after` in this run (`epoch`); every row held
    /// when the client has none, or has another run's (`delta` false: they
    /// replace its copy). A row folded again (a repeat) moved to the end with
    /// a new number, so it's sent again and replaces the client's copy by id.
    /// Rows pruned from the front since: the client drops what's before
    /// `oldest`.
    public func deltaBody(after: Int?, epoch asked: String?) -> [String: Any] {
        let delta = after != nil && asked == epoch
        var start = 0
        if delta, let after {
            // Numbered in order: the first row past `after`.
            var lo = 0, hi = events.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if (events[mid].seq ?? Int.min) > after { hi = mid } else { lo = mid + 1 }
            }
            start = lo
        }
        var body: [String: Any] = ["epoch": epoch, "delta": delta, "rows": events[start...].map(Self.wire)]
        if let lastSeq { body["last"] = lastSeq }
        if let first = oldestRetainedSeq { body["oldest"] = first }
        return body
    }

    /// Where a host's copy stands: its run, last row and first row.
    struct SyncMark: Equatable {
        var epoch: String
        var last: Int?
        var oldest: Int?

        init(epoch: String, last: Int?, oldest: Int?) {
            self.epoch = epoch; self.last = last; self.oldest = oldest
        }
        /// From a head or a delta body.
        init?(_ d: [String: Any]) {
            guard let epoch = d["epoch"] as? String else { return nil }
            self.init(epoch: epoch, last: d["last"] as? Int, oldest: d["oldest"] as? Int)
        }
    }
    @ObservationIgnored private var synced: [String: SyncMark] = [:]

    /// Whether a host's head says there's something this copy hasn't got.
    func needsDelta(host: String, head: SyncMark) -> Bool { synced[host] != head }

    /// What to ask the host for: the rows after these, of this run, and the
    /// mark the reply is relative to (handed back to `applyDelta`).
    func deltaQuery(host: String) -> (after: Int?, epoch: String?, base: SyncMark?) {
        guard let m = synced[host] else { return (nil, nil, nil) }
        return (m.last, m.epoch, m)
    }

    /// The hosts' own totals, by range (hours), as their last head said.
    public private(set) var remoteTotals: [String: [Int: Totals]] = [:]

    func applyRemoteTotals(_ totals: [Int: Totals], host: String) {
        if remoteTotals[host] != totals { remoteTotals[host] = totals }
    }

    /// A host that synced by deltas now sends only the mirror (it was
    /// downgraded): its totals and sync mark are from that run, and its
    /// next mirror must apply even if it matches one from before the deltas
    /// (Finding: "Older host fallback keeps stale delta totals and disables
    /// history fetching").
    func forgetDeltaSync(host: String) {
        if remoteTotals[host] != nil { remoteTotals[host] = nil }
        synced[host] = nil
        lastMirror[host] = nil
    }

    /// Apply a host's reply to `/security-timeline?after=`. Rows already held
    /// keep their events (and ids: the table sees only what's new).
    ///
    /// `base` is the mark the request was made from (`deltaQuery`). A reply
    /// to a request made before this copy's mark changed -- a Clear, or the
    /// host dropped, while it was under way -- is dropped: taken as a full
    /// copy it held only the rows after the old mark and recorded them as
    /// all, so the older rows the host still holds never came back. The
    /// next head asks again, from the mark as it is now (Finding: "In-flight
    /// delta after Clear permanently skips retained host rows").
    @discardableResult
    func applyDelta(_ body: [String: Any], host: String, base: SyncMark?) -> Bool {
        guard synced[host] == base else { return false }
        guard let mark = SyncMark(body), let rows = body["rows"] as? [[String: Any]] else { return false }
        let delta = (body["delta"] as? Bool) == true && synced[host]?.epoch == mark.epoch
        let new = Self.events(rows, host: host)
        let before = remote[host] ?? []
        var bucket = delta ? before : []
        if delta, !new.isEmpty {
            let ids = Set(new.map(\.stableID))
            bucket.removeAll { ids.contains($0.stableID) }
        }
        bucket += new
        // What the host no longer holds goes here too (none held: none here).
        if let first = mark.oldest {
            bucket.removeAll { ($0.seq ?? Int.max) < first }
        } else {
            bucket.removeAll()
        }
        if bucket.count > Self.cap { bucket.removeFirst(bucket.count - Self.cap) }
        synced[host] = mark
        // Nothing new, nothing dropped: not republished (the window stays).
        if delta, new.isEmpty, bucket.count == before.count, remote[host] != nil { return true }
        remote[host] = bucket
        return true
    }

    /// What the Overview's tiles count. Shared by the window and the host's
    /// head, so a fat client shows the numbers the host's own window does.
    public struct Totals: Equatable, Sendable {
        public var blocked = 0
        public var allowed = 0
        public var credential = 0
        public var supplyChain = 0
        public var pii = 0
        public var sandbox = 0
        /// Any Guest sandbox row (blocked or not): its tile is shown.
        public var sandboxSeen = false

        public init() {}

        struct Engines {
            let credential = NSLocalizedString("Credential brokering", comment: "Security Timeline engine")
            let supplyChain = NSLocalizedString("Supply chain", comment: "Security Timeline engine")
            let pii = NSLocalizedString("PII protection", comment: "Security Timeline engine")
            let sandbox = NSLocalizedString("Guest sandbox", comment: "Security Timeline engine")
        }

        // Saturating: a row's count can come from a guest (a sentry
        // denial's), and an overflow here took the whole daemon down.
        mutating func add(_ e: Event, _ engines: Engines) {
            switch e.kind {
            case .blocked: blocked = saturatingSum(blocked, e.occurrences)
            case .allowed: allowed = saturatingSum(allowed, e.occurrences)
            case .info: break
            }
            // Swaps and values, not rows: a coalesced row carries its count.
            if e.engine == engines.credential { credential = saturatingSum(credential, e.count ?? 1) }
            else if e.engine == engines.supplyChain { supplyChain = saturatingSum(supplyChain, 1) }
            else if e.engine == engines.pii { pii = saturatingSum(pii, e.count ?? 1) }
            else if e.engine == engines.sandbox {
                sandboxSeen = true
                if e.kind == .blocked { sandbox = saturatingSum(sandbox, e.occurrences) }
            }
        }

        static func + (a: Self, b: Self) -> Self {
            var t = a
            t.blocked = saturatingSum(a.blocked, b.blocked); t.allowed = saturatingSum(a.allowed, b.allowed)
            t.credential = saturatingSum(a.credential, b.credential); t.supplyChain = saturatingSum(a.supplyChain, b.supplyChain)
            t.pii = saturatingSum(a.pii, b.pii); t.sandbox = saturatingSum(a.sandbox, b.sandbox)
            t.sandboxSeen = a.sandboxSeen || b.sandboxSeen
            return t
        }

        static func of<S: Sequence>(_ events: S) -> Self where S.Element == Event {
            let engines = Engines()
            var t = Self()
            for e in events { t.add(e, engines) }
            return t
        }

        /// Every range the window offers (`rangeChoices`), in one pass.
        static func byRange(_ events: [Event], now: Date) -> [Int: Self] {
            let engines = Engines()
            var out: [Int: Self] = [:]
            for h in rangeChoices { out[h] = Self() }
            for e in events {
                let age = now.timeIntervalSince(e.time)
                for h in rangeChoices where h == 0 || age <= Double(h) * 3600 {
                    out[h]?.add(e, engines)
                }
            }
            return out
        }

        /// The last moment `byRange` still gives what it gives at `now`:
        /// when the next row grows too old for a range.
        static func unchangedUntil(_ events: [Event], now: Date) -> Date {
            var until = Date.distantFuture
            for e in events {
                for h in rangeChoices where h != 0 {
                    let leaves = e.time.addingTimeInterval(Double(h) * 3600)
                    if leaves >= now, leaves < until { until = leaves }
                }
            }
            return until
        }

        static func wire(_ byRange: [Int: Self]) -> [String: Any] {
            var d: [String: Any] = [:]
            for (h, t) in byRange {
                d[String(h)] = ["blocked": t.blocked, "allowed": t.allowed, "credential": t.credential,
                                "supplyChain": t.supplyChain, "pii": t.pii, "sandbox": t.sandbox,
                                "sandboxSeen": t.sandboxSeen]
            }
            return d
        }

        static func byRange(wire: [String: Any]?) -> [Int: Self]? {
            guard let wire else { return nil }
            var out: [Int: Self] = [:]
            for (k, v) in wire {
                guard let h = Int(k), let d = v as? [String: Any] else { continue }
                var t = Self()
                t.blocked = d["blocked"] as? Int ?? 0
                t.allowed = d["allowed"] as? Int ?? 0
                t.credential = d["credential"] as? Int ?? 0
                t.supplyChain = d["supplyChain"] as? Int ?? 0
                t.pii = d["pii"] as? Int ?? 0
                t.sandbox = d["sandbox"] as? Int ?? 0
                t.sandboxSeen = d["sandboxSeen"] as? Bool ?? false
                out[h] = t
            }
            return out
        }
    }

    /// A host's full history for the window's range (fetched): replaces its
    /// bucket. Later mirrors merge into it.
    public func applyHistory(_ rows: [[String: Any]], host: String, epoch: String? = nil) {
        let history = Self.events(rows, host: host)
        fetched[host] = history
        fetchedEpoch[host] = epoch
        historyVersion[host, default: 0] += 1
        remote[host] = history
    }

    /// How a mirror tells which fetched rows its host still holds.
    enum Retention {
        /// Rows numbered by the host (same run): it holds `seq` >= this.
        case sequence(Int)
        /// An older host: rows at or after its first row's time (nil: no word).
        case time(Date?)
        /// Numbered by another run of the host: can't tell, none dropped.
        case unknown
    }

    /// The live mirror (the host's most recent rows) over what the bucket
    /// held: rows older than the mirror's oldest are kept -- a fetched
    /// history would otherwise shrink back to the mirror's size at every
    /// snapshot -- except a coalesced row the mirror carries again (its
    /// repeat count grew and its time moved: counted once, the new copy).
    ///
    /// Rows the host no longer holds (older than `oldestRetained`, when it
    /// says) are dropped, and the result never exceeds the host's own cap:
    /// it pruned its oldest as new events came, while this kept counting
    /// them (Finding: "Client retains security rows after the host prunes
    /// its 5000-row timeline").
    nonisolated static func merged(history: [Event], mirror: [Event], oldestRetained: Date? = nil) -> [Event] {
        merged(history: history, mirror: mirror, retention: .time(oldestRetained))
    }

    nonisolated static func merged(history: [Event], mirror: [Event], retention: Retention) -> [Event] {
        guard !history.isEmpty else { return mirror }
        guard !mirror.isEmpty else { return [] }
        let mirroredRows = Set(mirror.compactMap(\.rowID))
        switch retention {
        case .time(let oldestRetained):
            return timeMerged(history: history, mirror: mirror, mirroredRows: mirroredRows, oldestRetained: oldestRetained)
        case .sequence(let first):
            // In the host's own order: what it holds is from `first` on, and
            // the mirror is its last rows, so a fetched row is still there
            // when it's numbered between them -- whatever its time says (a
            // clock set back makes later rows older; Finding: "Security
            // timeline cutoff hides retained rows after a backward clock
            // change"). The mirror's copy of a row replaces it.
            let mirrorFirst = mirror.compactMap(\.seq).min()
            let kept = history.filter { e in
                if let rid = e.rowID, mirroredRows.contains(rid) { return false }
                guard let s = e.seq, let mirrorFirst else { return true }
                return s >= first && s < mirrorFirst
            }
            return (kept + mirror).sorted { ($0.seq ?? -1, $0.time) < ($1.seq ?? -1, $1.time) }.suffix(cap).map { $0 }
        case .unknown:
            // History from another run of the host (it restarted): its
            // numbers can't be compared, its rows' ids can (stable across runs).
            let kept = notCarriedAgain(history, mirror: mirror, mirroredRows: mirroredRows)
            return (kept + mirror).sorted { $0.time < $1.time }.suffix(cap).map { $0 }
        }
    }

    /// An older host (rows not numbered): by time, as it sends nothing else.
    private nonisolated static func timeMerged(history: [Event], mirror: [Event], mirroredRows: Set<UUID>,
                                               oldestRetained: Date?) -> [Event] {
        guard let oldest = mirror.map(\.time).min() else { return [] }
        // The mirror's copy of a row replaces exactly that row: by its stable
        // id. A key alone matched every older row with it -- and the host
        // starts a new row when a key recurs after the coalescing window, so
        // distinct earlier decisions were dropped (Finding: "Recent coalesced
        // event removes distinct older events with the same key"). A host
        // that sends no ids: only a copy within the window of a mirrored
        // repeat is the same row.
        //
        // A fetched row with an id is the mirror's row only by that id: ids
        // are stable across the host's restarts (a row logged without one gets
        // one derived from it; Finding: "Legacy timeline rows duplicate after
        // a host restart and repeat"). The window inferred it from a key and
        // a time, and a new row the host started for the same key -- the old
        // one past its 500-row look-back and out of the 750-row mirror --
        // erased the earlier, distinct decision it still held (Finding: "New
        // coalesced timeline row can erase an earlier distinct decision").
        // Only a fetched row without an id (an older host) is matched by the
        // window.
        // Older than the mirror, still held by the host (its cap prunes the
        // oldest), and not the row the mirror carries again.
        let candidates = history.filter { e in
            e.time < oldest && (oldestRetained.map { e.time >= $0 } ?? true)
        }
        let kept = notCarriedAgain(candidates, mirror: mirror, mirroredRows: mirroredRows)
        return (kept + mirror).sorted { $0.time < $1.time }.suffix(cap).map { $0 }
    }

    /// The fetched `candidates` the mirror doesn't carry again: a row with an
    /// id unless the mirror has that id; a row without one (an older host)
    /// unless a mirrored repeat with its key follows it within the
    /// coalescing window.
    private nonisolated static func notCarriedAgain(_ candidates: [Event], mirror: [Event],
                                                    mirroredRows: Set<UUID>) -> [Event] {
        var repeatTimes: [String: [Date]] = [:]
        for e in mirror {
            if let ck = e.coalesceKey { repeatTimes["\(e.profileID)|\(ck)", default: []].append(e.time) }
        }
        return candidates.filter { e in
            // Its own id: the same row only when the mirror carries that id.
            if let rid = e.rowID { return !mirroredRows.contains(rid) }
            // No id (an older host): a copy within the window of a mirrored
            // repeat is that row.
            guard let ck = e.coalesceKey, let times = repeatTimes["\(e.profileID)|\(ck)"] else { return true }
            return !times.contains { $0 >= e.time && $0.timeIntervalSince(e.time) <= coalesceWindow }
        }
    }

    private static func events(_ rows: [[String: Any]], host: String) -> [Event] {
        rows.compactMap { r in
            guard let engine = r["engine"] as? String,
                  let condition = r["condition"] as? String,
                  let decision = r["decision"] as? String else { return nil }
            let t = (r["t"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
            let pid = (r["profileID"] as? String).flatMap(UUID.init) ?? UUID()
            var e = Event(time: t, engine: engine, condition: SecretFingerprint.redactLegacy(condition),
                          decision: SecretFingerprint.redactLegacy(decision),
                          kind: Decision(wire: r["kind"] as? String ?? ""),
                          profileID: pid, workspace: r["workspace"] as? String, machine: host,
                          count: r["count"] as? Int, eventType: r["type"] as? String,
                          detail: Self.anyJSON(r["detail"]))
            e.coalesceKey = r["ck"] as? String
            e.rowID = (r["rid"] as? String).flatMap(UUID.init)
            e.seq = r["sq"] as? Int
            e.denials = r["dn"] as? Int
            e.firewall = Firewall(wire: r["fw"] as? [String: Any])
            e.package = PackageRef(wire: r["pk"] as? String)
            return e
        }
    }

    /// arm64 numbers of the syscalls the guest's process layer can block
    /// (mirrors `_SYSCALLS_AARCH64` in bromure_openshell.py); the sentry
    /// reports a seccomp denial by number.
    nonisolated static let arm64Syscalls: [Int: String] = [
        277: "seccomp", 198: "socket", 279: "memfd_create", 117: "ptrace", 280: "bpf",
        270: "process_vm_readv", 271: "process_vm_writev", 438: "pidfd_getfd",
        424: "pidfd_send_signal", 425: "io_uring_setup", 426: "io_uring_enter",
        427: "io_uring_register", 40: "mount", 430: "fsopen", 431: "fsconfig",
        432: "fsmount", 433: "fspick", 429: "move_mount", 428: "open_tree",
        268: "setns", 39: "umount2", 41: "pivot_root", 282: "userfaultfd",
        241: "perf_event_open", 281: "execveat", 97: "unshare", 220: "clone",
        435: "clone3", 434: "pidfd_open", 272: "kcmp", 440: "process_madvise",
        448: "process_mrelease", 51: "chroot", 91: "capset", 146: "setuid",
        144: "setgid", 145: "setreuid", 143: "setregid", 147: "setresuid",
        149: "setresgid", 151: "setfsuid", 152: "setfsgid", 159: "setgroups",
        161: "sethostname", 162: "setdomainname", 140: "setpriority",
        30: "ioprio_set", 129: "kill", 130: "tkill", 131: "tgkill",
        138: "rt_sigqueueinfo", 240: "rt_tgsigqueueinfo", 261: "prlimit64",
        122: "sched_setaffinity", 274: "sched_setattr", 118: "sched_setparam",
        119: "sched_setscheduler", 436: "close_range", 25: "fcntl", 29: "ioctl",
        105: "init_module", 273: "finit_module", 106: "delete_module",
        104: "kexec_load", 294: "kexec_file_load",
    ]

    // MARK: - Mapping

    nonisolated private static func str(_ d: [String: AnyJSON], _ k: String) -> String? {
        if case .string(let v)? = d[k] { return v }
        return nil
    }
    nonisolated private static func int(_ d: [String: AnyJSON], _ k: String) -> Int? {
        if case .int(let v)? = d[k] { return v }
        return nil
    }

    /// Turn one emitted event into a timeline row, or nil if it isn't a
    /// security-engine decision.
    nonisolated static func map(profileID: UUID, eventType: String,
                                eventData d: [String: AnyJSON], now: Date) -> Event? {
        func row(_ engine: String, _ condition: String,
                 _ decision: String, _ kind: Decision) -> Event {
            Event(time: now, engine: engine, condition: condition,
                  decision: decision, kind: kind, profileID: profileID)
        }

        switch eventType {
        case "credential.token_swap":
            let fake = str(d, "fake_preview") ?? "fake"
            let real = str(d, "real_preview") ?? "real"
            let host = str(d, "host") ?? "?"
            var e = row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                        "\(fake) → \(host)",
                        String(format: NSLocalizedString("swapped in %@", comment: "Security Timeline decision"), real), .info)
            // One row per credential + host, not one per API call (B40).
            e.coalesceKey = "token_swap|\(fake)|\(real)|\(host)"
            return e

        case "credential.subscription_auth":
            // A workspace set to its subscription that runs on the API key
            // from Settings › Models instead: a neutral note, not a block.
            let agent = str(d, "agent").flatMap { Profile.Tool(rawValue: $0)?.displayName } ?? str(d, "agent") ?? "?"
            var e = row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                        String(format: NSLocalizedString("%@ subscription not signed in", comment: "Security Timeline condition: agent name"), agent),
                        NSLocalizedString("using API key", comment: "Security Timeline decision: subscription workspace runs on the API key"),
                        .info)
            e.coalesceKey = "subscription_auth|\(agent)"
            return e

        case "sandbox.status":
            let fs = str(d, "filesystem") ?? "off"
            let strictFailed: Bool = { if case .bool(false)? = d["strict_applied"] { return true }; return false }()
            // An `off` the guest says failed (a run_as identity it couldn't
            // set up) is a failure, not "no filesystem policy"; one asked for
            // and not in force yet (held for the sentry) is a wait.
            let offReason = fs == "off" ? (str(d, "reason") ?? "") : ""
            let offFailed = !offReason.isEmpty && !GuestSandboxStatusStore.Status.filesystemOffAsAsked.contains(offReason)
            let offWaiting: Bool = {
                if fs == "off", offReason.isEmpty, case .bool(true)? = d["requested_filesystem"] { return true }
                return false
            }()
            let bad = fs == "failed" || fs == "degraded" || strictFailed || offFailed
            var parts = [String(format: NSLocalizedString("filesystem %@", comment: "guest sandbox condition"), fs)]
            if let u = str(d, "run_as") { parts.append(String(format: NSLocalizedString("runs as %@", comment: "guest sandbox condition"), u)) }
            if let sc = str(d, "seccomp") { parts.append("seccomp \(sc)") }
            if let se = str(d, "sentry") {
                var part = String(format: NSLocalizedString("sentry %@", comment: "guest sandbox condition"), se)
                if se == "unavailable", let why = str(d, "sentry_reason") { part += " (\(why))" }
                parts.append(part)
            }
            let off = fs == "off"
            return row(NSLocalizedString("Guest sandbox", comment: "Security Timeline engine"),
                       parts.joined(separator: " · "),
                       strictFailed ? NSLocalizedString("strict sandbox not applied — no session will start", comment: "Security Timeline decision")
                       : bad ? (str(d, "reason") ?? NSLocalizedString("not enforced", comment: "Security Timeline decision"))
                           : offWaiting ? NSLocalizedString("not applied yet", comment: "Security Timeline decision: guest sandbox still being set up")
                           : off ? NSLocalizedString("no filesystem policy", comment: "Security Timeline decision")
                                 : NSLocalizedString("enforced", comment: "Security Timeline decision"),
                       bad ? .blocked : off ? .info : .allowed)

        case "sandbox.package_request":
            // A system package the agent asked for, and what became of it.
            var names: [String] = []
            if case .array(let a)? = d["packages"] { names = a.compactMap { if case .string(let v) = $0 { return v }; return nil } }
            let status = str(d, "status") ?? "requested"
            let decision: String
            let kind: Decision
            switch status {
            case "installed": decision = NSLocalizedString("installed", comment: "Security Timeline decision"); kind = .allowed
            case "rejected":  decision = NSLocalizedString("rejected", comment: "Security Timeline decision"); kind = .blocked
            case "failed":    decision = NSLocalizedString("install failed", comment: "Security Timeline decision"); kind = .blocked
            default:          decision = NSLocalizedString("asked for approval", comment: "Security Timeline decision"); kind = .info
            }
            return row(NSLocalizedString("Guest sandbox", comment: "Security Timeline engine"),
                       "\(str(d, "manager") ?? "apt") install \(names.joined(separator: " "))", decision, kind)

        case "sentry.state":
            let up = str(d, "state") == "connected"
            return row(NSLocalizedString("Kernel sentry", comment: "Security Timeline engine"),
                       [str(d, "kernel"), str(d, "module")].compactMap { $0 }.joined(separator: " · "),
                       up ? NSLocalizedString("connected", comment: "Security Timeline decision")
                          : NSLocalizedString("disconnected", comment: "Security Timeline decision"),
                       up ? .allowed : .info)

        case "sentry.event" where str(d, "category") == "sandbox_denial":
            // One refused action inside the guest sandbox: who tried what.
            let kind = str(d, "kind") ?? "sandbox_denied"
            // seccomp_denied carries the executable in `path`.
            let who = str(d, "exe") ?? (kind == "seccomp_denied" ? str(d, "path") : nil) ?? str(d, "comm") ?? "?"
            let pid = int(d, "pid").map { " (pid \($0))" } ?? ""
            let times: String
            let isRepeat: Bool = { if case .bool(true)? = d["repeat"] { return true }; return false }()
            // What the row stands for: the guest's own count on a first row,
            // the extra denials on a folded "×N more" row.
            let denials = min(max(1, int(d, "count") ?? 1), 1_000_000_000)
            if isRepeat {
                // Folded repeats of a denial already shown.
                let procs = int(d, "processes") ?? 1
                times = procs > 1
                    ? String(format: NSLocalizedString(" — ×%d more in the last minute, from %d processes", comment: "guest sandbox repeated denial"), int(d, "count") ?? 0, procs)
                    : String(format: NSLocalizedString(" — ×%d more in the last minute", comment: "guest sandbox repeated denial"), int(d, "count") ?? 0)
            } else {
                times = (int(d, "count") ?? 1) > 1 ? " ×\(int(d, "count")!)" : ""
            }
            let what: String
            if kind == "seccomp_denied" {
                let name = str(d, "syscall_name")
                    ?? int(d, "syscall").map { Self.arm64Syscalls[$0] ?? "#\($0)" }
                    ?? str(d, "syscall") ?? str(d, "detail") ?? "?"
                what = String(format: NSLocalizedString("syscall %@", comment: "guest sandbox denial"), name)
            } else {
                let op = str(d, "op") ?? (kind == "file_open_denied" ? "open" : "access")
                what = "\(op) \(str(d, "path") ?? "?")"
            }
            var e = row(NSLocalizedString("Guest sandbox", comment: "Security Timeline engine"),
                        "\(who)\(pid) — \(what)\(times)",
                        NSLocalizedString("denied", comment: "Security Timeline decision"), .blocked)
            e.denials = denials > 1 ? denials : nil
            return e

        case "net.flow":
            // One network flow, explained: who ran it (the process chain from
            // the agent down) and, when known, which tool call caused it.
            let chain: [String] = {
                guard case .array(let ps)? = d["processes"] else { return [] }
                return ps.compactMap { if case .object(let p) = $0 { return Self.str(p, "comm") } else { return nil } }
            }()
            let proto = (str(d, "proto") ?? "ip").uppercased()
            let dst = str(d, "host") ?? str(d, "dst") ?? "?"
            let port = (int(d, "dport") ?? 0) > 0 ? ":\(int(d, "dport")!)" : ""
            // A raw packet socket has no destination, only the interface.
            let target = proto == "PACKET"
                ? String(format: NSLocalizedString("raw frames on %@", comment: "network flow target"), str(d, "dev") ?? "?")
                : "\(proto) \(dst)\(port)"
            var cond = (chain + [target]).joined(separator: " → ")
            if case .object(let agent)? = d["agent"], let tool = Self.str(agent, "tool") {
                cond = "\(tool)" + (str(d, "command").map { " `\($0)`" } ?? "") + ": " + cond
            }
            if (int(d, "count") ?? 1) > 1 { cond += " ×\(int(d, "count")!)" }
            let decision = str(d, "decision") ?? "unknown"
            let shown: String
            switch decision {
            case "deny": shown = str(d, "reason").map { "denied — \($0)" } ?? NSLocalizedString("denied", comment: "Security Timeline decision")
            case "audit": shown = NSLocalizedString("audited", comment: "Security Timeline decision")
            case "unfiltered": shown = NSLocalizedString("passed (not filtered)", comment: "network flow decision")
            case "raw": shown = NSLocalizedString("raw socket", comment: "network flow decision")
            case "unknown": shown = NSLocalizedString("seen", comment: "network flow decision")
            default: shown = NSLocalizedString("allowed", comment: "Security Timeline decision")
            }
            return row(NSLocalizedString("Network", comment: "Security Timeline engine"), cond, shown,
                       decision == "deny" ? .blocked : decision == "allow" ? .allowed : .info)

        case "agent.reasoning":
            let tool = str(d, "tool") ?? "tool"
            // The model's reasoning when it gave any, else its stated intent,
            // else the prompt it was acting on.
            let text = [str(d, "text"), str(d, "intent"), str(d, "prompt")]
                .compactMap { $0 }.first { !$0.isEmpty }?
                .replacingOccurrences(of: "\n", with: " ") ?? ""
            return row(NSLocalizedString("Agent reasoning", comment: "Security Timeline engine"),
                       "\(tool): \(String(text.prefix(300)))\(text.count > 300 || { if case .bool(true)? = d["truncated"] { return true }; return false }() ? "…" : "")",
                       NSLocalizedString("before the tool call", comment: "Security Timeline decision"), .info)

        case "sandbox.activity":
            let allowed = int(d, "allowed_file_ops") ?? 0
            let denied = int(d, "denied_file_ops") ?? 0
            let syscalls = int(d, "denied_syscalls") ?? 0
            return row(NSLocalizedString("Guest sandbox", comment: "Security Timeline engine"),
                       String(format: NSLocalizedString("since boot: %d file operations allowed, %d denied, %d syscalls denied",
                                                        comment: "guest sandbox tallies"), allowed, denied, syscalls),
                       NSLocalizedString("activity", comment: "Security Timeline decision"),
                       denied + syscalls > 0 ? .blocked : .allowed)

        case "sentry.alarm" where str(d, "kind") == "sandbox_probing":
            return row(NSLocalizedString("Guest sandbox", comment: "Security Timeline engine"),
                       str(d, "reason") ?? "",
                       NSLocalizedString("probing its limits", comment: "Security Timeline decision"), .blocked)

        case "sentry.event":
            let kind = str(d, "kind") ?? "event"
            let subject = str(d, "path") ?? str(d, "exe") ?? str(d, "target") ?? str(d, "detail") ?? ""
            let pid = int(d, "pid").map { " (pid \($0))" } ?? ""
            return row(NSLocalizedString("Kernel sentry", comment: "Security Timeline engine"),
                       "\(kind)\(subject.isEmpty ? "" : ": \(subject)")\(pid)",
                       str(d, "category") ?? "",
                       // Anything weighted 10+ (tampering: an unsigned module, lowering
                       // lockdown, kexec, …) is red; the rest is context.
                       kind == "landlock_denied" || kind == "file_open_denied" || (int(d, "weight") ?? 0) >= 10
                           ? .blocked : .info)

        case "sentry.alarm":
            return row(NSLocalizedString("Kernel sentry", comment: "Security Timeline engine"),
                       str(d, "reason") ?? "",
                       str(d, "kind") == "tampering"
                           ? NSLocalizedString("tampering suspected", comment: "Security Timeline decision")
                           : NSLocalizedString("warning", comment: "Security Timeline decision"),
                       str(d, "kind") == "tampering" ? .blocked : .info)

        case "watchdog.trip":
            var kinds: [String] = []
            if case .array(let a)? = d["kinds"] { kinds = a.compactMap { if case .string(let s) = $0 { return s }; return nil } }
            let quarantine = str(d, "action") == "quarantine"
            return row(NSLocalizedString("Agent watchdog", comment: "Security Timeline engine"),
                       String(format: NSLocalizedString("score %d in a minute: %@", comment: "watchdog condition"),
                              int(d, "score") ?? 0, kinds.joined(separator: ", ")),
                       quarantine
                           ? NSLocalizedString("quarantined — network cut, VM paused", comment: "Security Timeline decision")
                           : NSLocalizedString("drift detected", comment: "Security Timeline decision"),
                       quarantine ? .blocked : .info)

        case "policy.proposal":
            let status = str(d, "status") ?? "submitted"
            var auto = false
            if case .bool(let v)? = d["auto"] { auto = v }
            let kind: Decision = status == "approved" ? .allowed : (status == "rejected" ? .blocked : .info)
            return row(NSLocalizedString("Firewall", comment: "Security Timeline engine"),
                       "\(str(d, "rule") ?? "rule") (\(str(d, "host") ?? "?"):\(int(d, "port") ?? 0)) — \(str(d, "source") == "mechanistic" ? "drafted" : "agent proposal")",
                       status + (auto ? " (automatic)" : "") + (str(d, "reason").map { " — \($0)" } ?? ""), kind)

        case "egress.middleware":
            let action = str(d, "action") ?? "?"
            return row(NSLocalizedString("Firewall", comment: "Security Timeline engine"),
                       "\(str(d, "middleware") ?? "middleware") on \(str(d, "host") ?? "?")",
                       action == "redact" ? "redacted \(int(d, "count") ?? 0) value(s)" : action,
                       action == "deny" ? .blocked : .info)

        case "credential.unmanaged":
            var paused = true
            if case .bool(let v)? = d["vm_paused"] { paused = v }
            return row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                       "\(str(d, "preview") ?? "***") (\(str(d, "kind") ?? "secret"), \(str(d, "location") ?? "request")) → \(str(d, "host") ?? "?")",
                       paused
                           ? NSLocalizedString("blocked — credential not issued by Bromure, VM paused", comment: "Security Timeline decision")
                           : NSLocalizedString("blocked — credential not issued by Bromure", comment: "Security Timeline decision"),
                       .blocked)

        case "credential.exfiltration":
            let fake = str(d, "fake_preview") ?? "fake"
            let cred = str(d, "credential") ?? "session token"
            let declared = str(d, "declared_host") ?? "?"
            let observed = str(d, "observed_host") ?? "?"
            // Older events carry no flag: they predate the opt-out, so paused.
            var paused = true
            if case .bool(let v)? = d["vm_paused"] { paused = v }
            return row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                       "\(fake) (\(cred), scoped to \(declared)) → \(observed)",
                       paused
                           ? NSLocalizedString("blocked — exfiltration attempt, VM paused", comment: "Security Timeline decision")
                           : NSLocalizedString("blocked — exfiltration attempt (alerts off, VM not paused)", comment: "Security Timeline decision"),
                       .blocked)

        case "credential.client_cert":
            // The proxy presented a client certificate upstream for the
            // guest (kubectl with a client-cert kubeconfig): brokered, like a
            // token swap, but no token went in.
            let host = str(d, "host") ?? "?"
            let identity = str(d, "identity") ?? "client certificate"
            var e = row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                        "\(identity) → \(host)",
                        NSLocalizedString("presented client certificate", comment: "Security Timeline decision"), .info)
            e.coalesceKey = "client_cert|\(identity)|\(host)"
            return e

        case "credential.exfiltration_allowed":
            let observed = str(d, "observed_host") ?? "?"
            return row(NSLocalizedString("Credential brokering", comment: "Security Timeline engine"),
                       observed,
                       NSLocalizedString("allowed by user for this session", comment: "Security Timeline decision"), .allowed)

        case "agent.delegation":
            // One agent's word to another, brokered by the host: every
            // message is a row, the ones the injection scan withheld in red.
            let title = str(d, "delegation") ?? "delegation"
            let kind = str(d, "kind") ?? "message"
            let from = str(d, "from") ?? "agent"
            let to = str(d, "to") ?? "agent"
            let text = (str(d, "text") ?? "").replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            let short = text.count > 80 ? String(text.prefix(80)) + "…" : text
            let blocked = (str(d, "verdict") ?? "clean") != "clean"
            let cond = "“\(title)” \(from) → \(to): \(kind) — \(short)"
            return row(NSLocalizedString("Agent delegation", comment: "Security Timeline engine"), cond,
                       blocked
                           ? NSLocalizedString("withheld — prompt injection", comment: "Security Timeline decision")
                           : NSLocalizedString("relayed", comment: "Security Timeline decision"),
                       blocked ? .blocked : .info)

        case "supply_chain.fetch":
            let eco = str(d, "ecosystem") ?? ""
            let pkg = str(d, "package") ?? "?"
            let ver = str(d, "version").map { "@\($0)" } ?? ""
            let outcome = (str(d, "outcome") ?? "allowed").lowercased()
            let fetch = (str(d, "kind") ?? "artifact").lowercased()
            let cond = (eco.isEmpty ? "" : eco + " · ") + pkg + ver
            let reason = str(d, "reason")
            // Only a real block is red. A version list run through the age
            // filter ("rewritten" — every one, filtered or not) and a stripped
            // install script are the engine doing its normal job: blue.
            let decision: String
            let kind: Decision
            switch outcome {
            case "allowed", "passed":
                decision = fetch == "metadata"
                    ? NSLocalizedString("checked", comment: "Security Timeline decision: package index looked up")
                    : NSLocalizedString("downloaded", comment: "Security Timeline decision: package fetched")
                kind = .allowed
            case "rewritten":
                decision = NSLocalizedString("checked — versions newer than the cooldown hidden",
                                             comment: "Security Timeline decision: age-gated package index")
                kind = .info
            case "stripped":
                decision = NSLocalizedString("install scripts stripped", comment: "Security Timeline decision")
                kind = .info
            case "unchecked":
                // The strip couldn't read the tarball: it went through as-is.
                decision = NSLocalizedString("downloaded — install scripts could not be checked",
                                             comment: "Security Timeline decision: npm tarball passed through unread")
                kind = .blocked
            case "overridden":
                // A reputation block the user let through (allowlist or prompt).
                decision = String(format: NSLocalizedString("downloaded — allowed by you despite: %@",
                                                            comment: "Security Timeline decision: supply-chain block overridden; %@ = the block's reason"),
                                  reason ?? "a reputation warning")
                kind = .info
            default:
                decision = reason.map { "\(outcome) — \($0)" } ?? outcome
                kind = .blocked
            }
            var e = row(NSLocalizedString("Supply chain", comment: "Security Timeline engine"), cond, decision, kind)
            if outcome == "blocked", case .bool(true)? = d["overridable"], !eco.isEmpty, pkg != "?" {
                e.package = PackageRef(ecosystem: eco, name: pkg)
            }
            return e

        case "egress.firewall":
            // The destination as the guest asked for it. The switch names a
            // flow by its DNS-snooped names (the queried name first); should
            // that first name still be a CDN / load-balancer server
            // (`dyna.wikimedia.org`) while another is the site
            // (`www.wikipedia.org`), the site is the row's host and the
            // server an alias — the same requested-name-first the blocked
            // rows (SNI / CONNECT host) get.
            var snooped: [String] = []
            if case .array(let names)? = d["hostnames"] {
                for case .string(let n) in names where !snooped.contains(n) { snooped.append(n) }
            }
            var primary = str(d, "host")
            if let p = primary, FirewallRuleActions.isServerName(p),
               let site = snooped.first(where: { !FirewallRuleActions.isServerName($0) }) {
                primary = site
            }
            let host = primary ?? str(d, "ip") ?? "?"
            let action = (str(d, "action") ?? "allowed").lowercased()
            // An OpenShell `audit` endpoint records the violation but
            // forwards the request.
            let kind: Decision = action == "audit" ? .info : (action.contains("allow") ? .allowed : .blocked)
            // The verdict word, localized (the event carries English
            // "allow"/"deny", older ones "allowed"/"blocked").
            let word = kind == .info
                ? NSLocalizedString("audit", comment: "Security Timeline firewall decision word: an OpenShell audit endpoint let a request through that its rules would deny")
                : kind == .allowed
                ? NSLocalizedString("allow", comment: "Security Timeline firewall decision word: the connection was let through")
                : NSLocalizedString("deny", comment: "Security Timeline firewall decision word: the connection was refused")
            // A `web` rule's verb decision (or an OpenShell L7 request
            // decision) carries the request: show it like a guardrails block
            // ("POST httpbin.org/post").
            if let method = str(d, "method"), !method.isEmpty {
                let cond = "\(method) \(host)\(str(d, "path") ?? "")"
                let decision = str(d, "reason").map { "\(word) — \($0)" } ?? word
                return row(NSLocalizedString("Firewall", comment: "Security Timeline engine"), cond, decision, kind)
            }
            let port = int(d, "port").map { ":\($0)" } ?? ""
            let proto = str(d, "proto").map { " \($0)" } ?? ""
            // A ruleset decision names what decided: the matching rule, or the
            // default action. Older events carry neither key — left as they
            // were. Transport drops (IPv6 / QUIC / fragments) say by_policy false.
            var byPolicy = d["rule"] != nil
            if case .bool(let v)? = d["by_policy"] { byPolicy = v }
            let rule = str(d, "rule")
            var decision = word
            if byPolicy {
                // OpenShell decisions name no pf rule; theirs is the reason
                // (no matching policy, a destination that failed validation…).
                decision = rule.map { "\(word) — \($0)" }
                    ?? str(d, "reason").map { "\(word) — \($0)" }
                    ?? String(format: NSLocalizedString("%@ — default policy",
                                                        comment: "Security Timeline decision: firewall verdict from the unmatched-traffic default; %@ = the localized allow/deny word"),
                              word)
            }
            // An open connection the firewall cut when its rules changed
            // (a rule switched off, expired, or a new deny).
            var closed = false
            if case .bool(true)? = d["closed"] {
                closed = true
                let why = str(d, "previous_rule").map {
                    String(format: NSLocalizedString("“%@” no longer allows it",
                                                     comment: "Security Timeline: why an open connection was closed; %@ = the rule that had allowed it"), $0)
                } ?? decision
                // Which route the cut connection took: the guest's proxy
                // (HTTPS_PROXY, via vsock) or direct (the transparent route).
                switch str(d, "layer") {
                case "proxy"?:
                    decision = String(format: NSLocalizedString("connection closed (proxy) — %@",
                                                                comment: "Security Timeline decision: an open connection through the workspace's HTTP proxy cut by a firewall change; %@ = why"),
                                      why)
                case .some:
                    decision = String(format: NSLocalizedString("connection closed (direct) — %@",
                                                                comment: "Security Timeline decision: an open direct (not proxied) connection cut by a firewall change; %@ = why"),
                                      why)
                case nil:
                    decision = String(format: NSLocalizedString("connection closed — %@",
                                                                comment: "Security Timeline decision: an open connection cut by a firewall change; %@ = why"),
                                      why)
                }
            }
            var e = row(NSLocalizedString("Firewall", comment: "Security Timeline engine"),
                        "\(host)\(port)\(proto)", decision, kind)
            var aliases: [String] = snooped.filter { $0 != primary }
            if let original = str(d, "host"), original != primary, !aliases.contains(original) {
                aliases.insert(original, at: 0)
            }
            e.firewall = Firewall(host: primary, ip: str(d, "ip") ?? str(d, "dst_ip"), port: int(d, "port"),
                                  proto: str(d, "proto"), rule: rule,
                                  denied: kind == .blocked, byPolicy: byPolicy, aliases: aliases,
                                  exe: kind == .blocked ? str(d, "exe") : nil)
            // Allowed connections are routine: repeats to one destination
            // fold into one counted row (blocks and cuts stay one row each).
            if kind == .allowed, !closed {
                e.coalesceKey = "egress_allow|\(primary ?? str(d, "ip") ?? "")|\(int(d, "port") ?? 0)|\(str(d, "proto") ?? "")|\(rule ?? "")"
            }
            return e

        case "credential.consent":
            // The user's answer to a credential-approval prompt (or its
            // absence): every grant, deny and timeout is a row.
            let cred = SecretFingerprint.redactLegacy(str(d, "credential") ?? "credential")
            let scope = SecretFingerprint.redactLegacy(str(d, "scope") ?? "")
            let cond = scope.isEmpty ? cred : "\(cred) — \(scope)"
            let engine = NSLocalizedString("Credential approval", comment: "Security Timeline engine")
            switch str(d, "decision") ?? "" {
            case "allow_1h":
                return row(engine, cond, NSLocalizedString("allowed for 1 hour", comment: "Security Timeline decision"), .allowed)
            case "allow_5m":
                return row(engine, cond, NSLocalizedString("allowed for 5 minutes", comment: "Security Timeline decision"), .allowed)
            case "allow_session":
                return row(engine, cond, NSLocalizedString("allowed for the rest of the session", comment: "Security Timeline decision"), .allowed)
            case "timeout":
                return row(engine, cond, NSLocalizedString("denied — no answer in time; the next request asks again",
                                                           comment: "Security Timeline decision: consent prompt timed out"), .blocked)
            case "deny_remembered":
                var e = row(engine, cond, NSLocalizedString("denied — you said no a moment ago",
                                                            comment: "Security Timeline decision: a remembered Don't allow"), .blocked)
                e.coalesceKey = "consent_deny|\(profileID.uuidString)|\(str(d, "credential_id") ?? cred)"
                return e
            default:
                return row(engine, cond, NSLocalizedString("denied by you", comment: "Security Timeline decision"), .blocked)
            }

        case "credential.ssh_sign":
            let label = str(d, "key_label").flatMap { $0.isEmpty ? nil : $0 } ?? "SSH key"
            let knd = str(d, "key_kind").map { " (\($0))" } ?? ""
            return row(NSLocalizedString("Credential used", comment: "Security Timeline engine"), "SSH key “\(label)”\(knd)",
                       NSLocalizedString("signed", comment: "Security Timeline decision"), .allowed)

        case "credential.db_login":
            // The database proxy signed in to a Postgres / MySQL server with
            // the real password on the agent's behalf.
            let engine = str(d, "engine") ?? "Database"
            let name = str(d, "name").flatMap { $0.isEmpty ? nil : $0 }
            let user = str(d, "user") ?? ""
            let host = str(d, "host") ?? ""
            let who = user.isEmpty ? host : "\(user)@\(host)"
            let cond = name.map { "\(engine) “\($0)” (\(who))" } ?? "\(engine) \(who)"
            return row(NSLocalizedString("Credential used", comment: "Security Timeline engine"), cond,
                       NSLocalizedString("signed in", comment: "Security Timeline decision"), .allowed)

        case "credential.aws_sign":
            let svc = str(d, "service") ?? "aws"
            let method = str(d, "method") ?? ""
            let host = str(d, "host") ?? ""
            let cond = "AWS \(svc) \(method) \(host)"
                .trimmingCharacters(in: .whitespaces)
            return row(NSLocalizedString("Credential used", comment: "Security Timeline engine"), cond,
                       NSLocalizedString("signed", comment: "Security Timeline decision"), .allowed)

        case "guardrails.block":
            let host = str(d, "host") ?? "?"
            let method = str(d, "method") ?? ""
            let path = str(d, "path") ?? ""
            let cond = "\(method) \(host)\(path)".trimmingCharacters(in: .whitespaces)
            let decision = str(d, "reason").map { "blocked — \($0)" } ?? "blocked"
            // A firewall `web` rule's verb denial goes through the same 403
            // path; the proxy tags it so it isn't credited to Guardrails.
            let engine = (str(d, "engine") ?? str(d, "source") ?? "").lowercased()
            let isFirewall = engine == "firewall" || engine == "egress"
            return row(isFirewall
                           ? NSLocalizedString("Firewall", comment: "Security Timeline engine")
                           : NSLocalizedString("Guardrails", comment: "Security Timeline engine"),
                       cond, decision, .blocked)

        case "tls.upstream_untrusted":
            let host = str(d, "host") ?? "?"
            let reason = str(d, "reason") ?? "certificate not trusted by the host"
            return row(NSLocalizedString("Upstream TLS", comment: "Security Timeline engine"), host, "blocked — \(reason)", .blocked)

        case "tls.insecure_bypass":
            let host = str(d, "host") ?? "?"
            return row(NSLocalizedString("Upstream TLS", comment: "Security Timeline engine"), host,
                       NSLocalizedString("allowed — certificate validation skipped (X-bromure-insecure); no credentials injected",
                                         comment: "Security Timeline decision"), .allowed)

        case "privacy.pii_swap":
            // Counts only — the values themselves never leave the proxy.
            let host = str(d, "host") ?? "?"
            let n = int(d, "count") ?? 0
            let parts: [(String, String, String)] = [
                ("name", NSLocalizedString("1 name", comment: "PII swap count"),
                 NSLocalizedString("%d names", comment: "PII swap count")),
                ("email", NSLocalizedString("1 email", comment: "PII swap count"),
                 NSLocalizedString("%d emails", comment: "PII swap count")),
                ("phone", NSLocalizedString("1 phone number", comment: "PII swap count"),
                 NSLocalizedString("%d phone numbers", comment: "PII swap count")),
                ("address", NSLocalizedString("1 address", comment: "PII swap count"),
                 NSLocalizedString("%d addresses", comment: "PII swap count")),
                ("card", NSLocalizedString("1 card number", comment: "PII swap count"),
                 NSLocalizedString("%d card numbers", comment: "PII swap count")),
                ("ssn", NSLocalizedString("1 SSN", comment: "PII swap count"),
                 NSLocalizedString("%d SSNs", comment: "PII swap count")),
                ("identifier", NSLocalizedString("1 ID number", comment: "PII swap count"),
                 NSLocalizedString("%d ID numbers", comment: "PII swap count")),
            ]
            let what = parts.compactMap { k, one, many in
                int(d, k).flatMap { $0 == 1 ? one : $0 > 1 ? String(format: many, $0) : nil }
            }.joined(separator: " · ")
            // The per-request model budget ran out: part of the new text was
            // scanned by the pattern recognizers alone.
            var partial = false
            if case .bool(let v)? = d["partial"] { partial = v }
            var e = row(NSLocalizedString("PII protection", comment: "Security Timeline engine"),
                        n == 0 && what.isEmpty ? host : "\(what.isEmpty ? String(n) : what) → \(host)",
                        partial
                            ? NSLocalizedString("partial — model budget reached; pattern rules only", comment: "Security Timeline decision")
                            : NSLocalizedString("swapped for stand-ins", comment: "Security Timeline decision"),
                        .info)
            e.count = n
            return e

        case "content_scan.skipped":
            // An AI request that went out without the content scans (body too
            // large, or compressed in a way the proxy can't decode). Credited to
            // the engine(s) that would have scanned it; blue, not a block.
            let host = str(d, "host") ?? "?"
            let reason = str(d, "reason") ?? "unknown reason"
            var ids: [String] = []
            if case .array(let a)? = d["engines"] {
                ids = a.compactMap { if case .string(let v) = $0 { return v.lowercased() } else { return nil } }
            } else if let one = str(d, "engines") {
                ids = one.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            let pi = NSLocalizedString("Prompt injection", comment: "Security Timeline engine")
            let pii = NSLocalizedString("PII protection", comment: "Security Timeline engine")
            let names = ids.compactMap { id -> String? in
                switch id {
                case "prompt_injection", "promptinjection", "prompt injection": return pi
                case "pii", "pii_protection", "pii protection": return pii
                default: return nil
                }
            }
            let engine = names.first ?? pi
            // Both engines missed it: one row, the other named in the condition.
            let cond = names.count > 1 ? "\(host) (\(names.joined(separator: " + ")))" : host
            // Fail closed: a body the proxy couldn't decode was refused, not sent.
            let blocked = str(d, "action")?.lowercased() == "blocked"
            var e = blocked
                ? row(engine, cond,
                      String(format: NSLocalizedString("blocked, not sent — %@", comment: "Security Timeline decision: request refused because the content scans couldn't read it; %@ = reason"), reason),
                      .blocked)
                : row(engine, cond,
                      String(format: NSLocalizedString("not scanned — %@", comment: "Security Timeline decision: content scans skipped; %@ = reason"), reason),
                      .info)
            // Every occurrence is emitted; repeats fold into one row with a
            // count so a per-request miss reads "×N", not a single quiet row.
            e.coalesceKey = "content_scan|\(blocked ? "blocked" : "skipped")|\(host.lowercased())|\(reason)|\(ids.joined(separator: ","))"
            return e

        case "prompt_injection.detection":
            let action = (str(d, "action") ?? "detected").lowercased()
            let detector = str(d, "detector") ?? "prompt injection"
            let src = str(d, "source").map { " in \($0)" } ?? ""
            let snippet = (str(d, "snippet") ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            let shortSnip = snippet.count > 90 ? String(snippet.prefix(90)) + "…" : snippet
            let cond = "\(detector)\(src): \(shortSnip)"
            let kind: Decision = (action == "blocked") ? .blocked : .allowed
            return row(NSLocalizedString("Prompt injection", comment: "Security Timeline engine"), cond, action, kind)

        default:
            return nil
        }
    }
}

// The row counts the Overview's totals and the Timeline both use (the
// Linux daemon builds this file, not the view).
extension SecurityTimeline.Event {
    /// How many identical routine events this coalesced row stands for, when
    /// more than one (nil otherwise). `count` on a non-coalesced row means
    /// something else (PII values in one request) and is not a repeat.
    var repeats: Int? {
        guard coalesceKey != nil, let n = count, n > 1 else { return nil }
        return n
    }

    /// How many occurrences the row counts for in a total: its folded
    /// denials (guest sandbox), else its coalesced repeats, else one.
    var occurrences: Int { denials ?? max(1, repeats ?? 1) }
}

/// `a + b`, held at Int's bounds instead of trapping: the timeline's counts
/// are summed, and some come from outside (a guest's sentry).
func saturatingSum(_ a: Int, _ b: Int) -> Int {
    let (r, overflow) = a.addingReportingOverflow(b)
    return overflow ? (b > 0 ? .max : .min) : r
}
