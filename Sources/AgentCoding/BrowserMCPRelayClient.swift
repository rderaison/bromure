import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Browser-MCP relay client (fat-client side)

/// Runs on the fat client. Opens a `browser-mcp <vm>` SSH channel to the remote
/// host and speaks the line-delimited JSON-RPC the remote workspace agent emits,
/// answering with a local `BrowserMCPServer` that drives THIS machine's browser
/// pane. So the remote agent's `browser_*` tools act on the Chromium VM the user
/// sees locally. Reconnects on drop (the guest shim reconnects forever, so a
/// re-dial re-establishes the relay).
@MainActor
final class BrowserMCPRelayClient {
    private let host: RemoteHost
    private let vm: String
    private let server: BrowserMCPServer
    /// Set on the main actor, read from the pump thread — lock-protected
    /// (MainActor.assumeIsolated off the main thread is a runtime trap).
    private let runningState = OSAllocatedUnfairLock(initialState: false)
    private var running: Bool {
        get { runningState.withLock { $0 } }
        set { runningState.withLock { $0 = newValue } }
    }
    /// Set on the dial thread, read from stop() — boxed in a Sendable lock like
    /// `runningState` so nonisolated access compiles under actor isolation.
    private let fdState = OSAllocatedUnfairLock<Int32>(initialState: -1)

    /// `browser` resolves the workspace's existing controller (no side
    /// effects — it's polled while a cold browser boots); `ensureBrowser`
    /// boots it for a tool call, which is where the client applies the same
    /// reveal rule as the local window (open the pane when the agent STARTS a
    /// browser for the workspace on stage, boot hidden otherwise).
    init(host: RemoteHost, vm: String,
         browser: @escaping () -> WorkspaceBrowserController?,
         disabled: @escaping () -> Bool = { false },
         ensureBrowser: (() -> Void)? = nil) {
        self.host = host
        self.vm = vm
        self.server = BrowserMCPServer(browser: browser,
                                       ensureBrowser: ensureBrowser ?? { browser()?.ensureRunning() },
                                       // This browser lives on the client's vmnet:
                                       // the server's workspace VM can't reach it.
                                       cdpViaHost: true,
                                       disabled: disabled)
    }

    func start() {
        guard !running else { return }
        running = true
        let host = self.host, vm = self.vm
        Thread.detachNewThread { [weak self] in
            // A server that refuses the relay (or drops it at once) is asked
            // again ever more slowly, up to 30 s; a channel that stayed up
            // resets it. Retrying every 0.5-1 s flooded a server with no
            // browser-mcp resolver (thousands of refused channels an hour).
            var backoff = RelayBackoff()
            while self?.runningSnapshot() == true {
                // One pool per dial: a raw Thread never drains its implicit pool.
                let go = autoreleasepool { () -> Bool in
                    guard let raw = RemoteTransport.browserMCPDial(host: host, vm: vm), raw >= 0 else {
                        Thread.sleep(forTimeInterval: backoff.next(lived: 0)); return true
                    }
                    let opened = Date()
                    // Atomic vs stop(): if stop() raced the dial, close and exit —
                    // otherwise the fd is adopted with no closer and pump() parks.
                    guard self?.adoptFD(raw) == true else { Darwin.close(raw); return false }
                    FDGuard.adopt(raw, "browser-mcp-relay")
                    self?.pump(raw)          // blocks until the channel drops
                    // Clear before closing so stop() can't act on a stale number;
                    // this is the sole close — stop() only shuts down.
                    self?.clearFD(raw)
                    FDGuard.close(raw, "browser-mcp-relay")
                    if self?.runningSnapshot() == true {
                        Thread.sleep(forTimeInterval: backoff.next(lived: Date().timeIntervalSince(opened)))
                    }
                    return true
                }
                if !go { return }
            }
        }
    }

    func stop() {
        running = false
        let f = fdState.withLock { (cur: inout Int32) -> Int32 in
            let prev = cur; cur = -1; return prev
        }
        // shutdown wakes the pump's read; the dial thread then does the only
        // close — closing here too would double-close a possibly-recycled fd.
        if f >= 0 { Darwin.shutdown(f, SHUT_RDWR) }
    }

