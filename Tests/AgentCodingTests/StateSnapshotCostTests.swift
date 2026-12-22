import Foundation
import Testing
@testable import bromure_ac

/// What one build of the fat clients' state costs, section by section. The
/// feed builds it twice a second, mostly on the main thread.
@Suite("State snapshot: what didn't change isn't rebuilt", .serialized)
@MainActor
struct StateSnapshotCostTests {
    private func ms(_ n: Int = 20, _ body: () -> Void) -> Double {
        let t = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<n { body() }
        return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6 / Double(n)
    }

    private func event(_ i: Int, at time: Date) -> SecurityTimeline.Event {
        .init(time: time, engine: "Firewall", condition: "host\(i).example.com", decision: "blocked",
              kind: .blocked, profileID: UUID())
    }

    private func same(_ a: [[String: Any]], _ b: [[String: Any]]) -> Bool { (a as NSArray).isEqual(b as NSArray) }

    @Test("the timeline's rows and totals: reused until a row comes, folds, is cleared or ages out")
    func timeline() {
        let t = SecurityTimeline(directory: nil), now = Date()
        for i in 0..<5000 { t.append(event(i, at: now.addingTimeInterval(Double(i - 5000)))) }
        func fresh() -> [[String: Any]] { t.events.suffix(750).map(SecurityTimeline.wire) }
        func totals(_ at: Date) -> Bool {
            let want = SecurityTimeline.Totals.wire(SecurityTimeline.Totals.byRange(t.events, now: at))
            return (t.head(now: at)["totals"] as? NSDictionary)?.isEqual(to: want) == true
        }
        #expect(same(t.mirrorRows(), fresh()) && totals(now))

        let before = ms { _ = fresh(); _ = SecurityTimeline.Totals.wire(SecurityTimeline.Totals.byRange(t.events, now: now)) }
        let after = ms { _ = t.mirrorRows(); _ = t.head(now: now) }
        print("state snapshot: security timeline \(before) ms -> \(after) ms a build")
        #expect(after < before / 5)

        t.append(event(9999, at: now))
        #expect(same(t.mirrorRows(), fresh()) && totals(now))
        #expect(t.mirrorRows().last?["condition"] as? String == "host9999.example.com")
        let workspace = UUID()
        // The same row again: folded, moved to the end, counted.
        for _ in 0..<2 {
            var e = SecurityTimeline.Event(time: now, engine: "Credential brokering", condition: "h", decision: "swapped",
                                           kind: .allowed, profileID: workspace)
            e.coalesceKey = "k"
            t.append(e)
            #expect(same(t.mirrorRows(), fresh()) && totals(now))
        }
        #expect(t.mirrorRows().last?["count"] as? Int == 2)
        // Nothing new, but rows leave the last hour (one a second).
        for s in [0.5, 1, 1.5, 600, 3000, 90_000] { #expect(totals(now.addingTimeInterval(s)), "\(s)") }
        #expect(totals(now))   // and a clock set back
        t.clear()
        #expect(t.mirrorRows().isEmpty && totals(now))
    }

    @Test("the clusters: a changed one is encoded again, the others aren't")
    func kube() throws {
        let store = KubeClusterStore(mirror: true)
        store.mirror(clusters: (0..<6).map { KubeCluster(name: "c\($0)", spec: KubeClusterSpec()) }, status: [:], registries: [])
        let first = store.snapshot()
        let cold = ms {
            let s = KubeClusterStore(mirror: true)
            s.mirror(clusters: store.clusters, status: [:])
            _ = s.snapshot()
        }
        let warm = ms { _ = store.snapshot() }
        print("state snapshot: kube clusters \(cold) ms -> \(warm) ms a build")
        #expect(warm < cold)
        var c = store.clusters[2]
        c.name = "renamed"
        store.mirror(clusters: store.clusters.map { $0.id == c.id ? c : $0 }, status: [c.id: KubeClusterStatus()], registries: [])
        let next = store.snapshot()
        #expect((next["clusters"] as? [[String: Any]])?.map { $0["name"] as? String } == ["c0", "c1", "renamed", "c3", "c4", "c5"])
        #expect((next["status"] as? [String: Any])?.keys.first == c.id.uuidString)
        #expect((first["clusters"] as? [[String: Any]])?.count == 6)
    }

    @Test("the models: one walk of each folder, off the main thread, and the same answer")
    func localModels() async throws {
        let dir = testTemp.appendingPathComponent("models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CatalogStore(supportDir: dir, hubCacheDir: dir.appendingPathComponent("hub"))
        let curated = try #require(ModelCatalog.baseline.models.first?.repo)
        func add(_ repo: String, extra: String? = nil) throws {
            let d = store.localModelDirectory(for: repo)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            for i in 0..<30 { try Data(count: 1000).write(to: d.appendingPathComponent("model-\(i).safetensors")) }
            try Data(count: 1000).write(to: d.appendingPathComponent("config.json"))
            if let extra { try Data().write(to: d.appendingPathComponent(extra)) }
        }
        try add(curated)
        for i in 0..<6 { try add("someone/model\(i)") }
        try add("someone/half", extra: "x.partial")
        try add("someone/cut", extra: CatalogStore.incompleteMarkerName)

        let rows = store.mirrorRows(downloads: [curated: ["phase": "downloading"], "someone/gone": ["phase": "failed"]])
        #expect(rows[curated]?["installed"] as? Bool == true && rows[curated]?["phase"] as? String == "downloading")
        #expect(rows["someone/model3"]?["sizeGB"] as? Double == 31_000 / 1e9)
        #expect(Set(rows.filter { $0.value["installed"] as? Bool == true }.keys) == Set(store.installedRepos()))
        #expect(Set(rows.keys) == Set(store.effective().models.map(\.repo)))

        // What the main thread did, twice a second.
        let before = ms(5) {
            for m in store.effective().models { _ = store.isInstalled(repo: m.repo) }
            _ = store.installedRepos()
        }
        let after = ms(5) { _ = store.mirrorRows(downloads: [:]) }
        print("state snapshot: local models \(before) ms on the main thread -> 0 there, \(after) ms off it")
        #expect(after < before)

        // The server asks for them off the main thread.
        let server = ACAutomationServer(unixSocketPath: "/nonexistent")
        final class Seen: @unchecked Sendable { var main: Bool? }
        let seen = Seen()
        server.onModelDownloads = { [curated: ["phase": "downloading"]] }
        server.onLocalModels = { d in seen.main = Thread.isMainThread; return ["models": d] }
        server.stateFeed.feedSubscribe(compact: false, build: { server.buildStateSnapshot() })
        for _ in 0..<100 where seen.main == nil { try await Task.sleep(for: .milliseconds(50)) }
        server.stateFeed.feedUnsubscribe(compact: false)
        #expect(seen.main == false)
    }
}
