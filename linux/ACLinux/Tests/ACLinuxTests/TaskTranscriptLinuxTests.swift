import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// The session host's reads of a finished task's transcript (main's
    /// ACAppDelegate.fetchTaskTranscriptRaw): what the Done archive keeps is
    /// read first forever after, so it must be the task's own conversation,
    /// whole.
    @Suite("A task's transcript, as the Done archive reads it", .serialized)
    @MainActor
    struct TaskTranscriptLinuxTests {
        static let mine = "11111111-2222-4333-8444-555555555555"
        static let theirs = "66666666-7777-4888-9999-000000000000"

        static func rec(_ n: Int, _ conversation: String, pad: Int = 0) -> String {
            #"{"type":"user","uuid":"u\#(n)","sessionId":"\#(conversation)","timestamp":"2026-11-10T10:00:\#(String(format: "%02d", n % 60)).000Z","message":{"role":"user","content":"m\#(n) \#(String(repeating: "x", count: pad))"}}"# + "\n"
        }

        final class Guest {
            var asked: [String] = []
            var answer: (String) -> String? = { _ in nil }
        }

        /// A host over a stand-in guest, and a Claude task on wt/fix-x with
        /// its own session (whose conversation is `id`, when known).
        static func with(conversation id: String?,
                         _ body: (LinuxSessionHost, SessionStores, CodingTask, Guest) async throws -> Void) async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let prior = SessionStores.shared
            let stores = SessionStores(stateDir: dir + "/stores")
            SessionStores.shared = stores
            defer { SessionStores.shared = prior }
            stores.engine = AgentSessionEngine(store: stores.sessions, delegate: nil)
            let archive = TaskTranscriptArchive.directoryOverride
            TaskTranscriptArchive.directoryOverride = URL(fileURLWithPath: dir + "/archive")
            defer { TaskTranscriptArchive.directoryOverride = archive }

            let pid = UUID()
            var s = AgentSession(profileID: pid, tool: .claude, title: "t", cwd: "~", windowIndex: 1)
            s.agentTranscriptID = id
            s.worktreeBranch = "wt/fix-x"
            stores.sessions.upsert(s)
            defer { stores.engine?.transcripts.remove(s.id) }
            var task = CodingTask(title: "Fix x", profileID: pid)
            task.branchSlug = "fix-x"
            task.sessionID = s.id
            stores.codingTasks.upsert(task)

            let host = LinuxSessionHost(daemon: d, stateDir: dir + "/state")
            let guest = Guest()
            host.guestExecForTesting = { cmd in
                guest.asked.append(cmd)
                guard let out = guest.answer(cmd) else { throw CancellationError() }
                return out
            }
            try await body(host, stores, task, guest)
            await d.shutdown()
        }

        @Test func theArchiveTakesTheTasksOwnConversationByItsID() async throws {
            try await Self.with(conversation: Self.mine) { host, _, task, guest in
                guest.answer = { $0.contains(Self.mine) ? Self.rec(1, Self.mine) : Self.rec(1, Self.theirs) }
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == Self.rec(1, Self.mine))
                #expect(guest.asked.count == 1)
                // Its own file gone: never the worktree's newest instead.
                guest.answer = { $0.contains(Self.mine) ? "" : Self.rec(1, Self.theirs) }
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == nil)
                #expect(guest.asked.allSatisfy { $0.contains(Self.mine) })
            }
        }

        @Test func aReadByBranchIsNotAnotherSessionsConversation() async throws {
            try await Self.with(conversation: nil) { host, stores, task, guest in
                guest.answer = { _ in Self.rec(1, Self.theirs) }
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == Self.rec(1, Self.theirs))
                var other = AgentSession(profileID: task.profileID, tool: .claude, title: "o", cwd: "~", windowIndex: 2)
                other.agentTranscriptID = Self.theirs
                stores.sessions.upsert(other)
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == nil)
            }
        }

        @Test func onDemandTheSessionsCopyAnswersBeforeTheGuestAndTheArchiveBeforeBoth() async throws {
            try await Self.with(conversation: Self.mine) { host, stores, task, guest in
                let copy = Self.rec(7, Self.mine), whole = Self.rec(1, Self.mine) + copy
                stores.engine?.transcripts.save(try #require(task.sessionID), Data(copy.utf8))
                guest.answer = { _ in whole }
                #expect(await host.fetchTaskTranscriptRaw(task) == copy)
                #expect(guest.asked.isEmpty)
                // The archive itself: the whole file, not the tail-seeded copy.
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == whole)
                // The workspace is off and has no home image: the copy.
                guest.answer = { _ in nil }
                #expect(await host.fetchTaskTranscriptRaw(task, forArchive: true) == copy)
                TaskTranscriptArchive.save("archived\n", taskID: task.id)
                #expect(await host.fetchTaskTranscriptRaw(task) == "archived\n")
            }
        }

        @Test func aReadThatStoppedAtItsCapIsReadOnToTheEnd() async throws {
            try await Self.with(conversation: Self.mine) { host, stores, task, guest in
                // 28 MB: past the 25 MB cap, two chunks of the re-read.
                let file = Data((1...28).map { Self.rec($0, Self.mine, pad: 1_000_000) }.joined().utf8)
                let head = String(decoding: file.prefix(TaskTranscriptArchive.fullReadCap), as: UTF8.self)
                stores.engine?.transcripts.save(try #require(task.sessionID),
                                                Data((Self.rec(28, Self.mine, pad: 1_000_000) + Self.rec(29, Self.mine)).utf8))
                let chunk = TaskTranscriptArchive.wholeReadChunk
                guest.answer = { cmd in
                    guard cmd.contains(Self.mine) else { return nil }
                    guard cmd.contains("base64") else { return head }
                    let from = cmd.contains("tail -c +1 ") ? 0 : chunk
                    return file.dropFirst(from).prefix(chunk).base64EncodedString()
                }
                let kept = try #require(await host.fetchTaskTranscriptRaw(task, forArchive: true))
                #expect(guest.asked.count == 3)
                for n in [1, 26, 28, 29] {
                    #expect(kept.components(separatedBy: #""uuid":"u\#(n)""#).count == 2, "record \(n)")
                }
            }
        }
    }
}
