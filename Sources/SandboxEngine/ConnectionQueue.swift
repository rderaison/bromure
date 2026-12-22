import Foundation

/// Connections a guest opened ahead of time, and who is waiting for one.
///
/// The guest keeps a few open and replaces each one used, so for a moment
/// there may be none. Callers used to look every 0.1 s and give up after 3:
/// whoever looked at the right moment won, a message being typed lost to
/// background reads, and the loser was told the machine couldn't be reached.
/// Now they wait in line: the highest priority first, then who came first.
@MainActor
public final class ConnectionQueue<Connection> {
    private struct Waiter {
        let id: Int
        let priority: Int
        let resume: (Connection?) -> Void
    }

    private var idle: [Connection] = []
    private var waiters: [Waiter] = []
    private var lastID = 0
    /// False for a connection whose other end is gone (a guest that
    /// rebooted): dropped, never handed out.
    private let isAlive: (Connection) -> Bool

    public init(isAlive: @escaping (Connection) -> Bool = { _ in true }) { self.isAlive = isAlive }

    public var idleCount: Int { idle.count }
    public var waitingCount: Int { waiters.count }

    /// A connection arrived: to the first in line, else kept.
    public func offer(_ c: Connection) {
        guard let i = next else { idle.append(c); return }
        waiters.remove(at: i).resume(c)
    }

    /// One that's there now, nil otherwise.
    public func take() -> Connection? {
        while !idle.isEmpty {
            let c = idle.removeFirst()
            if isAlive(c) { return c }
        }
        return nil
    }

    /// One, waiting in line up to `seconds`. nil: none came, the queue was
    /// closed, or the caller was cancelled.
    public func take(priority: Int, within seconds: TimeInterval) async -> Connection? {
        if let c = take() { return c }
        guard seconds > 0, !Task.isCancelled else { return nil }
        lastID += 1
        let id = lastID
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.giveUp(id) }
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                waiters.append(Waiter(id: id, priority: priority) { k.resume(returning: $0) })
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.giveUp(id) }
        }
    }

    /// Everything idle, taken out (to be closed). Who waits goes on waiting.
    public func drain() -> [Connection] {
        defer { idle = [] }
        return idle
    }

    /// No more are coming.
    public func close() {
        idle = []
        let all = waiters
        waiters = []
        for w in all { w.resume(nil) }
    }

    private var next: Int? {
        waiters.indices.min { a, b in
            waiters[a].priority != waiters[b].priority
                ? waiters[a].priority > waiters[b].priority : waiters[a].id < waiters[b].id
        }
    }

    private func giveUp(_ id: Int) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).resume(nil)
    }
}
