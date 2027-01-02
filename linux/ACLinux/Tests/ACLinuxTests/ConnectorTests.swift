import Foundation
import Testing
@testable import ACLinux

/// A connector machine whose relay answers from a script, and what it was asked.
@MainActor
final class RelayHost: InertKubeHost {
    var replies: [String: String] = [:]
    var asked: [String] = []
    override func guestExec(profileID: ACLinux.Profile.ID, command: String, timeout: Int) async throws -> String {
        asked.append(command)
        for (verb, reply) in replies where command.contains(verb) { return reply }
        return ""
    }
}

/// `bromure-ac connector`: the steps of macOS's connector window, over the
/// shared engine.
@Suite("Messaging connector setup")
@MainActor
struct ConnectorTests {
    struct Rig {
        let engine: KubeClusterEngine, host: RelayHost, store: KubeClusterStore, dir: String
    }

    func rig(running: Bool = true) throws -> Rig {
        let dir = try shortTempDir()
        let store = KubeClusterStore(fileURL: URL(fileURLWithPath: dir + "/clusters.json"))
        let host = RelayHost()
        let engine = KubeClusterEngine(host: host, store: store, rootDirectory: URL(fileURLWithPath: dir, isDirectory: true))
        let c = MessagingConnector()
        store.upsert(c)
        store.setStatus(c.id) { $0.phase = running ? .running : .stopped }
        return Rig(engine: engine, host: host, store: store, dir: dir)
    }

    func ask(_ r: Rig, _ action: String, _ body: JSONValue = [:]) async -> ControlResponse {
        await Daemon.connectorCommand(action, body, engine: r.engine)
    }

