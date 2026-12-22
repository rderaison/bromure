import Foundation

/// Messages on their way to a session's agent. Each is delivered on its own
/// thread, and its request answered with what came of it: typed or resumed,
/// or why not. Still under way after `replyBudget`, it is answered "pending"
/// with an op, whose outcome `send-status` gives (Bromure AC's own
/// /agent-sessions/<id>/send).
final class SendOps: @unchecked Sendable {
    enum Outcome {
        case typed, resumed, failed(HostError)
    }

    /// How long a request waits for the outcome: clients give up on the
    /// reply at 12 s.
    static let replyBudget: TimeInterval = 8
    /// How long a user's message waits for a dialog to be answered: clients
    /// stop asking for the outcome at 120 s and keep the draft, so it must
    /// be settled by then, never typed later.
    static let sendPatience: TimeInterval = 90
    /// The same for messages nobody watches (a merge to finish).
    static let noticePatience: TimeInterval = 600
    /// How many sends' outcomes are remembered.
    static let kept = 200

    final class Op: @unchecked Sendable {
        let id = UUID()
        let session: UUID
        private let cond = NSCondition()
        private var outcome: Outcome?
        private var waiting: String?

        init(session: UUID) { self.session = session }

        /// Why it hasn't gone in yet.
        func setWaiting(_ why: String) { cond.lock(); waiting = why; cond.unlock() }

        fileprivate func finish(_ o: Outcome) {
            cond.lock(); outcome = o; cond.broadcast(); cond.unlock()
        }

        /// The outcome once it is known, or after `budget` "pending".
        func reply(within budget: TimeInterval) -> Result<[String: Any], HostError> {
            let until = Date().addingTimeInterval(budget)
            cond.lock(); defer { cond.unlock() }
            while outcome == nil, budget > 0, cond.wait(until: until) {}
            switch outcome {
            case .typed: return .success(["ok": true, "delivery": "typed"])
            case .resumed: return .success(["ok": true, "delivery": "resumed"])
            case .failed(let e): return .failure(e)
            case nil:
                var r: [String: Any] = ["ok": false, "delivery": "pending", "op": id.uuidString]
                if let waiting { r["reason"] = waiting }
                return .success(r)
            }
        }
    }

    private let lock = NSLock()
    private var ops: [UUID: Op] = [:]
    private var order: [UUID] = []
    /// The send of a session's review comments that is under way.
    private let reviewLock = NSLock()
    private var reviews: [UUID: Op] = [:]

    /// Delivers in the background; `after` sees the outcome before any reply
    /// tells it.
    func start(_ session: UUID, deliver: @escaping (Op) -> Outcome, after: ((Outcome) -> Void)? = nil) -> Op {
        let op = Op(session: session)
        lock.lock()
        ops[op.id] = op
        order.append(op.id)
        while order.count > Self.kept { ops[order.removeFirst()] = nil }
        lock.unlock()
        // A thread of its own: it may wait minutes for a dialog.
        Thread.detachNewThread {
            let o = deliver(op)
            after?(o)
            op.finish(o)
        }
        return op
    }

    /// A pending send's outcome so far (`POST …/send-status {op}`).
    func status(_ session: UUID, op: String?) -> Result<[String: Any], HostError> {
        lock.lock()
        let o = op.flatMap(UUID.init(uuidString:)).flatMap { ops[$0] }
        lock.unlock()
        guard let o, o.session == session else { return .failure(.bad("unknown send")) }
        return o.reply(within: 0)
    }

    /// One send of a session's review comments at a time: the one under way
    /// (`mine` false), or the one `begin` starts (nil: nothing to send).
    func review(_ session: UUID, begin: (_ done: @escaping () -> Void) -> Op?) -> (op: Op, mine: Bool)? {
        reviewLock.lock(); defer { reviewLock.unlock() }
        if let o = reviews[session] { return (o, false) }
        guard let o = begin({ [self] in
            reviewLock.lock(); reviews[session] = nil; reviewLock.unlock()
        }) else { return nil }
        reviews[session] = o
        return (o, true)
    }
}
