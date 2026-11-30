import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-362: "Concurrent credential responses can drop a minted
/// bearer token mapping". `appendEntries` read the profile's map under one
/// lock and replaced it under another: two credential responses minting at
/// once each added their bearer to the same old map, and the second write
/// dropped the first's -- that fake then reached its guest with no real
/// token behind it. The 1Password and exec-credential refreshes and a live
/// profile save did the same read-then-setMap. All go through the atomic
/// `updateMap` now.
@Suite("Token swap: concurrent map changes all land")
struct TokenSwapConcurrentUpdateTests {
    private func entry(_ i: Int) -> TokenMap.Entry {
        .init(fake: fake(i), real: "REAL\(i)", host: "registry.example.com", consentCredentialID: nil)
    }

    /// Zero-padded: no fake is a prefix of another (the scanner finds every one in a string).
    private func fake(_ i: Int) -> String {
        "FAKE" + String(repeating: "0", count: 4 - String(i).count) + String(i)
    }

    @Test("appends racing each other all land in the map and its scanner")
    func concurrentAppends() async {
        let pid = UUID()
        let swapper = TokenSwapper(consent: ConsentBroker())
        swapper.setMap(TokenMap(entries: [entry(0)]), for: pid)
        let n = 200
        await withTaskGroup(of: Void.self) { g in
            for i in 1...n {
                g.addTask { swapper.appendEntries([entry(i)], for: pid) }
            }
        }
        let fakes = Set(swapper.entries(for: pid).map(\.fake))
        #expect(fakes.count == n + 1)
        #expect((0...n).allSatisfy { fakes.contains(fake($0)) })
        // The scanner was built from the map that won: every fake is seen.
        let req = Data("GET / HTTP/1.1\r\nhost: evil.example\r\nauthorization: Bearer \(fake(n / 2))\r\n\r\n".utf8)
        #expect(swapper.detectCompromise(rawRequest: req, host: "evil.example", profileID: pid).count == 1)
    }

    @Test("an update racing appends keeps them, and its own change")
    func updateRacingAppends() async {
        let pid = UUID()
        let swapper = TokenSwapper(consent: ConsentBroker())
        swapper.setMap(TokenMap(entries: [entry(0)]), for: pid)
        await withTaskGroup(of: Void.self) { g in
            for i in 1...100 { g.addTask { swapper.appendEntries([entry(i)], for: pid) } }
            g.addTask {
                swapper.updateMap(for: pid) { cur in
                    cur.map { $0.fake == fake(0) ? $0.withReal("ROTATED") : $0 }
                }
            }
        }
        let entries = swapper.entries(for: pid)
        #expect(entries.count == 101)
        #expect(entries.first { $0.fake == fake(0) }?.real == "ROTATED")
    }

    @Test("a transform that returns nil changes nothing")
    func nilLeavesMap() {
        let pid = UUID()
        let swapper = TokenSwapper(consent: ConsentBroker())
        swapper.setMap(TokenMap(entries: [entry(0)]), for: pid)
        #expect(!swapper.updateMap(for: pid) { _ in nil })
        #expect(swapper.entries(for: pid).map(\.fake) == [fake(0)])
    }
}
