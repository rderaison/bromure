import Foundation
import Testing
@testable import bromure_ac

// The fat-client browser relay carries every agent of a workspace on ONE
// channel by rewriting JSON-RPC ids: each agent's request goes out with a
// channel-unique id, and the answer comes back to that agent with the id it
// used. Notifications pass through; an answer for an agent that left is
// dropped.

@Suite("Browser MCP relay id map")
struct BrowserMCPRelayTests {
    private final class Agent {}

    private func json(_ s: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]) ?? [:]
    }

    @Test("two agents with clashing ids get distinct channel ids and their own answers back")
    func interleave() {
        var map = BrowserMCPRelayIDMap()
        let a = ObjectIdentifier(Agent()), b = ObjectIdentifier(Agent())
        // Both agents start with id 1 (every MCP client does).
        let outA = map.outbound(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#, from: a)
        let outB = map.outbound(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#, from: b)
        let idA = json(outA)["id"] as? Int, idB = json(outB)["id"] as? Int
        #expect(idA != nil && idB != nil && idA != idB)
        #expect(json(outA)["method"] as? String == "initialize")
        #expect(map.pendingCount == 2)

        // Answers come back in any order; each lands with the agent's own id.
        let replyB = map.inbound(#"{"jsonrpc":"2.0","id":\#(idB!),"result":{"tools":[]}}"#)
        guard case .reply(let agentB, let lineB) = replyB else { Issue.record("expected a reply"); return }
        #expect(agentB == b)
        #expect(json(lineB)["id"] as? Int == 1)
        let replyA = map.inbound(#"{"jsonrpc":"2.0","id":\#(idA!),"result":{}}"#)
        guard case .reply(let agentA, let lineA) = replyA else { Issue.record("expected a reply"); return }
        #expect(agentA == a)
        #expect(json(lineA)["id"] as? Int == 1)
        #expect(map.pendingCount == 0)
    }

    @Test("string ids survive the round trip")
    func stringIDs() {
        var map = BrowserMCPRelayIDMap()
        let a = ObjectIdentifier(Agent())
        let out = map.outbound(#"{"jsonrpc":"2.0","id":"req-7","method":"ping"}"#, from: a)
        let mid = json(out)["id"] as? Int
        #expect(mid != nil)
        guard case .reply(_, let line) = map.inbound(#"{"jsonrpc":"2.0","id":\#(mid!),"result":{}}"#)
        else { Issue.record("expected a reply"); return }
        #expect(json(line)["id"] as? String == "req-7")
    }

    @Test("notifications pass through untouched; unknown or forgotten answers are stale")
    func notificationsAndStale() {
        var map = BrowserMCPRelayIDMap()
        let a = ObjectIdentifier(Agent())
        let note = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        #expect(map.outbound(note, from: a) == note)
        #expect(map.pendingCount == 0)
        #expect(map.inbound(note) == .notification)
        #expect(map.inbound(#"{"jsonrpc":"2.0","id":99,"result":{}}"#) == .stale)
        let out = map.outbound(#"{"jsonrpc":"2.0","id":3,"method":"tools/call"}"#, from: a)
        let mid = json(out)["id"] as? Int
        map.forget(agent: a)   // the agent's shim went away before the answer
        #expect(map.inbound(#"{"jsonrpc":"2.0","id":\#(mid!),"result":{}}"#) == .stale)
        #expect(map.inbound("not json") == .stale)
    }
}

/// Server report: unix sockets "->(none)" piling up while a fat client was
/// connected. The bridge lets go of a relay as it closes it, and the reader
/// that closes the fd held the relay weakly — so it never did.
@Suite("Browser MCP relay fd")
struct BrowserMCPRelayFDTests {
    private static func inode(_ fd: Int32) -> UInt64? {
        var st = stat()
        return fstat(fd, &st) == 0 ? UInt64(st.st_ino) : nil
    }

    @Test("a relay let go of as it's closed still closes its fd")
    @MainActor func closedRelayClosesFD() async {
        var sp: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0)
        defer { close(sp[1]) }
        let ino = Self.inode(sp[0])
        var mux: RelayMux? = RelayMux(remoteFd: sp[0], onDrop: {})
        mux?.close()
        mux = nil
        // The reader wakes on the shutdown, then closes on the main queue.
        var closed = false
        for _ in 0..<40 where !closed {
            try? await Task.sleep(nanoseconds: 50_000_000)
            closed = Self.inode(sp[0]) != ino
        }
        #expect(closed)
        _ = mux
    }
}

/// Every agent of a workspace shares the client's one channel, and it
/// answered line by line: while one agent's call waited for the browser (up
/// to 90 s), another's `initialize` got no answer and it went without its
/// browser tools.
@Suite("Browser MCP relay client")
struct BrowserMCPRelayPumpTests {
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock(); private var open = false; private var order: [Int] = []
        var isOpen: Bool { get { lock.withLock { open } } set { lock.withLock { open = newValue } } }
        func ran(_ id: Int) { lock.withLock { order.append(id) } }
        var ran: [Int] { lock.withLock { order } }
    }

    @Test("a call that waits holds back later calls, and nothing else; nothing runs or writes after the end")
    func waitingCall() async throws {
        var sp: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sp) == 0)
        let (mine, theirs) = (sp[0], sp[1])
        var wait = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(mine, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let gate = Gate(), over = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            BrowserMCPRelayClient.pump(theirs) { line in
                let m = (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]) ?? [:]
                guard let id = m["id"] as? Int else { return nil }
                gate.ran(id)
                if m["method"] as? String == "tools/call" {
                    while !gate.isOpen { try? await Task.sleep(nanoseconds: 5_000_000) }
                }
                return #"{"id":\#(id)}"#
            }
            over.signal()
        }
        func ask(_ id: Int, _ method: String) {
            let l = #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)"}"# + "\n"
            _ = l.withCString { write(mine, $0, strlen($0)) }
        }
        func answer() -> String {
            var line = [UInt8](), b: UInt8 = 0
            while read(mine, &b, 1) == 1, b != 0x0A { line.append(b) }
            return String(decoding: line, as: UTF8.self)
        }
        ask(1, "tools/call"); ask(2, "tools/call"); ask(3, "initialize")
        #expect(answer() == #"{"id":3}"#)
        ask(4, "tools/list")
        #expect(answer() == #"{"id":4}"#)
        #expect(!gate.ran.contains(2), "calls go one at a time")
        gate.isOpen = true
        #expect(answer() == #"{"id":1}"#)
        #expect(answer() == #"{"id":2}"#)

        gate.isOpen = false
        ask(5, "tools/call"); ask(6, "tools/call"); ask(7, "ping")
        #expect(answer() == #"{"id":7}"#)
        close(mine)
        #expect(await Task.detached { over.wait(timeout: .now() + 5) == .success }.value)
        gate.isOpen = true
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(!gate.ran.contains(6), "a call whose channel is gone isn't made")
        close(theirs)
    }

    @Test("a workspace that stopped lets go of its relay; one that runs or boots keeps it")
    func relaysOver() {
        let ids = (0..<4).map { _ in UUID() }
        let states: [UUID: SessionListModel.RunState] = [ids[0]: .running, ids[1]: .booting, ids[2]: .off, ids[3]: .suspended]
        #expect(RemoteHostWindow.relaysOver(ids) { states[$0]! } == [ids[2], ids[3]])
    }

    @Test("a browser that needs the user says so at once")
    @MainActor func wontStart() async {
        let c = WorkspaceBrowserController(model: BrowserPaneModel(), workspaceID: UUID(), persistent: false,
                                           permissions: .init(), remoteProxy: nil, loopback: nil, fatClient: true)
        c.failForTests("No room.")
        let server = BrowserMCPServer(browser: { c }, ensureBrowser: {}, cdpViaHost: true)
        let start = Date()
        let out = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"browser_list_tabs"}}"#) ?? ""
        #expect(out.contains("No room.") && out.contains("Retry") && out.contains("isError"))
        #expect(Date().timeIntervalSince(start) < 5)
    }
}
