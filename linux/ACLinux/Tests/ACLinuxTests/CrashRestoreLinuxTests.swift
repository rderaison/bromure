import Foundation
import NIOConcurrencyHelpers
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// The workspaces a power cut (or a daemon without its fd store) took,
    /// offered again through the client (macOS: RunningJournalTests and the
    /// launch's crash restore), and the consents that wait for a client.
    /// Serialized: the broker's client contact is the process's.
    @Suite("Crash restore", .serialized)
    @MainActor
    struct CrashRestoreLinuxTests {
        /// A daemon with workspace "left" recorded as running, its VM gone.
        static func setup() async throws -> (d: Daemon, rec: VMRecord, dir: String) {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            ProfileStore.defaultRootDir = URL(fileURLWithPath: dir + "/state/profiles", isDirectory: true)
            let p = try ProfileStore().save(Profile(name: "left", tool: .claude, authMode: .token))
            var rec = RepairMarksTests.stopped(p.id.uuidString.lowercased())
            rec.name = "left"
            rec.state = .running
            rec.pid = 999_999_999   // nobody's
            rec.bootedAt = Date().addingTimeInterval(-3600)
            try await d.registerForTesting(rec)
            return (d, rec, dir)
        }

        static func entry(_ rec: VMRecord) -> RunningJournal.Entry {
            .init(profileID: UUID(uuidString: rec.id)!, name: rec.name)
        }

        static func pending(_ title: String) async -> [String: Any]? {
            for _ in 0..<300 {
                if let p = PendingPromptBroker.shared.pendingList().first(where: { $0["title"] as? String == title }) { return p }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return nil
        }

        @Test("a workspace whose VM is gone is in the crash file after adoption, across another restart")
        func adoptionRecordsIt() async throws {
            let (d, rec, dir) = try await Self.setup()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            await d.adoptRunning()
            #expect(await d.registry.find(rec.id)?.state == .stopped)
            await d.adoptRunning()   // a second start before anyone was asked
            let left = RunningJournal.takeCrashed(in: d.runningJournalDir)
            #expect(left == [Self.entry(rec)])
            #expect(await d.crashedToOffer(left, since: Date()).map(\.name) == ["left"])
            // Nothing else in there: every journal was merged.
            let files = try FileManager.default.contentsOfDirectory(atPath: d.runningJournalDir.path)
            #expect(!files.contains { $0.hasPrefix("running-") }, "\(files)")
            await d.shutdown()
        }

        @Test("a stop that was cut short is no crash: nothing offered for it, an earlier crash still is")
        func stopCutShort() async throws {
            let (d, rec, dir) = try await Self.setup()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let earlier = RunningJournal.Entry(profileID: UUID(), name: "earlier")
            RunningJournal.write([earlier], in: d.runningJournalDir)
            // Asked to stop, then killed with "left" still recorded running.
            d.noteStopAsked()
            await d.adoptRunning()
            #expect(await d.registry.find(rec.id)?.state == .stopped)
            #expect(RunningJournal.takeCrashed(in: d.runningJournalDir) == [earlier])
            // The note is for that stop only: a crash after it is one.
            #expect(!d.wasStopAsked())
            try await d.registerForTesting(rec)
            await d.adoptRunning()
            #expect(RunningJournal.takeCrashed(in: d.runningJournalDir) == [Self.entry(rec)])
            await d.shutdown()
            #expect(d.wasStopAsked(), "every stop says so, before it ends anything")
        }

        @Test("cluster machines, sign-in machines and rescues aren't offered")
        func onlyWorkspaces() {
            var r = RepairMarksTests.stopped()
            #expect(Daemon.crashEntry(r) != nil)
            r.registration = true
            #expect(Daemon.crashEntry(r) == nil)
            r.registration = nil; r.rescueFor = UUID().uuidString
            #expect(Daemon.crashEntry(r) == nil)
        }

        @Test("one started since, under way, or deleted isn't offered")
        func stillWorthOffering() async throws {
            let (d, rec, dir) = try await Self.setup()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            await d.adoptRunning()
            let list = [Self.entry(rec)], now = Date()
            #expect(await d.crashedToOffer(list, since: now).count == 1)
            #expect(await d.crashedToOffer(list, since: now.addingTimeInterval(-7200)).isEmpty, "booted after the crash was noted")
            await d.markStartingForTesting(rec.id, true)
            #expect(await d.crashedToOffer(list, since: now).isEmpty)
            await d.markStartingForTesting(rec.id, false)
            #expect(await d.crashedToOffer([.init(profileID: UUID(), name: "gone")], since: now).isEmpty)
            await d.shutdown()
        }

        @Test("asked once a client is there, in macOS's words; a client that leaves is asked again, Not Now ends it")
        func askedThroughTheClient() async throws {
            let (d, rec, dir) = try await Self.setup()
            defer { try? FileManager.default.removeItem(atPath: dir); PendingPromptBroker.resetFatClientContact() }
            await d.adoptRunning()
            PendingPromptBroker.resetFatClientContact()
            let offer = Task { await d.offerCrashRestore(every: .milliseconds(20)) }
            try await Task.sleep(nanoseconds: 200_000_000)
            let title = "Bromure quit unexpectedly"
            #expect(!PendingPromptBroker.shared.pendingList().contains { $0["title"] as? String == title }, "nobody to ask yet")
            let crashed = RunningJournal.crashedURL(in: d.runningJournalDir).path
            #expect(FileManager.default.fileExists(atPath: crashed), "kept meanwhile")

            PendingPromptBroker.recordFatClientContact()
            let first = try #require(await Self.pending(title))
            #expect(first["buttons"] as? [String] == ["Restore Workspaces", "Not Now"])
            #expect((first["message"] as? String)?.hasPrefix("These workspaces were running: left.") == true)
            // The client goes: the offer is put back.
            PendingPromptBroker.resetFatClientContact()
            for _ in 0..<300 where !FileManager.default.fileExists(atPath: crashed) { try await Task.sleep(nanoseconds: 10_000_000) }
            #expect(FileManager.default.fileExists(atPath: crashed))

            PendingPromptBroker.recordFatClientContact()
            let again = try #require(await Self.pending(title))
            #expect(again["id"] as? String != first["id"] as? String)
            #expect(PendingPromptBroker.shared.answer(id: again["id"] as? String ?? "", choice: 1))
            await offer.value
            #expect(!FileManager.default.fileExists(atPath: crashed), "declined: never again")
            #expect(await d.registry.find(rec.id)?.state == .stopped)
            await d.shutdown()
        }

        @Test("Restore Workspaces starts each one, unattended; the client is told what didn't start")
        func restoreStartsThem() async throws {
            let (d, rec, dir) = try await Self.setup()
            let stores = SessionStores.shared, host = LinuxSessionHost.shared
            defer {
                SessionStores.shared = stores; LinuxSessionHost.shared = host
                Daemon.launchHookForTesting.withLockedValue { $0 = nil }
                try? FileManager.default.removeItem(atPath: dir)
            }
            await d.adoptRunning()
            let mine = SessionStores(stateDir: dir + "/state")
            SessionStores.shared = mine
            let myHost = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            LinuxSessionHost.shared = myHost
            mine.engine = AgentSessionEngine(store: mine.sessions, delegate: myHost)
            // The launch is reached, and fails there: nothing boots here.
            let launched = NIOLockedValueBox(0)
            Daemon.launchHookForTesting.withLockedValue { $0 = { _ in
                launched.withLockedValue { $0 += 1 }
                throw CancellationError()
            } }
            await d.restoreCrashed([Self.entry(rec)])
            #expect(launched.withLockedValue { $0 } == 1)
            let told = try #require(await Self.pending("Some workspaces didn't start again"))
            #expect((told["message"] as? String)?.hasPrefix("left: ") == true)
            #expect(PendingPromptBroker.shared.answer(id: told["id"] as? String ?? "", choice: 0))
            await d.shutdown()
        }

        @Test("the sessions resumed are those open in a tab, in the tabs' order")
        func sessionsInTabOrder() {
            let pid = UUID()
            func s(_ window: Int?, alive: Bool? = nil, archived: Bool = false, _ p: UUID? = nil) -> AgentSession {
                var s = AgentSession(profileID: p ?? pid, tool: .claude, title: "t", cwd: "/w")
                s.windowIndex = window
                s.agentAlive = alive
                if archived { s.archivedAt = Date() }
                return s
            }
            let third = s(3), first = s(1, alive: true)
            let all = [third, first, s(nil), s(2, alive: false), s(4, archived: true), s(1, UUID())]
            #expect(Daemon.sessionsToRestore(in: pid, all) == [first.id, third.id])
        }

        @Test("the watchdog's question says what each answer does, to every client")
        func watchdogExplains() {
            let (_, message, buttons) = Daemon.watchdogQuestion("left", signals: [])
            #expect(message.contains("Keep quarantined resumes the VM with its network still cut"))
            #expect(buttons.count == 3)
        }

        // MARK: Consents (macOS: EverywherePromptTests)

        @Test("a consent asked with no client waits for one that attaches before its deadline")
        func consentReachesLateClient() async throws {
            PendingPromptBroker.resetFatClientContact()
            let pid = UUID(), title = "late-\(UUID())"
            let asked = Task {
                await ConsentPrompt.choose(profileID: pid, title: title, message: "write?",
                                           choices: ["Allow once", "Don't allow"], denyIndex: 1, timeout: 30)
            }
            let p = try #require(await Self.pending(title))
            #expect(PendingPromptBroker.shared.answer(id: p["id"] as? String ?? "", choice: 0))
            #expect(await asked.value == 0)
            #expect(!PendingPromptBroker.shared.pendingList().contains { $0["title"] as? String == title })
        }

        @Test("nobody by the deadline is a denial, and the prompt leaves /state")
        func consentTimesOut() async {
            PendingPromptBroker.resetFatClientContact()
            let title = "nobody-\(UUID())"
            let r = await ConsentPrompt.choose(profileID: UUID(), title: title, message: "write?",
                                               choices: ["Don't allow", "Allow once"], denyIndex: 0, timeout: 1)
            #expect(r == nil)
            #expect(!PendingPromptBroker.shared.pendingList().contains { $0["title"] as? String == title })
        }
    }
}
