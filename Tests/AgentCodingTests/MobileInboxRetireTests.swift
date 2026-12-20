import Foundation
import Testing
@testable import bromure_ac

/// Finding CWE-401, "Mobile inbox navigation callbacks retain departed
/// hosts and keep fetching transcripts": the iOS inbox registry dropped an
/// entry only once its (weak) controller was freed, but the screens' routes
/// captured the view -- and its controller -- so it never was. Leaving a
/// host stopped the controller, not the inbox: its 15 s rereads went on
/// downloading whole transcripts, one more inbox per visit.
@MainActor
@Suite("An inbox ends with its mirror")
struct MobileInboxRetireTests {
    private static func src(_ path: String) throws -> String {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: top.appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the finding: an inbox whose mirror stopped reads nothing more through it")
    func stoppedMirrorIsNotRead() async {
        let c = RemoteHostController(host: RemoteHost(name: "t", address: "127.0.0.1", port: 1, user: "nobody"))
        let source = RemoteInboxHost(controller: c, openChat: { _ in }, openTask: { _ in })
        #expect(!c.isStopped)
        c.stop()
        #expect(c.isStopped)
        let s = AgentSession(profileID: UUID(), tool: .claude, title: "t")
        #expect(await source.inboxTranscript(s).isEmpty)
        #expect(await source.inboxScreen(s) == nil)
        #expect(source.inboxSessions.isEmpty)
    }

    @Test("leaving a host retires its inbox; the screens' routes hold bindings, not the view")
    func wiring() throws {
        let store = try Self.src("ios/BromureRemote/Sources/BromureRemote/BromureRemoteApp.swift")
        #expect(store.contains("if let c = map.removeValue(forKey: host.id) { retire(c) }"))
        #expect(store.contains("if leftWhileClaimed.remove(hostID) != nil, let c = map.removeValue(forKey: hostID) {"))
        #expect(store.contains("c.stop()\n        MobileInbox.retire(c)"))
        #expect(!store.contains("map.removeValue(forKey: host.id)?.stop()"))
        let inbox = try Self.src("ios/BromureRemote/Sources/BromureRemote/MobileInbox.swift")
        #expect(inbox.contains("static func retire(_ c: RemoteHostController)"))
        #expect(inbox.contains("i.model.stop()"))
        let pad = try Self.src("ios/BromureRemote/Sources/BromureRemote/PadHostMirror.swift")
        #expect(pad.contains("inbox.openSession = { selection.wrappedValue = .session($0) }"))
        #expect(!pad.contains("inbox.openSession = { selection = "))
        let phone = try Self.src("ios/BromureRemote/Sources/BromureRemote/HostMirrorScreen.swift")
        #expect(phone.contains("let board = $openBoard, session = $openSessionID"))
        #expect(!phone.contains("inbox.openTasks = { openBoard = .coding }"))
        // The Mac's mirror window stops its inbox when it closes.
        let mac = try Self.src("Sources/AgentCoding/FatClientController.swift")
        #expect(mac.contains("controller.stop()\n        inbox.stop()"))
    }
}
