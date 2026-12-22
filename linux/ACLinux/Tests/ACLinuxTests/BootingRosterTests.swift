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
        /// A tab's status ends with its window: a new tab on a freed index
        /// isn't born "working", nor is a rebooted workspace's.
        @Test func aStatusEndsWithItsWindow() async throws {
            typealias Host = LinuxSessionHost
            #expect(Host.goneIndexes(was: [(0, "@0"), (2, "@3")], now: [(0, "@0"), (2, "@3")]) == [])
            #expect(Host.goneIndexes(was: [(0, "@0"), (2, "@3")], now: [(0, "@0")]) == [2])
            #expect(Host.goneIndexes(was: [(0, "@0"), (2, "@3")], now: [(0, "@0"), (2, "@5")]) == [2])
            // An agent too old to send window ids: only a missing index tells.
            #expect(Host.goneIndexes(was: [(2, nil)], now: [(2, nil)]) == [])
            #expect(Host.goneIndexes(was: [(2, nil)], now: [(2, "@3")]) == [])

            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (d, _, ddir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: ddir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir)
            let id = UUID()
            host.updateRoster(id, GuestOutbox.parseRoster("0\t1\tbash\t\t\t\t\t\t\t\t@0\n2\t0\tclaude\t\t\t\t\t\tA\t\t@3\n"))
            host.agentStatus[id] = [2: .working]
            host.updateRoster(id, GuestOutbox.parseRoster("0\t1\tbash\t\t\t\t\t\t\t\t@0\n2\t0\tbash\t\t\t\t\t\t\t\t@5\n"))
            #expect(host.agentStatus[id]?[2] == nil)
            host.agentStatus[id] = [0: .working]
            host.updateRoster(id, nil)
            #expect(host.agentStatus[id] == nil)
            await d.shutdown()
        }
        /// A report is moved aside to be read, so one renamed over it
        /// meanwhile stays for the next look.
        @Test func aTakenReportIsReadOnceAndLeavesTheNext() throws {
            let dir = try shortTempDir() + "/"
            defer { try? FileManager.default.removeItem(atPath: dir) }
            try "working".write(toFile: dir + "a.txt", atomically: false, encoding: .utf8)
            #expect(GuestOutbox.take(dir, "a.txt") == "working")
            #expect(GuestOutbox.take(dir, "a.txt") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir).isEmpty)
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

        /// main's 3f804b8e5: mid in-place reboot the roster is the previous
        /// tmux server's, so it isn't live and adds nothing to a launch's
        /// baseline; it is again once the new server writes its roster.
        @Test func aRebootingWorkspacesRosterIsNotLiveUntilTheNewServerReports() async throws {
            let dir = try shortTempDir()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (d, _, ddir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: ddir) }
            let host = LinuxSessionHost(daemon: d, stateDir: dir)
            let id = UUID()
            defer { LinuxSessionHost.reboots.withLockedValue { $0.now.remove(id); $0.ended[id] = nil } }
            let outbox = dir + "/vms/" + id.uuidString.lowercased() + "/outbox"
            try FileManager.default.createDirectory(atPath: outbox, withIntermediateDirectories: true)
            let old = "0\t1\tbash\t\t\t\t\t\t\t\t@0\n4\t0\tclaude\t\t\t\t\t\tA\t\t@30\n"
            try old.write(toFile: outbox + "/tabs.txt", atomically: true, encoding: .utf8)
            host.updateRoster(id, GuestOutbox.parseRoster(old))
            #expect(host.tabs[id]?.rosterLive == true && !host.rebootInProgress(for: id))
            // The guest goes down for a reboot: its tabs stay, not live.
            LinuxSessionHost.noteRebooting([id])
            host.updateRoster(id, GuestOutbox.parseRoster(old))
            #expect(host.rebootInProgress(for: id))
            #expect(host.tabs[id]?.rosterLive == false)
            #expect(AgentSessionEngine.baselineTabs(host.tabs[id], rebooting: host.rebootInProgress(for: id)).isEmpty)
            // The daemon's reboot is done, but the outbox still has the old
            // server's roster: still not live.
            LinuxSessionHost.noteRebooting([])
            host.updateRoster(id, GuestOutbox.parseRoster(old))
            #expect(host.rebootInProgress(for: id) && host.tabs[id]?.rosterLive == false)
            // The new server writes its roster.
            try await Task.sleep(nanoseconds: 20_000_000)
            let new = "0\t1\tbash\t\t\t\t\t\t\t\t@0\n1\t0\tclaude\t\t\t\t\t\tB\t\t@1\n"
            try new.write(toFile: outbox + "/tabs.txt", atomically: true, encoding: .utf8)
            host.updateRoster(id, GuestOutbox.parseRoster(new))
            #expect(!host.rebootInProgress(for: id))
            #expect(host.tabs[id]?.rosterLive == true)
            #expect(AgentSessionEngine.baselineTabs(host.tabs[id], rebooting: false).compactMap(\.windowID) == ["@0", "@1"])
            await d.shutdown()
        }
    }
}