    /// Atomically adopt a freshly-dialed fd, unless stop() already ran.
    /// Lock order is fdState → runningState; stop() takes fdState only.
    private nonisolated func adoptFD(_ v: Int32) -> Bool {
        fdState.withLock { (cur: inout Int32) -> Bool in
            guard runningState.withLock({ $0 }) else { return false }
            cur = v; return true
        }
    }

    private nonisolated func clearFD(_ v: Int32) {
        fdState.withLock { if $0 == v { $0 = -1 } }
    }

    private nonisolated func runningSnapshot() -> Bool {
        runningState.withLock { $0 }
    }

    /// Read JSON-RPC request lines from the channel, answer each via the local
    /// BrowserMCPServer (on the main actor), write the response line back.
    private nonisolated func pump(_ fd: Int32) {
        Self.pump(fd) { [weak self] line in await self?.server.handle(line: line) }
    }

    /// The channel is shared by every agent of the workspace (RelayMux, which
    /// matches answers by id): browser calls run one after the other, and the
    /// rest is answered at once. Behind a call that waited for the browser,
    /// another agent's `initialize` took so long that it did without its
    /// browser tools.
    nonisolated static func pump(_ fd: Int32, answer: @escaping @Sendable (String) async -> String?) {
        let out = AnswerWriter(fd)
        // Nothing may write once the caller closes the fd: its number is
        // reused. The shutdown frees a write that waits.
        defer { Darwin.shutdown(fd, SHUT_RDWR); out.end() }
        var buf = [UInt8](repeating: 0, count: 65536)
        var pending = Data()
        var lastCall: Task<Void, Never>?
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            // Pool per read batch: this raw Thread never drains its implicit
            // pool, so the bridged-string/JSON temporaries of every request
            // line would pin for the relay's lifetime (same bug StateStream
            // had, which grew the mirror to tens of GB).
            autoreleasepool {
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let lineData = Data(pending[pending.startIndex..<nl])
                    pending = Data(pending[(nl + 1)...])
                    guard !lineData.isEmpty,
                          let line = String(data: lineData, encoding: .utf8) else { continue }
                    let isCall = isBrowserCall(lineData)
                    let before = isCall ? lastCall : nil
                    let task = Task {
                        await before?.value
                        // The channel ended while this one waited its turn.
                        guard !out.ended else { return }
                        if let response = await answer(line) { out.send(response) }
                    }
                    if isCall { lastCall = task }
                }
            }
            if pending.count > 16 * 1024 * 1024 { break }   // pathological
        }
    }

    private nonisolated static func isBrowserCall(_ line: Data) -> Bool {
        let method = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["method"] as? String
        return method == "tools/call"
    }

    /// Whole answers, one at a time, off the main thread, until `end()`.
    private final class AnswerWriter: @unchecked Sendable {
        private let fd: Int32
        private let queue = DispatchQueue(label: "io.bromure.browser-mcp-relay.write")
        private let over = OSAllocatedUnfairLock(initialState: false)
        init(_ fd: Int32) { self.fd = fd }
        var ended: Bool { over.withLock { $0 } }
        /// Returns once no write is under way; none follows.
        func end() { over.withLock { $0 = true }; queue.sync {} }
        func send(_ line: String) {
            queue.async { [self] in
                let bytes = Array((line + "\n").utf8)
                var off = 0
                while off < bytes.count, !ended {
                    let w = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
                    if w < 0, errno == EINTR { continue }
                    if w <= 0 { return }
                    off += w
                }
            }
        }
    }
}

/// The relay's redial delay: 0.5 s after a channel that lived, doubling (up
/// to 30 s) while dials fail or channels drop within 2 s of opening.
struct RelayBackoff {
    static let first: TimeInterval = 0.5
    static let cap: TimeInterval = 30
    static let lastedLongEnough: TimeInterval = 2
    private var delay = RelayBackoff.first

    /// The wait before the next dial, given how long the last channel lived
    /// (0: the dial failed).
    mutating func next(lived: TimeInterval) -> TimeInterval {
        if lived >= Self.lastedLongEnough {
            delay = Self.first
            return delay
        }
        let d = delay
        delay = min(Self.cap, delay * 2)
        return d
    }
}
