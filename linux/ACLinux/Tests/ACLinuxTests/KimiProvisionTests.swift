import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// The launch's Kimi gate (macOS: kimiNeedsProvisioning before boot): a
    /// Kimi subscription record without its managed config is provisioned
    /// first; one that has it, or another tool's workspace, isn't. (The
    /// network call is a test hook here: no test reaches api.kimi.ai.)
    @Suite("Kimi provisioning at launch", .serialized)
    struct KimiProvisionTests {
        @Test func onlyAnUnprovisionedKimiRecordIsProvisioned() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let asked = NIOLockedValueBox<[UUID]>([])
            Daemon.kimiProvisionForTesting.withLockedValue { $0 = { id in asked.withLockedValue { $0.append(id) } } }
            defer { Daemon.kimiProvisionForTesting.withLockedValue { $0 = nil } }
            let mitm = try #require(await d.mitm)
            let kimi = Profile(name: "k", tool: .kimi, authMode: .subscription)
            try mitm.kimiStore.setOverride(KimiSubscriptionRecord(accessToken: "kimi-access-test", refreshToken: "kimi-refresh-test",
                                                                  expiresAt: Date().addingTimeInterval(3600), savedAt: Date()), for: kimi.id)
            #expect(await d.kimiNeedsProvisioning(kimi))
            await d.provisionKimiIfNeeded(kimi)
            #expect(asked.withLockedValue { $0 } == [kimi.id])

            let done = Profile(name: "k2", tool: .kimi, authMode: .subscription)
            let toml = "[providers.\(KimiProvisioning.providerName)]\ndefault_model = \"m\"\n"
            try mitm.kimiStore.setOverride(KimiSubscriptionRecord(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600),
                                                                  savedAt: Date(), configTOML: toml), for: done.id)
            #expect(await !d.kimiNeedsProvisioning(done))
            await d.provisionKimiIfNeeded(done)
            await d.provisionKimiIfNeeded(Profile(name: "c", tool: .claude, authMode: .subscription))
            await d.provisionKimiIfNeeded(Profile(name: "k3", tool: .kimi, authMode: .token))
            #expect(asked.withLockedValue { $0 } == [kimi.id], "nothing more asked")
            await d.shutdown()
        }

        /// Without a launch: the shared record and each workspace's own that
        /// lack the config, when the daemon starts or a sign-in lands; none
        /// in an e2e run, which reaches no real host.
        @Test func aSignInIsProvisionedBeforeAnyLaunch() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let asked = NIOLockedValueBox<[UUID?]>([])
            Daemon.kimiEagerForTesting.withLockedValue { $0 = { id in asked.withLockedValue { $0.append(id) } } }
            defer { Daemon.kimiEagerForTesting.withLockedValue { $0 = nil } }
            let mitm = try #require(await d.mitm)
            func record(_ toml: String? = nil) -> KimiSubscriptionRecord {
                KimiSubscriptionRecord(accessToken: "a", refreshToken: "r", expiresAt: Date().addingTimeInterval(3600),
                                       savedAt: Date(), configTOML: toml)
            }
            let own = Profile(name: "own", tool: .kimi, authMode: .subscription)
            let done = Profile(name: "done", tool: .kimi, authMode: .subscription)
            let none = Profile(name: "none", tool: .kimi, authMode: .subscription)
            for p in [own, done, none] { try ProfileStore().save(p) }
            defer { for p in [own, done, none] { try? ProfileStore().delete(p) } }
            await d.provisionKimiRecordsIfNeeded()
            #expect(asked.withLockedValue { $0 }.isEmpty, "nobody signed in")

            try mitm.kimiStore.setOverride(record(), for: own.id)
            try mitm.kimiStore.setOverride(record("[providers.\(KimiProvisioning.providerName)]\ndefault_model = \"m\"\n"), for: done.id)
            await d.provisionKimiRecordsIfNeeded()
            #expect(asked.withLockedValue { $0 } == [own.id])

            try mitm.kimiStore.setShared(record())
            asked.withLockedValue { $0 = [] }
            await d.installLiveModelRefresh()
            NotificationCenter.default.post(name: .bromureSubscriptionStoresChanged, object: nil)
            for _ in 0..<200 where asked.withLockedValue({ $0.count }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(asked.withLockedValue { $0 } == [nil, own.id], "a sign-in landing asks by itself")

            mitm.refusesRealUpstreams = true
            asked.withLockedValue { $0 = [] }
            await d.provisionKimiRecordsIfNeeded()
            #expect(asked.withLockedValue { $0 }.isEmpty)
            await d.shutdown()
        }
    }
}
