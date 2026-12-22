import Foundation
import Darwin

final class StateFeedSignal: @unchecked Sendable {
    fileprivate let mutationLock = NSCondition()
    fileprivate var mutationGeneration = 0

    func note() {
        mutationLock.lock()
        mutationGeneration &+= 1
        mutationLock.broadcast()
        mutationLock.unlock()
    }
    var current: Int {
        mutationLock.lock(); defer { mutationLock.unlock() }
        return mutationGeneration
    }
}

/// Shared by the macOS control API and Sidecar. One producer per listener.
final class StatePushFeed: @unchecked Sendable {
    let signal: StateFeedSignal
    init(signal: StateFeedSignal = StateFeedSignal()) { self.signal = signal }

    // MARK: The push feed: one producer, any number of subscribers

    /// One thread builds the state while anyone is subscribed; subscribers wait
    /// for what it changed. Each section of the state (the VMs, the
    /// delegations, the sessions…) is compared with the last build's, and a
    /// change is one delta frame of the sections that changed: a VM's CPU
    /// figure moving no longer resends every delegation and session. A client
    /// that asks for deltas (`x-bromure-state-delta: 1`) is sent those; it
    /// gets a whole frame to start from, as a keepalive, and whenever it fell
    /// behind the deltas kept. An older client gets the whole state on every
    /// change, as before. Whole frames are built only when one is sent.
    private let feedCondition = NSCondition()
    private var feedSeq = 0
    /// The latest build, the change it's at, and its whole frame once built.
    private var feedSnapshot: [String: Any]?
    private var feedSnapshotSeq = 0
    private var feedWhole: (seq: Int, frame: Data)?
    private var feedCompactWhole: (seq: Int, frame: Data)?
    /// Each section's comparable value in the latest build.
    private var feedSections: [String: NSObject] = [:]
    /// When the cached whole frame was built: a keepalive older than this is
    /// rebuilt (a VM's uptime moves on in it).
    private var feedWholeAt = Date.distantPast
    /// The last deltas, by the change they make.
    private var feedDeltas: [(seq: Int, frame: Data?, compact: Data?)] = []
    private var compactSubscribers = 0
    private var feedSubscribers = 0
    private var feedRunning = false
    nonisolated static let feedDeltasKept = 16

    func feedSubscribe(compact: Bool, build: @escaping @Sendable () -> [String: Any]) {
        feedCondition.lock()
        feedSubscribers += 1
        if compact { compactSubscribers += 1 }
        let start = !feedRunning
        feedRunning = true
        feedCondition.unlock()
        if start {
            let t = Thread { [weak self] in self?.feedLoop(buildStateSnapshot: build) }
            t.name = "ac-state-feed"
            t.start()
        }
    }

    func feedUnsubscribe(compact: Bool) {
        feedCondition.lock()
        feedSubscribers -= 1
        if compact { compactSubscribers -= 1 }
        feedCondition.unlock()
    }

