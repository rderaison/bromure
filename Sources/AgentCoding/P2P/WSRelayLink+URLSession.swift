import Foundation

// MARK: - ws-relay link over URLSessionWebSocketTask (macOS)
//
// WSRelayListener's WebSocket to the relay on macOS. (Linux builds it over
// SwiftNIO instead: ACLinux/WSRelayLinkNIO.swift.)

func openWSRelayLink(url: URL, bearer: String, owner: WSRelayLinkOwner) -> WSRelayLink {
    URLSessionWSRelayLink(url: url, bearer: bearer, owner: owner)
}

final class URLSessionWSRelayLink: NSObject, WSRelayLink, URLSessionWebSocketDelegate, @unchecked Sendable {
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!
    private weak var owner: WSRelayLinkOwner?
    private let lock = NSLock()
    private var closed = false

    init(url: URL, bearer: String, owner: WSRelayLinkOwner) {
        self.owner = owner
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = .infinity
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        task = session.webSocketTask(with: req)
        task.maximumMessageSize = 4 * 1024 * 1024
        task.resume()
        receiveLoop()
    }

    func send(_ data: Data, done: @escaping @Sendable (Error?) -> Void) {
        task.send(.data(data)) { done($0) }
    }

    func close() {
        let first = lock.withLock { () -> Bool in
            if closed { return false }
            closed = true
            return true
        }
        guard first else { return }
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }

    /// The owner, unless close() ran.
    private var live: WSRelayLinkOwner? { lock.withLock { closed ? nil : owner } }

    private func receiveLoop() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.data(let d)):
                guard let o = self.live else { return }
                if o.relayLink(received: d) { self.receiveLoop() }
            case .success(.string):
                // The relay is binary-only; a text frame is a protocol error.
                self.end("a text frame (the relay is binary-only)")
            case .success:
                self.receiveLoop()
            case .failure(let e):
                self.end(e.localizedDescription)
            }
        }
    }

    private func end(_ why: String) {
        guard let o = live else { return }
        o.relayLinkEnded(why)
    }

    // URLSessionWebSocketDelegate
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {}

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        end("closed by the relay (\(closeCode.rawValue))")
    }
}
