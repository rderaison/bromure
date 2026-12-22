import Foundation
import NIOConcurrencyHelpers

extension Daemon {
    /// /state as one recent build serves every caller (macOS:
    /// stampedStateSnapshot's cache): a build under 0.4 s old is reused
    /// while the mutation generation holds, and callers arriving during a
    /// build share it instead of each running their own. The generation is
    /// read before building: a mutation landing during the build marks it
    /// stale (conservative), never a stale build fresh. The TTL is under the
    /// feed's 0.5 s wake, so a lone subscriber still sees each change.
    // @port ACAutomationServer.stampedStateSnapshot() h=08d4b45d5578dc13 @7bba07fcc
    func cachedStateBody() async -> JSONValue {
        let generation = StateGeneration.current
        if let c = stateCache, c.generation == generation, ContinuousClock.now - c.at < .milliseconds(400) {
            return c.body
        }
        if let b = stateBuilding, b.generation == generation { return await b.task.value }
        let task = Task { await self.stateBody() }
        stateBuilding = (task, generation)
        let body = await task.value
        if stateBuilding?.task == task { stateBuilding = nil }
        if (stateCache?.generation ?? .min) <= generation { stateCache = (body, .now, generation) }
        return body
    }
}

/// /state/subscribe's one producer, however many subscribe (macOS:
/// ACAutomationServer's push feed): while anyone is subscribed it builds
/// the state every 0.5 s and compares each section with the last build's;
/// a change is one delta frame of the sections that changed, numbered.
/// Subscribers only send: a whole frame to start from (built once per
/// change, shared), the deltas past what they sent, or a whole frame when
/// they fell behind what's kept (or don't take deltas).
// @port-skip linux-only: the push feed's state across async subscribers (macOS: an NSCondition and a thread)
final class StateFeed: @unchecked Sendable {
    static let deltasKept = 16

    private struct State {
        var seq = 0
        var subscribers = 0
        var compactSubscribers = 0
        var running = false
        /// The latest build, the change it's at, and its whole frame once built.
        var snapshot: JSONValue?
        var snapshotSeq = 0
        var whole: (seq: Int, frame: Data, at: ContinuousClock.Instant)?
        /// The same for Sync 2 clients (`syncBody`).
        var compactWhole: (seq: Int, frame: Data, at: ContinuousClock.Instant)?
        /// Each section's comparable bytes in the latest build.
        var sections: [String: Data] = [:]
        /// The last deltas, by the change they make.
        var deltas: [(seq: Int, frame: Data?, compact: Data?)] = []
    }
    private let state = NIOLockedValueBox(State())

    /// One more subscriber; the first starts the producer, which builds
    /// with `build` (nil: the daemon is gone, and it stops).
    // @port ACAutomationServer.feedSubscribe() h=97d02b6599f5601b @61818379
    func subscribe(compact: Bool = false, build: @escaping @Sendable () async -> JSONValue?) {
        let start = state.withLockedValue { s -> Bool in
            s.subscribers += 1
            if compact { s.compactSubscribers += 1 }
            defer { s.running = true }
            return !s.running
        }
        if start { Task { await self.produce(build) } }
    }

    // @port ACAutomationServer.feedUnsubscribe() h=0c3fb88f71eb4b87 @61818379
    func unsubscribe(compact: Bool = false) {
        state.withLockedValue { s in
            s.subscribers -= 1
            if compact { s.compactSubscribers -= 1 }
        }
    }

