import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// A booting workspace's tabs before agentd's first roster (macOS: the
    /// session model's placeholder shell pill): window 0, not live. A
    /// session launched then takes 0 as its baseline, so the workspace's own
    /// shell is never bound as its tab (the fat-client suite's 31.1).
    @Suite("Booting roster", .serialized)
    @MainActor
    struct BootingRosterTests {
        @Test func anEmptyRosterIsTheShellPlaceholderUntilTheRealOne() async throws {
            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (d, _, ddir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: ddir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir)
            let id = UUID()
            host.updateRoster(id, [])
            let booting = try #require(host.tabs[id])
            #expect(booting.tabs.map(\.index) == [0] && booting.rosterLive == false)
            // The launch binder's view: a baseline of 0, and nothing to judge.
            #expect(booting.tabs.map(\.index).max() == 0)
            // agentd's roster replaces it and is live.
            host.updateRoster(id, [GuestTab(index: 0, active: true, label: "bash"),
                                   GuestTab(index: 1, active: false, label: "claude", display: "A")])
            let live = try #require(host.tabs[id])
            #expect(live.tabs.map(\.index) == [0, 1] && live.rosterLive)
            // A read that comes back empty later doesn't drop the live roster.
            host.updateRoster(id, [])
            #expect(host.tabs[id]?.tabs.map(\.index) == [0, 1])
            host.updateRoster(id, nil)
            #expect(host.tabs[id] == nil)
            await d.shutdown()
        }
        /// E2E 31.6: the launch binder tells a new tab apart by its tmux
        /// window id (AgentSessionStore.isPastBaseline), so the server's
        /// model has to carry the id from agentd's roster, and follow it when
        /// tmux hands a freed index to a new window.
        @Test func theRosterCarriesEachTabsWindowID() async throws {
            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (d, _, ddir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: ddir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir)
            let id = UUID()
            host.updateRoster(id, GuestOutbox.parseRoster("0\t1\tbash\t\t\t\t\t\t\t\t@0\n2\t0\tclaude\t\t\t\t\t\tA\t\t@3\n"))
            #expect(host.tabs[id]?.tabs.map(\.windowID) == ["@0", "@3"])
            // Window 2 closed and a new one took its index.
            host.updateRoster(id, GuestOutbox.parseRoster("0\t1\tbash\t\t\t\t\t\t\t\t@0\n2\t0\tclaude\t\t\t\t\t\tB\t\t@4\n"))
            #expect(host.tabs[id]?.tabs.map(\.windowID) == ["@0", "@4"])
            // An older agentd: no ids, and the index baseline decides.
            host.updateRoster(id, GuestOutbox.parseRoster("0\t1\tbash\n"))
            #expect(host.tabs[id]?.tabs.map(\.windowID) == [nil])
            await d.shutdown()
        }
    }
}
