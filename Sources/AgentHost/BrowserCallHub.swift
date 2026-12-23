import Darwin
import Foundation

/// Where the agents' browser calls meet the Bromure window that has the
/// browser. Each connected Bromure keeps one `POST /vms/<id>/browser-calls`
/// parked here (attached to this machine, connected to it directly, or
/// through a server that passes it on): the hub hands it one tool call, it
/// answers, and it has already parked the next.
///
/// A call goes to the window the user used last. The wire, once parked:
///   hub → window   the JSON-RPC call, one line
///   window → hub   `bromure-ack`, at once; then the JSON-RPC reply, one line
final class BrowserCallHub: @unchecked Sendable {
    static let shared = BrowserCallHub()
    /// Where it says that a call wasn't answered.
    var log: (String) -> Void = { _ in }

    enum Outcome: Equatable {
        case reply(Data)
        /// Nobody took it: nothing was done.
        case noWindow
        /// Handed over, and the link went before the reply: done or not.
        case lost
    }

    /// How long a call waits for a window (a link redialling after a drop).
    static let windowWait: TimeInterval = 15
    /// A live window acknowledges at once; past this the link is dead.
    static let ackWait: TimeInterval = 15
    /// The browser may boot first (90 s), then wait for the user's click (60 s).
    static let replyWait: TimeInterval = 200
    /// A window that just took a call parks again within a round trip: its
    /// place is kept that long, or the next call would go to another window.
    static let reparkGrace: TimeInterval = 5
    static let maxReply = 64 << 20
    static let maxParked = 32
    static let ack = "bromure-ack"

    private struct Slot { let fd: Int32; let client: String }
    private struct Client { var lastActive: Date; var lastSeen: Date }

    private let cond = NSCondition()
    private var slots: [Slot] = []
    private var clients: [String: Client] = [:]

    /// Keep `fd` for a call; the hub owns it from here. `idle`: how long ago
    /// the user last used that window.
    func park(fd: Int32, client: String, idle: TimeInterval) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        cond.lock()
        let now = Date()
        slots.append(Slot(fd: fd, client: client))
        clients[client] = Client(lastActive: now.addingTimeInterval(-max(0, idle)), lastSeen: now)
        prune(now)
        while slots.count > Self.maxParked { close(slots.removeFirst().fd) }
        cond.broadcast()
        cond.unlock()
    }

    /// Slots waiting (tests).
    var parkedCount: Int { cond.lock(); defer { cond.unlock() }; prune(Date()); return slots.count }

    /// Under the lock: slots whose window hung up go, and clients long gone.
    private func prune(_ now: Date) {
        slots.removeAll { s in
            var p = pollfd(fd: s.fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 0) != 0 else { return false }   // a window says nothing until it's called
            close(s.fd)
            return true
        }
        let parked = Set(slots.map(\.client))
        clients = clients.filter { parked.contains($0.key) || now.timeIntervalSince($0.value.lastSeen) < Self.reparkGrace }
    }

    /// The slot of the window used last, waiting for one until `deadline`.
    private func take(until deadline: Date) -> Slot? {
        cond.lock(); defer { cond.unlock() }
        while true {
            let now = Date()
            prune(now)
            if let best = clients.max(by: { $0.value.lastActive < $1.value.lastActive })?.key,
               let i = slots.lastIndex(where: { $0.client == best }) {
                clients[best]?.lastSeen = now
                return slots.remove(at: i)
            }
            guard now < deadline else { return nil }
            cond.wait(until: min(deadline, now.addingTimeInterval(0.25)))
        }
    }

    func call(_ request: Data, windowWait: TimeInterval = BrowserCallHub.windowWait,
              ackWait: TimeInterval = BrowserCallHub.ackWait,
              replyWait: TimeInterval = BrowserCallHub.replyWait) -> Outcome {
        guard let slot = take(until: Date().addingTimeInterval(windowWait)) else { return .noWindow }
        defer { close(slot.fd) }
        guard Self.write(slot.fd, request + Data([0x0A])) else { return .lost }
        var pending = Data()
        guard Self.line(slot.fd, &pending, within: ackWait) == Data(Self.ack.utf8),
              let reply = Self.line(slot.fd, &pending, within: replyWait) else { return .lost }
        return .reply(reply)
    }

    private static func write(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n > 0 { off += n } else if n < 0, errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    /// The next line, without its newline; `pending` keeps what follows it.
    static func line(_ fd: Int32, _ pending: inout Data, within limit: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(limit)
        var buf = [UInt8](repeating: 0, count: 65536)
        var searched = 0
        while true {
            if let nl = pending[(pending.startIndex + searched)...].firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<nl])
                pending = Data(pending[(nl + 1)...])
                return line
            }
            searched = pending.count
            guard pending.count < maxReply else { return nil }
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, Int32(min(left * 1000 + 1, 60_000)))
            if r < 0, errno != EINTR { return nil }
            guard r > 0 else { continue }
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return nil }
            pending.append(contentsOf: buf[0..<n])
        }
    }

    // MARK: MCP

    static let noWindowText = "No Bromure window is connected to this computer right now, and the browser is in it. Tell your user to open this machine in Bromure Agentic Coding on their Mac, then try again. Don't install another browser instead."
    static let lostText = "The link to the Bromure window dropped during this call: it may or may not have been done. Take a browser_screenshot to see where things are before you repeat it."

    /// `POST /browser/call`: a shim's `tools/call`, answered by a window or
    /// refused in words the agent can act on.
    func answer(_ msg: [String: Any]) -> [String: Any] {
        let id = msg["id"] ?? NSNull()
        func refusal(_ text: String) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]], "isError": true]]
        }
        guard let line = try? JSONSerialization.data(withJSONObject: msg) else { return refusal("Bad request") }
        switch call(line) {
        case .reply(let data):
            guard var reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  reply["result"] != nil || reply["error"] != nil else { return refusal(Self.lostText) }
            reply["id"] = id
            return reply
        case .noWindow:
            log("browser: a call, and no Bromure window took it")
            return refusal(Self.noWindowText)
        case .lost:
            log("browser: the window's link dropped during a call")
            return refusal(Self.lostText)
        }
    }
}
