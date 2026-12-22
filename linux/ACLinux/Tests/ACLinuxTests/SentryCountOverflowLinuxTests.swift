import Foundation
import Testing
@testable import ACLinux

/// A guest's sentry denial with an absurd count once reached the Security
/// Timeline as is; the next /state summed it into its totals and the daemon
/// died of an overflow trap (SIGILL), with every workspace on it. Whoever
/// reaches the sentry port first in the guest writes that count.
@Suite("A guest's absurd denial count never overflows the host")
struct SentryCountOverflowLinuxTests {
    private func denial(_ count: Int, path: String = "/p") -> [String: AnyJSON] {
        ["kind": .string("file_open_denied"), "category": .string("sandbox_denial"), "weight": .int(1),
         "comm": .string("x"), "path": .string(path), "count": .int(count)]
    }

    @Test("the bridge passes a guest's count on in the range its own counters keep")
    func bridgeClampsTheCount() {
        let b = SentryBridge(profileID: UUID(), requirement: .bestEffort, restoring: false)
        let tap = KernelSentryTests.Tap()
        b.tap = { tap.add($0, $1) }
        b.handle(["type": "event", "seq": 1, "kind": "file_open_denied", "comm": "x", "path": "/big", "count": Int.max])
        b.handle(["type": "event", "seq": 2, "kind": "file_open_denied", "comm": "x", "path": "/neg", "count": Int.min])
        let counts = tap.events().compactMap { KernelSentryTests.I($0["count"]) }
        #expect(counts == [1_000_000_000, 0], "\(counts)")
    }

    @Test("the timeline's totals and folded rows hold at Int's bounds instead of trapping")
    func totalsSaturate() throws {
        let pid = UUID(), now = Date()
        // As a row read back from an older journal or a mirror could be: unclamped.
        var big = try #require(SecurityTimeline.map(profileID: pid, eventType: "sentry.event", eventData: denial(5), now: now))
        big.denials = Int.max
        let t = SecurityTimeline.Totals.of([big, big, big])
        #expect(t.blocked == Int.max && t.sandbox == Int.max && t.sandboxSeen)
        #expect((t + t).blocked == Int.max)
        let byRange = SecurityTimeline.Totals.byRange([big, big], now: now)
        #expect(byRange.values.allSatisfy { $0.blocked == Int.max })
        // The timeline's own reading of a guest count stays in range.
        let mapped = try #require(SecurityTimeline.map(profileID: pid, eventType: "sentry.event", eventData: denial(.max), now: now))
        #expect(mapped.denials == 1_000_000_000)
        // Two coalesced rows whose counts add past Int.max.
        var a = SecurityTimeline.Event(time: now, engine: "Firewall", condition: "h:443", decision: "allowed", kind: .allowed, profileID: pid)
        a.coalesceKey = "k"; a.count = Int.max
        var rows = [a]
        #expect(SecurityTimeline.coalesce(a, into: &rows))
        #expect(rows.last?.count == Int.max)
        #expect(saturatingSum(.max, 1) == .max && saturatingSum(.min, -1) == .min && saturatingSum(2, 3) == 5)
    }
}

extension DaemonGlobalSuites {
    @Suite("A guest's absurd denial count: /state still answers", .serialized)
    struct SentryCountOverflowStateLinuxTests {
        /// The crash as it happened: the rows on the shared timeline, then
        /// the daemon's own /state (its totals by range).
        @Test("rows with Int.max denials, then /state: 200, not a dead daemon")
        func stateSurvives() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let pid = UUID()
            let timeline = await MainActor.run { SecurityTimeline.shared }
            for path in ["/a", "/b", "/c"] {
                timeline.record(profileID: pid, eventType: "sentry.event", eventData: [
                    "kind": .string("file_open_denied"), "category": .string("sandbox_denial"), "weight": .int(1),
                    "comm": .string("x"), "path": .string(path), "count": .int(Int.max)])
            }
            var seen = 0
            for _ in 0..<200 {
                seen = await MainActor.run { SecurityTimeline.shared.allEvents.filter { $0.profileID == pid }.count }
                if seen == 3 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(seen == 3)
            let state = await d.state()
            #expect(state.status == 200)
            await d.shutdown()
        }
    }
}
