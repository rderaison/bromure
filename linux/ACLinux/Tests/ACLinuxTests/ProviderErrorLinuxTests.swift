import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// An agent its provider stopped: macOS's chat view tells the store
    /// (failureChanged); on a server the host's scan of the tab does.
    @Suite("A provider's failure reaches the session list", .serialized)
    @MainActor
    struct ProviderErrorLinuxTests {
        static let banner = "⎿ You've hit your usage limit · resets 5pm (America/New_York)\n"
        static let ask = #"{"type":"user","uuid":"u1","timestamp":"2026-12-30T10:00:00.000Z","message":{"role":"user","content":"go on"}}"# + "\n"
        static func says(_ t: String) -> String {
            #"{"type":"assistant","uuid":"a1","timestamp":"2026-12-30T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(t)"}]}}"# + "\n"
        }

        /// The guest: a screen, and the transcript its agent recorded (nil: none).
        final class Guest {
            var screen = "", stamp = "1-1-1", tail: String? = "", down = false
            var reads: [String] = []
            func answer(_ cmd: String) throws -> String {
                if down { throw CancellationError() }
                if cmd.contains("capture-pane") { return screen }
                reads.append(cmd)
                guard let tail else { return "" }
                return "STAMP \(stamp)\n" + (cmd.contains("= '\(stamp)'") ? "" : tail)
            }
        }

        static func with(_ body: @MainActor (LinuxSessionHost, AgentSessionStore, UUID, Guest) async throws -> Void) async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = SessionStores.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            SessionStores.shared = stores
            defer { SessionStores.shared = prior }
            let s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "~", windowIndex: 1)
            stores.sessions.upsert(s)
            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            let guest = Guest()
            host.guestExecForTesting = { cmd in try guest.answer(cmd) }
            try await body(host, stores.sessions, s.id, guest)
            await d.shutdown()
        }

        @Test func aUsageLimitShowsAndGoesWithTheBanner() async throws {
            try await Self.with { host, store, id, guest in
                @MainActor func scan() async -> String? {
                    if let s = store.session(id) { await host.scanSession(s, in: store) }
                    return store.session(id)?.providerError
                }
                guest.screen = "> \n"; guest.tail = Self.ask
                #expect(await scan() == nil)
                #expect(guest.reads.isEmpty, "nothing to weigh: the transcript isn't read")
                guest.screen = Self.banner
                #expect(await scan() == "quota")
                #expect(await scan() == "quota")
                #expect(guest.reads.last?.contains("= '1-1-1'") == true, "read again only once it changed")
                // The guest doesn't answer: the last verdict stands.
                guest.down = true
                #expect(await scan() == "quota")
                guest.down = false
                guest.screen = "> \n"; guest.stamp = "1-2-2"; guest.tail = Self.ask + Self.says("Done.")
                #expect(await scan() == nil)
                let n = guest.reads.count
                #expect(await scan() == nil)
                #expect(guest.reads.count == n)
            }
        }

        @Test func wordsTheAgentPrintedAreNoFailure() async throws {
            try await Self.with { host, store, id, guest in
                let s = try #require(store.session(id))
                guest.screen = Self.banner
                guest.tail = Self.ask + Self.says("You've hit your usage limit · resets 5pm (America/New_York)")
                await host.scanSession(s, in: store)
                #expect(store.session(id)?.providerError == nil)
                // No transcript, and its hooks say it's working: not believed.
                guest.tail = nil
                host.setTabAgentStatus(s.profileID, index: 1, .working)
                await host.scanSession(s, in: store)
                #expect(store.session(id)?.providerError == nil)
            }
        }

        /// The real command, in a shell: the pinned file, its stamp, its tail.
        @Test func theReadCommandReadsThePinnedTranscriptOnce() throws {
            let home = NSTemporaryDirectory() + "failure-read-" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: home + "/.bromure", withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: home) }
            try Self.ask.write(toFile: home + "/t.jsonl", atomically: true, encoding: .utf8)
            let boot = (try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try "\(home)/t.jsonl\n%7 \(boot)\n".write(toFile: home + "/.bromure/transcript-1.path", atomically: true, encoding: .utf8)
            func run(_ known: String?) throws -> String {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: "/bin/bash")
                p.arguments = ["-c", "tmux() { echo %7; }; " + LinuxSessionHost.failureReadCommand(window: 1, known: known)]
                p.environment = ["HOME": home, "PATH": "/usr/bin:/bin"]
                p.standardOutput = out
                try p.run()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return String(decoding: data, as: UTF8.self)
            }
            let first = try #require(LinuxSessionHost.parseFailureRead(try run(nil)))
            #expect(first.tail == Data(Self.ask.utf8))
            let again = try #require(LinuxSessionHost.parseFailureRead(try run(first.stamp)))
            #expect(again.stamp == first.stamp && again.tail == nil)
            // A stamp that isn't one never reaches the shell.
            #expect(!LinuxSessionHost.failureReadCommand(window: 1, known: "'; id; '").contains("id;"))
            #expect(LinuxSessionHost.parseFailureRead("STAMP $(id)\nx") == nil)
        }
    }
}
