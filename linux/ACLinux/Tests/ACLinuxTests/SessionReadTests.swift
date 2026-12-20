import Foundation
import Testing
@testable import ACLinux

extension DaemonGlobalSuites {
    /// `POST /agent-sessions/<id>/read {seen?}` (macOS: markSessionRead): a
    /// session's replies are read up to what the client's screen showed, never
    /// past what it has; an unknown session is a 400.
    @Suite("Agent session read", .serialized)
    struct SessionReadTests {
        @Test func aReadMarksUpToWhatWasSeen() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (prior, sid): (SessionStores?, UUID) = await MainActor.run {
                let prior = SessionStores.shared
                let stores = SessionStores(stateDir: dir + "/stores")
                stores.engine = AgentSessionEngine(store: stores.sessions, delegate: nil)
                SessionStores.shared = stores
                var s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "~")
                s.replies = 5
                stores.sessions.upsert(s)
                return (prior, s.id)
            }
            func read() async -> Int? { await MainActor.run { SessionStores.shared?.sessions.session(sid)?.readReplies } }
            #expect(await d.agentSessionCommand(sid, "read", .object(["seen": .number(3)])).status == 200)
            #expect(await read() == 3)
            #expect(await d.agentSessionCommand(sid, "read", .object(["seen": .number(9)])).status == 200)
            #expect(await read() == 5, "never past its replies")
            #expect(await d.agentSessionCommand(UUID(), "read", .object([:])).status == 400)
            await MainActor.run { SessionStores.shared = prior }
            await d.shutdown()
        }

        /// `send-status {op}` (macOS: onAgentSessionCommand's): a send the
        /// endpoint answered "pending" is looked up by its id; one it doesn't
        /// know is a 400, and a pending reply is 202 (accepted, not done).
        @Test func sendStatusAnswersForAKnownSendOnly() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (prior, sid): (SessionStores?, UUID) = await MainActor.run {
                let prior = SessionStores.shared
                let stores = SessionStores(stateDir: dir + "/stores")
                let engine = AgentSessionEngine(store: stores.sessions, delegate: nil)
                stores.engine = engine
                stores.switchboardEngine = SwitchboardEngine(sessions: stores.sessions, sessionEngine: engine, delegate: nil)
                SessionStores.shared = stores
                let s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "~")
                stores.sessions.upsert(s)
                return (prior, s.id)
            }
            let r = await d.agentSessionCommand(sid, "send-status", .object(["op": .string(UUID().uuidString)]))
            #expect(r.status == 400 && r.body["error"]?.stringValue == "unknown send", "\(r.body)")
            #expect(await d.agentSessionCommand(sid, "send-status", .object([:])).status == 400)
            #expect(SwitchboardEngine.httpStatus(SwitchboardEngine.endpointReply(.pending, op: UUID())) == 202)
            #expect(ControlServer.httpStatusText(202) == "Accepted")
            await MainActor.run { SessionStores.shared = prior }
            await d.shutdown()
        }

        /// `GET …/transcript-tail` (a slow client's first look): the last
        /// page, whole lines, with the whole one's size; `…/transcript` the
        /// whole without one; 404 when there's none, 400 on a bad id.
        @Test func aTranscriptsTailIsItsLastPageWithTheWholeSize() async throws {
            let (d, _, dir) = try await DaemonRepairGateTests.daemon()
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let (prior, sid): (SessionStores?, UUID) = await MainActor.run {
                let prior = SessionStores.shared
                let stores = SessionStores(stateDir: dir + "/stores")
                stores.engine = AgentSessionEngine(store: stores.sessions, delegate: nil)
                SessionStores.shared = stores
                let s = AgentSession(profileID: UUID(), tool: .claude, title: "t", cwd: "~")
                stores.sessions.upsert(s)
                return (prior, s.id)
            }
            func get(_ id: String, _ what: String) async -> ControlResponse {
                await d.handle(ControlRequest(method: "GET", path: "/agent-sessions/\(id)/\(what)", body: .object([:])))
            }
            #expect(await get(sid.uuidString, "transcript-tail").status == 404, "none yet")
            #expect(await get("nonsense", "transcript-tail").status == 400)
            let pad = String(repeating: "x", count: 500)
            SessionTranscriptCache.shared.save(sid, Data((0..<1_000).map {
                #"{"type":"user","uuid":"u\#($0)","message":{"role":"user","content":"\#(pad)"}}"# + "\n"
            }.joined().utf8))
            defer { SessionTranscriptCache.shared.remove(sid) }
            let whole = try #require(SessionTranscriptCache.shared.load(sid))
            #expect(whole.count > 2 * SessionTranscriptCache.tailBytes)
            let tail = await get(sid.uuidString, "transcript-tail")
            let page = try #require(tail.body["transcript"]?.stringValue.flatMap { Data(base64Encoded: $0) })
            #expect(tail.status == 200 && tail.body["size"]?.numberValue == Double(whole.count))
            #expect(page.count <= SessionTranscriptCache.tailBytes && page.count > SessionTranscriptCache.tailBytes - 1_000)
            #expect(whole.suffix(page.count) == page && page.first == UInt8(ascii: "{"))
            let full = await get(sid.uuidString, "transcript")
            #expect(full.body["transcript"]?.stringValue.flatMap { Data(base64Encoded: $0) } == whole)
            #expect(full.body["size"] == nil)
            await MainActor.run { SessionStores.shared = prior }
            await d.shutdown()
        }
    }
}
