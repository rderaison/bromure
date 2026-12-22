import Foundation
import Virtualization

private let shellDebug = ProcessInfo.processInfo.environment["BROMURE_DEBUG"] != nil

/// Manages a pool of vsock connections to the guest's shell agent.
///
/// Provides remote command execution in the guest VM over vsock port 5800.
/// Uses length-prefixed JSON protocol:
///   Request:  [u32be len][{"cmd": "...", "timeout": 30}]
///   Response: [u32be len][{"stdout": "...", "stderr": "...", "exit_code": 0}]
///
/// Architecture (same guest-initiated pattern as CDPBridge):
///   1. Guest shell-agent.py proactively opens vsock connections to port 5800.
///   2. This class accepts them via setSocketListener and queues them.
///   3. AutomationServer calls dequeueConnection() to get a vsock for exec.
///   4. Guest receives command, runs it, returns result, opens a replacement.
@MainActor
public final class ShellBridge: @unchecked Sendable {
    /// vsock port for shell connections (guest → host).
    static let shellVsockPort: UInt32 = 5800

    private weak var socketDevice: VZVirtioSocketDevice?
    private var listenerDelegate: ShellListenerDelegate?
    private let pool = ConnectionQueue<VZVirtioSocketConnection> { conn in
        // Its other end gone (a previous boot's shell agent)?
        var p = pollfd(fd: conn.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 0) > 0 else { return true }
        var byte: UInt8 = 0
        return p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0
            && recv(conn.fileDescriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) > 0
    }

    public private(set) var isReady = false

    public var onReady: (() -> Void)?

    public init(socketDevice: VZVirtioSocketDevice) {
        self.socketDevice = socketDevice

        let delegate = ShellListenerDelegate { [weak self] conn in
            self?.handleVsockConnection(conn)
        }
        let listener = VZVirtioSocketListener()
        listener.delegate = delegate
        self.listenerDelegate = delegate
        socketDevice.setSocketListener(listener, forPort: Self.shellVsockPort)

        print("[ShellBridge] vsock pool listening on port \(Self.shellVsockPort)")
    }

    public func stop() {
        if shellDebug { print("[ShellBridge] stopping") }
        socketDevice?.removeSocketListener(forPort: Self.shellVsockPort)
        listenerDelegate = nil
        pool.close()
    }

    /// Take a vsock connection from the pool. Returns nil if none available.
    public func dequeueConnection() -> VZVirtioSocketConnection? {
        let conn = pool.take()
        if shellDebug, conn != nil { print("[ShellBridge] dequeued vsock (pool: \(pool.idleCount) remaining)") }
        return conn
    }

    /// One, waiting in line for the guest to open the next when there's
    /// none: the highest `priority` first. nil after `seconds`.
    public func connection(priority: Int = 0, within seconds: TimeInterval) async -> VZVirtioSocketConnection? {
        await pool.take(priority: priority, within: seconds)
    }

    /// Drop every queued connection. Called when the guest reboots in place:
    /// the pooled sockets belong to the previous boot's shell agent and are
    /// dead — an exec that dequeues one fails instantly. The fresh boot's
    /// agent refills the pool within seconds of coming up.
    public func flushPool() {
        let stale = pool.drain()
        if shellDebug, !stale.isEmpty { print("[ShellBridge] flushing \(stale.count) pooled connections") }
        for conn in stale { conn.close() }
    }

    /// Number of connections available in the pool.
    public var poolSize: Int { pool.idleCount }

    // MARK: - Private

    private func handleVsockConnection(_ conn: VZVirtioSocketConnection) {
        pool.offer(conn)
        if shellDebug { print("[ShellBridge] guest vsock connected (fd=\(conn.fileDescriptor)), pool: \(pool.idleCount))") }

        if !isReady {
            isReady = true
            onReady?()
        }
    }
}

// MARK: - vsock listener delegate

private final class ShellListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let onConnection: (VZVirtioSocketConnection) -> Void

    init(onConnection: @escaping (VZVirtioSocketConnection) -> Void) {
        self.onConnection = onConnection
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        onConnection(connection)
        return true
    }
}