    // @port ACAutomationServer.feedLoop() h=003e1c58b4116ab2 @61818379
    private func produce(_ build: @Sendable () async -> JSONValue?, pause: Duration = .milliseconds(500)) async {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        while true {
            let previous: [String: Data]? = state.withLockedValue { s in
                guard s.subscribers > 0 else {
                    s = State(seq: s.seq, subscribers: s.subscribers)   // the numbering goes on; the rest goes
                    return nil
                }
                return s.sections
            }
            guard let previous else { return }
            let generation = StateGeneration.current
            guard let snapshot = await build() else {
                state.withLockedValue { s in s = State(seq: s.seq, subscribers: s.subscribers, compactSubscribers: s.compactSubscribers) }
                return
            }
            let sections = Daemon.comparableSections(snapshot, enc)
            let (set, unset) = Daemon.changedSections(from: previous, to: sections)
            let (first, onlyCompact, compactAny) = state.withLockedValue {
                ($0.snapshotSeq == 0, $0.compactSubscribers == $0.subscribers, $0.compactSubscribers > 0)
            }
            let changed = !set.isEmpty || !unset.isEmpty || first
            var compact: Data?
            if changed, let old = state.withLockedValue({ $0.compactSubscribers > 0 ? $0.snapshot : nil }),
               case .object(let a) = Self.syncBody(old), case .object(let b) = Self.syncBody(snapshot) {
                // Bridge only changed sections. Histories can be large.
                let keys = Set(set + ["generation", "epoch"])
                if let patch = StatePatch.encode(
                    previous: a.filter { keys.contains($0.key) }.mapValues(\.foundationObject),
                    current: b.filter { keys.contains($0.key) }.mapValues(\.foundationObject),
                    set: set.filter { b[$0] != nil }, unset: unset) {
                    compact = Daemon.frame(patch, delta: true)
                }
            }
            var delta: Data?
            if changed, !onlyCompact { delta = Daemon.deltaFrame(snapshot: snapshot, set: set, unset: unset, enc) }
            if changed, compactAny, (compact?.count ?? .max) > 256, case .object(let b) = Self.syncBody(snapshot) {
                if let sections = Daemon.deltaFrame(snapshot: .object(b), set: set.filter { b[$0] != nil }, unset: unset, enc),
                   (compact?.count ?? .max) >= sections.count { compact = sections }
            }
            state.withLockedValue { s in
                s.snapshot = snapshot
                s.sections = sections
                guard !set.isEmpty || !unset.isEmpty || s.snapshotSeq == 0 else { return }
                s.seq += 1
                s.snapshotSeq = s.seq
                s.whole = nil
                s.compactWhole = nil
                if delta != nil || compact != nil {
                    s.deltas.append((s.seq, delta, compact))
                    if s.deltas.count > Self.deltasKept { s.deltas.removeFirst(s.deltas.count - Self.deltasKept) }
                } else {
                    s.deltas = []                  // a gap: whoever is behind gets a whole frame
                }
            }
            // Wake promptly after a mutation without rebuilding idle state.
            let deadline = ContinuousClock.now + pause
            repeat {
                try? await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline && generation == StateGeneration.current && !Task.isCancelled
        }
    }

    /// Waits up to `timeout` for a change past `seq`; the change it's at now.
    // @port ACAutomationServer.waitForFeed(after: Int, timeout: TimeInterval) h=8c1f69c77ec5f560 @7bba07fcc
    func wait(after seq: Int, timeout: Duration) async -> Int {
        let deadline = ContinuousClock.now + timeout
        while true {
            // A change with no build held (the last subscriber's went with
            // it) is no change to send yet: returning at once, a subscriber
            // coming back spun until the next build (macOS 2b826d701).
            let (now, held) = state.withLockedValue { ($0.snapshotSeq, $0.snapshot != nil) }
            if (now > seq && held) || ContinuousClock.now >= deadline || Task.isCancelled { return now }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The deltas that take a client from `seq` to now, in order; nil when
    /// some are no longer kept (it needs a whole frame).
    // @port ACAutomationServer.feedDeltas(after: Int) h=9b91d8c7722cca35 @61818379
    func deltas(after seq: Int, through: Int? = nil, compact: Bool = false) -> [Data]? {
        state.withLockedValue { s in
            let end = through ?? s.seq
            let wanted = s.deltas.filter { $0.seq > seq && $0.seq <= end }
            guard let first = wanted.first, first.seq == seq + 1, wanted.last?.seq == end else { return nil }
            let frames = wanted.compactMap { compact ? $0.compact : $0.frame }
            return frames.count == wanted.count ? frames : nil
        }
    }

    func heartbeat(at seq: Int) -> Data? {
        guard let value = state.withLockedValue({ $0.snapshotSeq == seq ? $0.snapshot : nil }),
              case .object(let snapshot) = value else { return nil }
        let current = snapshot.filter { ["vms", "generation", "epoch"].contains($0.key) }
        guard let tick = StatePatch.heartbeat(current.mapValues(\.foundationObject)) else { return nil }
        return Daemon.frame(tick, delta: true)
    }

    /// The whole frame of the latest build, and the change it's at: built
    /// once per change and shared, and again for a keepalive only when
    /// it's older than one (a VM's uptime moves on in it).
    // @port ACAutomationServer.feedWholeFrame() h=f3b514d0a85cf218 @61818379
    func wholeFrame(compact: Bool = false) -> (seq: Int, frame: Data)? {
        let cached: (seq: Int, frame: Data)?? = state.withLockedValue { s in
            if let w = compact ? s.compactWhole : s.whole, w.seq == s.snapshotSeq, ContinuousClock.now - w.at < .seconds(10) { return .some((w.seq, w.frame)) }
            return s.snapshot == nil ? .some(nil) : nil
        }
        if let cached { return cached }
        guard let (snapshot, seq) = state.withLockedValue({ s in s.snapshot.map { ($0, s.snapshotSeq) } }) else { return nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let json = try? enc.encode(compact ? Self.syncBody(snapshot) : snapshot) else { return nil }
        let frame = Daemon.frame(json, delta: false)
        state.withLockedValue { s in
            guard s.snapshotSeq == seq else { return }
            if compact { s.compactWhole = (seq, frame, .now) } else { s.whole = (seq, frame, .now) }
        }
        return (seq, frame)
    }

    /// The state without the security rows a Sync 2 client fetches by itself
    /// (macOS: StatePushFeed.syncBody).
    // @port-skip linux-only: syncBody over JSONValue
    static func syncBody(_ snapshot: JSONValue) -> JSONValue {
        guard case .object(var o) = snapshot, case .object = o["securityTimelineHead"] else { return snapshot }
        o["securityTimeline"] = nil
        return .object(o)
    }

    /// Tests: subscribers counted, and whether the producer runs.
    // @port-skip linux-only: tests
    var running: (subscribers: Int, running: Bool) { state.withLockedValue { ($0.subscribers, $0.running) } }
}