    private func feedLoop(buildStateSnapshot: () -> [String: Any]) {
        while true {
            feedCondition.lock()
            if feedSubscribers <= 0 {
                feedRunning = false
                feedSnapshot = nil
                feedSnapshotSeq = 0
                feedWhole = nil
                feedCompactWhole = nil
                feedSections = [:]
                feedDeltas = []
                feedCondition.unlock()
                return
            }
            let previous = feedSections
            let old = compactSubscribers > 0 ? feedSnapshot : nil
            let first = feedSnapshotSeq == 0
            let onlyCompact = compactSubscribers == feedSubscribers
            let compactAny = compactSubscribers > 0
            feedCondition.unlock()
            let generation = signal.current
            autoreleasepool {
                let snapshot = buildStateSnapshot()
                let sections = Self.comparableSections(snapshot)
                let (set, unset) = Self.changedSections(from: previous, to: sections)
                let changed = !set.isEmpty || !unset.isEmpty || first
                var frame: Data?
                var compact: Data?
                if changed {
                    let brief = Self.syncBody(snapshot)
                    let briefSet = set.filter { brief[$0] != nil }
                    if let old, let patch = StatePatch.encode(previous: Self.syncBody(old), current: brief,
                                                              set: briefSet, unset: unset) {
                        compact = Self.frame(patch, delta: true)
                    }
                    if compactAny, (compact?.count ?? .max) > 256 {
                        let sections = Self.deltaFrame(snapshot: brief, set: briefSet, unset: unset)
                        if (compact?.count ?? .max) >= sections.count { compact = sections }
                    }
                    // Avoid encoding a whole list for a small edit when nobody
                    // needs v1. A legacy subscriber joining mid-build can
                    // always recover with a whole frame.
                    if !onlyCompact { frame = Self.deltaFrame(snapshot: snapshot, set: set, unset: unset) }
                }
                // Publish snapshot and both representations in one critical section.
                feedCondition.lock()
                feedSnapshot = snapshot
                feedSections = sections
                if changed {
                    feedSeq += 1
                    feedSnapshotSeq = feedSeq
                    feedWhole = nil
                    feedCompactWhole = nil
                    feedDeltas.append((feedSnapshotSeq, frame, compact))
                    if feedDeltas.count > Self.feedDeltasKept { feedDeltas.removeFirst(feedDeltas.count - Self.feedDeltasKept) }
                    feedCondition.broadcast()
                }
                feedCondition.unlock()
            }
            // React promptly to writes, coalescing bursts and keeping the
            // idle cadence for changes originating inside a VM.
            signal.mutationLock.lock()
            if signal.mutationGeneration == generation {
                _ = signal.mutationLock.wait(until: Date().addingTimeInterval(0.45))
            }
            signal.mutationLock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Wait up to `timeout` for a change past `seq`; the change it's at now.
    func waitForFeed(after seq: Int, timeout: TimeInterval) -> Int {
        feedCondition.lock()
        defer { feedCondition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while feedSnapshot == nil || feedSeq <= seq {
            if !feedCondition.wait(until: deadline) { break }
        }
        return feedSeq
    }

    /// The deltas that take a client from `seq` to now, in order; nil when
    /// some are no longer kept (it needs a whole frame).
    private func feedDeltas(after seq: Int, through end: Int, compact: Bool) -> [Data]? {
        feedCondition.lock()
        defer { feedCondition.unlock() }
        let wanted = feedDeltas.filter { $0.seq > seq && $0.seq <= end }
        guard let first = wanted.first, first.seq == seq + 1, wanted.last?.seq == end else { return nil }
        let frames = wanted.compactMap { compact ? $0.compact : $0.frame }
        return frames.count == wanted.count ? frames : nil
    }

    /// The whole frame of the latest build, and the change it's at.
    private func feedWholeFrame(compact: Bool) -> (seq: Int, frame: Data)? {
        if compact { return feedCompactWholeFrame() }
        feedCondition.lock()
        // Built once per change and shared, and again for a keepalive only
        // when it's older than one (a VM's uptime moves on in it).
        if let w = feedWhole, w.seq == feedSnapshotSeq, Date().timeIntervalSince(feedWholeAt) < 10 {
            feedCondition.unlock(); return w
        }
        guard let snapshot = feedSnapshot else { feedCondition.unlock(); return nil }
        let seq = feedSnapshotSeq
        feedCondition.unlock()
        let frame = Self.wholeFrame(snapshot)
        feedCondition.lock()
        if feedSnapshotSeq == seq { feedWhole = (seq, frame); feedWholeAt = Date() }
        feedCondition.unlock()
        return (seq, frame)
    }

    /// The same for a Sync 2 client (`syncBody`). Sent to start from, or to
    /// one that fell behind; its keepalive is a heartbeat.
    private func feedCompactWholeFrame() -> (seq: Int, frame: Data)? {
        feedCondition.lock()
        if let w = feedCompactWhole, w.seq == feedSnapshotSeq { feedCondition.unlock(); return w }
        guard let snapshot = feedSnapshot else { feedCondition.unlock(); return nil }
        let seq = feedSnapshotSeq
        feedCondition.unlock()
        let frame = Self.wholeFrame(Self.syncBody(snapshot))
        feedCondition.lock()
        if feedSnapshotSeq == seq { feedCompactWhole = (seq, frame) }
        feedCondition.unlock()
        return (seq, frame)
    }

    /// The state as a Sync 2 client gets it: without the security rows, which
    /// it fetches by itself from `securityTimelineHead` (750 rows sent on
    /// every connect, and ignored).
    nonisolated static func syncBody(_ snapshot: [String: Any]) -> [String: Any] {
        guard snapshot["securityTimelineHead"] is [String: Any] else { return snapshot }
        var d = snapshot
        d["securityTimeline"] = nil
        return d
    }

    /// Each top-level section as it's compared (`pushComparable`). Compared
    /// by value: serializing each one every half second to compare the bytes
    /// was a fifth of a core on a busy server.
    nonisolated static func comparableSections(_ snapshot: [String: Any]) -> [String: NSObject] {
        var out: [String: NSObject] = [:]
        for (key, value) in pushComparable(snapshot) { out[key] = value as AnyObject as? NSObject ?? NSNull() }
        return out
    }

    nonisolated static func changedSections(from old: [String: NSObject], to new: [String: NSObject]) -> (set: [String], unset: [String]) {
        let set = new.compactMap { k, v in old[k].map { StatePatch.equal($0, v) } == true ? nil : k }.sorted()
        let unset = old.keys.filter { new[$0] == nil }.sorted()
        return (set, unset)
    }

    /// Frame: [len:u32be][flag:u8][payload], len covering flag and payload.
    /// Flag bit 0: zlib-compressed. Bit 1: a delta,
    /// `{"set": {section: value}, "unset": [section]}`, else the whole state.
    nonisolated static func frame(_ json: Data, delta: Bool) -> Data {
        var payload = json
        var flag: UInt8 = delta ? 2 : 0
        if let z = try? (json as NSData).compressed(using: .zlib) as Data, z.count < json.count {
            payload = z; flag |= 1
        }
        var lenBE = UInt32(payload.count + 1).bigEndian
        var out = Data(bytes: &lenBE, count: 4)
        out.append(flag)
        out.append(payload)
        return out
    }

    nonisolated static func wholeFrame(_ snapshot: [String: Any]) -> Data {
        frame((try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])) ?? Data(), delta: false)
    }

    /// What changed, with the stamps that move on every build (they're not
    /// compared, but a client orders snapshots by them).
    nonisolated static func deltaFrame(snapshot: [String: Any], set: [String], unset: [String]) -> Data {
        var values: [String: Any] = [:]
        for k in set { values[k] = snapshot[k] }
        for k in ["generation", "epoch"] { if let v = snapshot[k] { values[k] = v } }
        let delta: [String: Any] = ["set": values, "unset": unset]
        return frame((try? JSONSerialization.data(withJSONObject: delta, options: [.sortedKeys])) ?? Data(), delta: true)
    }

    /// Write a 200 header, then PUSH framed snapshots whenever the state changes.
    /// Frame: [len:u32be][flag:u8][payload] where flag 1 = zlib-compressed and
    /// len covers flag+payload. Wakes every 500ms (≈ the old poll cadence, so no
    /// extra server load), builds the snapshot, and only writes when it changed —
    /// so an idle workspace sends nothing — plus a ~15s keepalive re-push for
    /// liveness/self-heal. Runs on the caller's global-queue worker until the
    /// client disconnects. Idle clients that never subscribe still poll /state.
    func handleStateSubscribe(fd: Int32, delta: Bool = false, compact: Bool = false,
                              build: @escaping @Sendable () -> [String: Any], contact: () -> Void = {}) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n"
        guard Self.writeAllStreaming(fd, Data(header.utf8)) else { Darwin.close(fd); return }
        feedSubscribe(compact: compact, build: build)
        defer { feedUnsubscribe(compact: compact) }
        var seen = -1
        var lastSentAt = Date.distantPast
        func sendWhole() -> Bool {
            guard let w = feedWholeFrame(compact: compact) else { return true }
            guard Self.writeAllStreaming(fd, w.frame) else { return false }
            seen = w.seq
            lastSentAt = Date()
            return true
        }
        while true {
            // Exit as soon as the client hangs up, even while the snapshot is
            // unchanged — otherwise a dead subscription is only noticed on the
            // next write (up to 15s later, or never if the fd never becomes
            // writable-failed), and orphans pile up. A subscribe stream is a GET
            // the client never writes to, so any POLLIN is EOF/hangup.
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 0) > 0,
               (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 { break }
            // A held push stream is a connected fat client.
            contact()
            let now = waitForFeed(after: max(seen, 0), timeout: 0.5)
            var ok = true
            autoreleasepool {
                if compact, seen >= 0, now == seen, Date().timeIntervalSince(lastSentAt) > 15 {
                    feedCondition.lock()
                    let snapshot = feedSnapshotSeq == seen ? feedSnapshot : nil
                    feedCondition.unlock()
                    if let snapshot, let tick = StatePatch.heartbeat(snapshot) {
                        ok = Self.writeAllStreaming(fd, Self.frame(tick, delta: true))
                        lastSentAt = Date()
                    } else { ok = sendWhole() }
                } else if seen < 0 || (!compact && Date().timeIntervalSince(lastSentAt) > 15) {
                    // The start, and a keepalive (a VM's uptime moves on in it).
                    ok = sendWhole()
                } else if now > seen {
                    if delta, let frames = feedDeltas(after: seen, through: now, compact: compact) {
                        for f in frames where ok { ok = Self.writeAllStreaming(fd, f) }
                        if ok { seen = now; lastSentAt = Date() }
                    } else {
                        ok = sendWhole()
                    }
                }
            }
            if !ok { break }
        }
        Darwin.close(fd)
    }

