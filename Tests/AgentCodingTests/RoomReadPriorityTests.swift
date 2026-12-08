import Foundation
import SwiftUI
import Testing
@testable import bromure_ac

// Board task: a room's Switchboard transcript took far longer to load over a
// fat client than any other chat. Every chat in the room (members on other
// pages too) read at the user's priority on the one bulk connection, each
// with a backfill of up to 12 MB. Now the Switchboard reads first, cells on
// show follow once it has its conversation, and the rest stay in the
// background; only the Switchboard and a zoomed cell backfill.

/// A chat source whose reads wait until `open`, then find no transcript.
@MainActor
private final class GatedProvider: BeautifiedTranscriptProvider {
    let accent = Color.accentColor
    var open = false
    func activeTabIndex() -> Int? { 0 }
    func execGuest(_ command: String, timeout: Int) async -> String? {
        while !open {
            do { try await Task.sleep(nanoseconds: 5_000_000) } catch { return nil }
        }
        return ""
    }
    func isWorking() -> Bool { false }
    func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { nil }
}

@MainActor
private final class LiveRoomBackend: RoomStageBackend {
    let roomStore: AgentRoomStore
    var roomSessions: [AgentSession] = []
    var providers: [UUID: GatedProvider] = [:]
    init(store: AgentRoomStore) { roomStore = store }
    func chatKey(for s: AgentSession) -> String? { s.id.uuidString }
    func makeChat(for s: AgentSession) -> BeautifiedSessionModel? {
        let p = GatedProvider()
        providers[s.id] = p
        return BeautifiedSessionModel(provider: p)
    }
    func startSwitchboard(_ room: AgentRoom) {}
    func setLayout(_ room: UUID, _ layout: String) {}
    func wake(_ s: AgentSession, with text: String) {}
    func restingTranscript(for s: AgentSession, ended: Bool) async -> Data? { nil }
    func peerMentions(for s: AgentSession) -> [PeerMention] { [] }
    func assignNickname(_ id: UUID, _ nick: String) {}
}

@Suite("Room read priority")
@MainActor
struct RoomReadPriorityTests {

    @Test("the Switchboard reads first; cells on show follow; other pages stay in the background")
    func switchboardFirst() async throws {
        let store = AgentRoomStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("rooms-\(UUID().uuidString).json"))
        let room = store.create(name: "R")
        store.setLayout(room.id, "2x1")
        let ws = UUID()
        func member(_ t: String, _ dt: TimeInterval) -> AgentSession {
            var s = AgentSession(profileID: ws, tool: .claude, title: t)
            s.roomID = room.id
            s.createdAt = Date(timeIntervalSince1970: 1_000_000 + dt)
            return s
        }
        let a = member("a", 0), b = member("b", 10), d = member("d", 20)
        var sb = member("switchboard", 30)
        sb.role = AgentSession.switchboardRole
        let backend = LiveRoomBackend(store: store)
        backend.roomSessions = [a, b, d, sb]
        let c = RoomStageController(roomID: room.id, backend: backend, listModel: SessionListModel())
        defer { c.stop() }

        #expect(c.models.count == 4)
        // Opening: only the Switchboard reads at the user's priority.
        #expect(c.models[sb.id]?.background == false)
        for id in [a.id, b.id, d.id] { #expect(c.models[id]?.background == true) }
        // Only the Switchboard tops its history up.
        #expect(c.models[sb.id]?.continuityBackfill == true)
        for id in [a.id, b.id, d.id] { #expect(c.models[id]?.continuityBackfill == false) }

        // Its first read lands: the cells on show (page 0) follow, not page 1.
        backend.providers[sb.id]?.open = true
        try await Self.until { c.models[sb.id]?.loading == false }
        c.refresh()
        #expect(c.models[a.id]?.background == false)
        #expect(c.models[b.id]?.background == false)
        #expect(c.models[d.id]?.background == true)

        // Another page: its cell reads now, the old page's go background.
        c.show(page: 1)
        #expect(c.models[d.id]?.background == false)
        #expect(c.models[a.id]?.background == true)

        // Zoomed: that cell alone, with its backfill.
        c.zoomedID = d.id
        #expect(c.models[d.id]?.continuityBackfill == true)
        c.zoomedID = nil
        #expect(c.models[d.id]?.continuityBackfill == false)

        // The Switchboard folded away: it gives way too.
        c.switchboardOnScreen = false
        #expect(c.models[sb.id]?.background == true)
        #expect(c.models[d.id]?.background == false)
    }

    @Test("cells wait for the Switchboard only for a head start, and not at all when it isn't shown")
    func headStartIsBounded() {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let stage = (try? String(contentsOf: top.appendingPathComponent("Sources/AgentCoding/RoomStage.swift"), encoding: .utf8)) ?? ""
        #expect(RoomStageController.switchboardHeadStart > 0 && RoomStageController.switchboardHeadStart <= 20)
        #expect(stage.contains("if switchboardOnScreen, let sb, models[sb]?.loading == true,"))
        // The priority is set before a chat's first read goes out.
        #expect(stage.contains("applyReadPriority(id, m)\n            m.start()"))
    }

    private static func until(_ cond: @MainActor () -> Bool, timeout: TimeInterval = 5) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            guard Date() < end else { Issue.record("timed out"); return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
