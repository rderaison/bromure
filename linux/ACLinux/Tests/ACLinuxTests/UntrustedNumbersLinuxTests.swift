import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A guest's net_flow frames with an absurd count: the lineage folds the
    /// repeats of one flow (it added them with a trapping +), then the
    /// timeline sums them. The daemon must keep answering.
    @Suite("A guest's net_flow count never overflows the host", .serialized)
    struct NetFlowCountOverflowLinuxTests {
        @Test("five net_flow frames with count Int.max, then /state: 200")
        func fiveFramesThenState() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let pid = UUID()
            let b = SentryBridge(profileID: pid, requirement: .bestEffort, restoring: false)
            for seq in 1...5 {
                // One flow, again and again: the same process, address and port.
                b.handle(["type": "event", "seq": seq, "kind": "net_flow", "pid": 4242, "comm": "curl",
                          "exe": "/usr/bin/curl", "proto": "tcp", "dst": "203.0.113.7", "dport": 443,
                          "sport": 40000 + seq, "count": Int.max])
            }
            let timeline = await MainActor.run { SecurityTimeline.shared }
            var rows: [SecurityTimeline.Event] = []
            for _ in 0..<300 {
                rows = await MainActor.run { timeline.allEvents.filter { $0.profileID == pid } }
                if !rows.isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!rows.isEmpty, "the flow reached the timeline")
            #expect(rows.allSatisfy { ($0.count ?? 1) <= 1_000_000_000 }, "\(rows.map(\.count))")
            #expect(await d.state().status == 200)
            #expect(await d.handle(ControlRequest(method: "GET", path: "/security-timeline", body: .object([:]))).status == 200)
            await d.shutdown()
        }

        /// tabs.txt is the guest's: an index of Int.max parses, but as the
        /// Double /state carries it rounds up past Int.max, and Int() of it
        /// trapped in vmEntry's status overlay.
        @Test("a guest's tab index of Int.max: /vms and /state still answer")
        func hugeTabIndex() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            var rec = RepairMarksTests.stopped()
            rec.state = .running
            try await d.registerForTesting(rec)
            let outbox = await d.vmDir(rec.id) + "/outbox"
            try FileManager.default.createDirectory(atPath: outbox, withIntermediateDirectories: true)
            try "\(Int.max)\t1\tclaude\n\(Int.min)\t0\tbash\n".write(toFile: outbox + "/tabs.txt", atomically: true, encoding: .utf8)
            let entry = await d.vmEntry(rec, statuses: [:])
            guard case .array(let tabs)? = entry["tabs"] else { Issue.record("no tabs: \(entry)"); return }
            #expect(tabs.count == 2 && tabs.allSatisfy { $0["agentStatus"] != nil }, "\(tabs)")
            #expect(await d.listVMs().status == 200)
            await d.shutdown()
        }
    }
}

@Suite("A client's numbers are held in range")
struct ClientNumbersLinuxTests {
    @Test("intValue(in:) never traps and keeps what's in range")
    func intValueInRange() {
        #expect(JSONValue.number(1e300).intValue(in: 0...60) == 60)
        #expect(JSONValue.number(-1e300).intValue(in: 0...60) == 0)
        #expect(JSONValue.number(9.3e18).intValue(in: Int.min...Int.max) == Int.max)
        #expect(JSONValue.number(-9.3e18).intValue(in: Int.min...Int.max) == Int.min)
        #expect(JSONValue.number(.nan).intValue(in: 0...1) == nil)
        #expect(JSONValue.number(12.9).intValue(in: 0...60) == 12)
        #expect(JSONValue.string("5").intValue(in: 0...60) == nil)
    }
}