    @Test func withoutAConnectorStatusSaysSoAndTheRestNamesCreate() async throws {
        let r = try rig(); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        r.store.removeConnector(try #require(r.store.connector).id)
        #expect(await ask(r, "status").body["exists"] == .bool(false))
        let refused = await ask(r, "signal-link")
        #expect(refused.status == 404 && refused.body["error"]?.stringValue?.contains("connector create") == true)
        #expect(r.store.connector == nil, "only create makes one")
    }

    @Test func aStoppedConnectorIsNotTalkedTo() async throws {
        let r = try rig(running: false); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        for action in ["signal-link", "whatsapp-pair", "slack-setup", "send", "disconnect"] {
            #expect(await ask(r, action, ["phone": "+15551234567"]).status == 409, "\(action)")
        }
        #expect(r.host.asked.isEmpty)
        #expect(await ask(r, "autostart", ["on": false]).status == 200)
        #expect(r.store.connector?.autoStart == false)
    }

    @Test func signalLinksToNoteToSelfOnceTheAccountShowsUp() async throws {
        let r = try rig(); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        r.host.replies = ["service signal on": "up", "signal-link": #"{"status":200,"result":{"device_link_uri":"sgnl://linkdevice?uuid=x"}}"#,
                          "signal-accounts": #"{"status":200,"result":[]}"#]
        #expect(await ask(r, "signal-link").body["uri"]?.stringValue == "sgnl://linkdevice?uuid=x")
        #expect(await ask(r, "signal-finish").body["connected"] == .bool(false), "not scanned yet")
        #expect(r.store.connector?.signal == nil)
        r.host.replies["signal-accounts"] = #"{"status":200,"result":["+15551234567"]}"#
        #expect(await ask(r, "signal-finish").body["connected"] == .bool(true))
        #expect(r.store.connector?.signal?.mode == .linked && r.store.connector?.signal?.allowed == ["+15551234567"])
    }

    @Test func signalsOwnNumberAnswersTheUsersOnly() async throws {
        let r = try rig(); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        r.host.replies = ["service signal on": "up", "signal-register": #"{"status":402,"result":{"error":"Captcha required"}}"#,
                          "signal-verify": #"{"status":201}"#]
        let asked = await ask(r, "signal-register", ["number": "+1 555 123 4567"])
        #expect(asked.status == 400 && asked.body["captchaRequired"] == .bool(true))
        #expect(await ask(r, "signal-verify", ["number": "+15551234567", "code": "123-456"]).status == 400, "the user's number is required")
        #expect(r.store.connector?.signal == nil)
        #expect(await ask(r, "signal-verify", ["number": "+15551234567", "code": "123-456", "user": "+1 555 765 4321"]).status == 200)
        #expect(r.host.asked.contains { $0.contains("123456") })
        #expect(r.store.connector?.signal?.mode == .ownNumber && r.store.connector?.signal?.allowed == ["+15557654321"])
    }

    @Test func whatsappsModeFollowsTheUsersNumber() async throws {
        let r = try rig(); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        r.host.replies = ["service whatsapp on": "up", "wa-pair": #"{"status":200,"result":{"results":{"pair_code":"ABCD-1234"}}}"#,
                          "wa-status": #"{"status":200,"result":{"is_logged_in":true,"jid":"15551234567@s.whatsapp.net"}}"#]
        #expect(await ask(r, "whatsapp-pair", ["phone": "nope"]).status == 400)
        #expect(await ask(r, "whatsapp-pair", ["phone": "+15551234567"]).body["code"]?.stringValue == "ABCD-1234")
        // A mistyped number is refused, not taken for "the user's own account".
        #expect(await ask(r, "whatsapp-finish", ["user": "12"]).status == 400)
        #expect(r.store.connector?.whatsapp == nil)
        #expect(await ask(r, "whatsapp-finish", ["user": "+15557654321"]).body["connected"] == .bool(true))
        #expect(r.store.connector?.whatsapp?.mode == .ownNumber && r.store.connector?.whatsapp?.allowed == ["15557654321@s.whatsapp.net"])
        #expect(await ask(r, "whatsapp-finish").body["connected"] == .bool(true))
        #expect(r.store.connector?.whatsapp?.mode == .linked)
    }

    @Test func slackPairsOnlyOnceItsAppIsSetUp() async throws {
        let r = try rig(); defer { try? FileManager.default.removeItem(atPath: r.dir) }
        #expect(await ask(r, "slack-pair").status == 400)
        r.host.replies = ["mkdir -p": "ok", "slack-setup": #"{"ok":true,"team":"Acme","teamID":"T1","botUserID":"U1"}"#]
        #expect(await ask(r, "slack-setup", ["bot": "nope", "app": "xapp-1"]).status == 400)
        let set = await ask(r, "slack-setup", ["bot": "xoxb-secret", "app": "xapp-secret"])
        #expect(set.status == 200 && set.body["workspace"]?.stringValue == "Acme", "\(set.body)")
        #expect(!r.host.asked.contains { $0.contains("secret") }, "the tokens never ride a command line")
        let st = await ask(r, "status")
        #expect(!st.body.jsonText.contains("secret") && st.body["slackPairing"]?.stringValue == "none")
        #expect(await ask(r, "send", ["channel": "slack", "text": "hi"]).status == 400, "nobody is paired")
        #expect(await ask(r, "slack-pair").body["code"]?.stringValue?.count == 6)
        #expect(await ask(r, "status").body["slackPairing"]?.stringValue == "waiting")
    }

    @Test func aQRCodeIsAsTheStandardHasIt() throws {
        // Size, fixed patterns and limits (every version was read back with
        // ZXing when this was written).
        let m = try #require(TerminalQR.modules("sgnl://linkdevice?uuid=abc&pub_key=def"))
        #expect(m.count == 29 && m.allSatisfy { $0.count == 29 })
        #expect(m[0].prefix(8) == [true, true, true, true, true, true, true, false])
        #expect(m[29 - 8][8], "the dark module")
        #expect(TerminalQR.modules(String(repeating: "x", count: 858))?.count == 97)
        #expect(TerminalQR.modules(String(repeating: "x", count: 859)) == nil, "more than version 20 holds")
        let lines = try #require(TerminalQR.lines("hello"))
        #expect(lines.count == 15, "21 modules and the quiet zone, two to a line")
    }
}
