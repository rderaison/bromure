import Foundation
import Virtualization

/// Controls the VPN inside the guest VM via vsock.
///
/// Protocol: newline-delimited JSON, one port per kind of VPN. The guest's
/// ``warp-agent.py``, ``wireguard-agent.py``, ``ikev2-agent.py`` or
/// ``openvpn-agent.py`` connects to this listener and responds to ``status``,
/// ``enable`` and ``disable`` commands.
@MainActor
public final class VPNBridge: NSObject, @unchecked Sendable {
    private let port: UInt32
    private weak var socketDevice: VZVirtioSocketDevice?
    private var listenerDelegate: VPNListenerDelegate?
    private var connection: VZVirtioSocketConnection?
    private var readSource: DispatchSourceRead?
    private var pendingData = Data()
    private var control = VPNControl() {
        didSet { if control.state != oldValue.state { onStateChanged?(control.state) } }
    }

    /// Whether the guest agent is connected over vsock.
    public var isAgentConnected: Bool { connection != nil }

    /// Called whenever the VPN's state changes.
    public var onStateChanged: ((VPNConnectionState) -> Void)?

    /// The port the guest's agent for `mode` dials; nil without a VPN.
    public nonisolated static func port(for mode: VPNMode) -> UInt32? {
        switch mode {
        case .none: return nil
        case .cloudflareWarp: return 5700
        case .wireGuard: return 5701
        case .ikev2: return 5702
        case .openVPN: return 5704
        }
    }

    public init?(socketDevice: VZVirtioSocketDevice, mode: VPNMode) {
        guard let port = Self.port(for: mode) else { return nil }
        self.port = port
        self.socketDevice = socketDevice
        super.init()

        let delegate = VPNListenerDelegate { [weak self] conn in
            self?.handleConnection(conn)
        }
        let listener = VZVirtioSocketListener()
        listener.delegate = delegate
        self.listenerDelegate = delegate
        socketDevice.setSocketListener(listener, forPort: port)
    }

    public func stop() {
        readSource?.cancel()
        readSource = nil
        socketDevice?.removeSocketListener(forPort: port)
        connection = nil
    }

    /// Connect or disconnect, whichever the VPN isn't already doing.
    public func toggle() {
        send(control.toggle())
    }

    // MARK: - Connection handling

    private func handleConnection(_ conn: VZVirtioSocketConnection) {
        print("[VPNBridge] guest connected on port \(port)")

        readSource?.cancel()
        control.agentLost()   // a new agent knows nothing of the old one's command
        connection = conn
        pendingData = Data()

        let fd = conn.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else {
                source.cancel()
                return
            }
            self?.received(buf[0..<n])
        }
        source.setCancelHandler { [weak self] in
            // A reconnected agent may have replaced this connection already.
            guard let self, self.readSource === source else { return }
            print("[VPNBridge] guest disconnected from port \(self.port)")
            self.readSource = nil
            self.connection = nil
            self.control.agentLost()
        }
        readSource = source
        source.resume()

        send(.status)
    }

    private func received(_ bytes: ArraySlice<UInt8>) {
        pendingData.append(contentsOf: bytes)
        while let newline = pendingData.firstIndex(of: UInt8(ascii: "\n")) {
            let line = Data(pendingData[..<newline])
            pendingData = Data(pendingData[(newline + 1)...])
            if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                send(control.reply(json))
            }
        }
        if pendingData.count > 1_048_576 {
            print("[VPNBridge] message too long, disconnecting")
            readSource?.cancel()
        }
    }

    private func send(_ command: VPNControl.Command?) {
        guard let command else { return }
        guard let conn = connection,
              writeFully(Data("{\"type\":\"\(command.rawValue)\"}\n".utf8), to: conn.fileDescriptor)
        else {
            print("[VPNBridge] could not send \(command.rawValue)")
            control.sendFailed()
            return
        }
    }
}

/// What the VPN is doing and what the user last asked for, apart from the wire.
struct VPNControl {
    enum Command: String { case status, enable, disable }

    private(set) var state = VPNConnectionState.unknown
    /// The enable or disable the agent hasn't answered (true = enable).
    private(set) var inFlight: Bool?
    /// The user's last click when it couldn't be acted on at once: a command
    /// was in flight, or no agent was there to take it. Applied at the next
    /// reply; a dropped click would leave the button feeling dead.
    private(set) var queued: Bool?

    mutating func toggle() -> Command? {
        if let heading = queued ?? inFlight {
            queued = !heading
            return nil
        }
        switch state {
        case .connected: return start(false)
        case .disconnected, .error: return start(true)
        case .connecting: return nil
        case .unknown, .notInstalled: return .status
        }
    }

    /// Take in a reply; returns the command to send next, if any.
    mutating func reply(_ json: [String: Any]) -> Command? {
        let error = json["error"] as? String
        switch json["type"] as? String {
        case "status":
            guard let name = json["state"] as? String else { break }
            state = Self.state(name, error: error)
        case "enable":
            inFlight = nil
            state = json["ok"] as? Bool == true ? .connected : .error(error ?? "enable failed")
        case "disable":
            inFlight = nil
            state = json["ok"] as? Bool == true ? .disconnected : .error(error ?? "disable failed")
        case "error":
            inFlight = nil
            state = .error(error ?? "unknown error")
        default:
            break
        }
        guard inFlight == nil, let want = queued else { return nil }
        queued = nil
        return want == state.isConnected ? nil : start(want)
    }

    /// The command never left: keep it for the next agent.
    mutating func sendFailed() {
        queued = queued ?? inFlight
        inFlight = nil
    }

    /// The agent went away and won't answer. Its command isn't sent again: it
    /// may be what killed the agent. The next agent says where the VPN stands.
    mutating func agentLost() {
        inFlight = nil
        if state == .connecting, queued == nil { state = .unknown }
    }

    private mutating func start(_ on: Bool) -> Command {
        inFlight = on
        if on { state = .connecting }
        return on ? .enable : .disable
    }

    private static func state(_ name: String, error: String?) -> VPNConnectionState {
        switch name {
        case "connected": return .connected
        case "connecting": return .connecting
        case "disconnected": return .disconnected
        case "not_installed": return .notInstalled
        case "error": return .error(error ?? "unknown error")
        default: return .unknown
        }
    }
}

/// Write all of `data`; false when the other end is gone.
func writeFully(_ data: Data, to fd: Int32) -> Bool {
    data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

// MARK: - Listener delegate

private final class VPNListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
    let onConnection: @MainActor (VZVirtioSocketConnection) -> Void

    init(onConnection: @escaping @MainActor (VZVirtioSocketConnection) -> Void) {
        self.onConnection = onConnection
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        MainActor.assumeIsolated { onConnection(connection) }   // a VM's queue is main
        return true
    }
}