    /// A snapshot as the push loop compares it: without the stamps that move
    /// with every request (`generation`) and the VMs' ever-ticking uptime
    /// (clients derive a boot time from it; a resend every 15 s keeps it).
    nonisolated static func pushComparable(_ snapshot: [String: Any]) -> [String: Any] {
        var d = snapshot
        d["generation"] = nil
        d["epoch"] = nil
        if let vms = d["vms"] as? [[String: Any]] {
            d["vms"] = vms.map { vm -> [String: Any] in
                var v = vm
                v["uptimeSeconds"] = nil
                return v
            }
        }
        return d
    }

    /// Write-all that reports success, so a streaming loop stops when the peer
    /// goes away. Blocks (bounded) on EAGAIN rather than dropping bytes.
    private static func writeAllStreaming(_ fd: Int32, _ data: Data) -> Bool {
        var ok = true
        data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard var base = ptr.baseAddress else { return }
            var remaining = ptr.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 { base += n; remaining -= n }
                else if n < 0 && errno == EINTR { continue }
                else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    // 30 s unwritable → peer gone. (A slow WAN client behind
                    // the SSH bridge's backpressure can hold a frame for
                    // seconds; a vanished one fails the write outright.)
                    if poll(&pfd, 1, 30_000) <= 0 { ok = false; return }
                } else { ok = false; return }   // hard error / peer hung up
            }
        }
        return ok
    }
}
