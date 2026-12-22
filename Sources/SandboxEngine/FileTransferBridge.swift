import CoreServices
import Foundation
import Virtualization

private let ftDebug = ProcessInfo.processInfo.environment["BROMURE_DEBUG"] != nil

/// Bidirectional file transfer between host (macOS) and guest (Linux VM) over
/// vsock port 5100. See ``FileTransferWire`` for the protocol.
///
/// Files can be gigabytes, so both directions run off the main thread and go
/// through memory a chunk at a time.
@MainActor
public final class FileTransferBridge: NSObject, @unchecked Sendable {
    private static let transferPort: UInt32 = 5100

    private weak var socketDevice: VZVirtioSocketDevice?
    private var listenerDelegate: ListenerDelegate?
    private var connection: VZVirtioSocketConnection?
    private var readSource: DispatchSourceRead?
    private let sendQueue = DispatchQueue(label: "io.bromure.file-transfer.send", qos: .userInitiated)
    private let receiveQueue = DispatchQueue(label: "io.bromure.file-transfer.receive", qos: .userInitiated)
    /// Where files from the guest are written until they are complete.
    private let incomingDir = SessionScratch.current.url
        .appendingPathComponent("incoming-\(UUID().uuidString)", isDirectory: true)

    /// The live bridge of each VM, for `whenSent`.
    private static let live = NSMapTable<VZVirtioSocketDevice, FileTransferBridge>.weakToWeakObjects()

    /// Marks a file from the guest as downloaded, as any browser does, so
    /// Gatekeeper checks it when it's opened. Moving it keeps the mark.
    nonisolated static func quarantine(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Bromure",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        try? url.setResourceValues(values)
    }

    /// Called when a file is received from the guest, with its name and data.
    public var onFileReceived: ((String, Data) -> Void)?

    /// Like `onFileReceived`, which it replaces when set, for a receiver that
    /// wants the file itself: move it away, or it is deleted on return.
    public var onFileSaved: ((String, URL) -> Void)?

    /// Called when a transfer that had progress won't complete.
    public var onTransferFailed: ((String) -> Void)?

    /// Called when the connection state changes (guest connects/disconnects).
    public var onConnectionChanged: ((Bool) -> Void)?

    /// Called during transfer with progress (filename, bytesReceived, totalBytes).
    public var onTransferProgress: ((String, Int, Int) -> Void)?

    /// Start file transfer bridging on the given socket device.
    public init(socketDevice: VZVirtioSocketDevice) {
        self.socketDevice = socketDevice
        super.init()

        let delegate = ListenerDelegate { [weak self] conn in
            self?.handleConnection(conn)
        }
        let listener = VZVirtioSocketListener()
        listener.delegate = delegate
        self.listenerDelegate = delegate
        socketDevice.setSocketListener(listener, forPort: Self.transferPort)
        Self.live.setObject(self, forKey: socketDevice)
    }

    public func stop() {
        if ftDebug { print("[FileTransfer] stop: tearing down") }
        socketDevice?.removeSocketListener(forPort: Self.transferPort)
        dropConnection()
        receiveQueue.async { [incomingDir] in try? FileManager.default.removeItem(at: incomingDir) }
    }

    /// Whether the guest agent is connected.
    public var isConnected: Bool { connection != nil }

    // MARK: - Send file to guest

    /// Send a file from the host to the guest VM.
    public func sendFile(url: URL) {
        guard let conn = connection else {
            if ftDebug { print("[FileTransfer] sendFile: no connection") }
            return
        }
        // Holding `conn` keeps its descriptor open until the file has gone.
        sendQueue.async {
            let sent = FileTransferWire.send(url, to: conn.fileDescriptor)
            if ftDebug { print("[FileTransfer] sendFile: \(url.lastPathComponent) \(sent ? "sent" : "failed")") }
        }
    }

    /// Run `done` once the files given to a VM so far have gone out. The guest
    /// waits only so long for a file it was told about.
    public static func whenSent(to device: VZVirtioSocketDevice?, _ done: @escaping @MainActor () -> Void) {
        guard let device, let bridge = live.object(forKey: device) else { return done() }
        bridge.sendQueue.async { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
    }

    // MARK: - Connection handling

    /// Let go of the connection. Shutting it down first ends a send that is
    /// waiting on a guest that stopped reading.
    private func dropConnection() {
        readSource?.cancel()
        readSource = nil
        if let connection { shutdown(connection.fileDescriptor, SHUT_RDWR) }
        connection = nil
    }

    private func handleConnection(_ conn: VZVirtioSocketConnection) {
        if ftDebug { print("[FileTransfer] guest connected (fd=\(conn.fileDescriptor))") }

        dropConnection()
        connection = conn
        onConnectionChanged?(true)

        let fd = conn.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: receiveQueue)
        let receiver = FileTransferReceiver(directory: incomingDir)
        var buffer = [UInt8](repeating: 0, count: 1_048_576)

        source.setEventHandler { [weak self] in
            let n = Darwin.read(fd, &buffer, buffer.count)
            guard n > 0 else {
                source.cancel()
                return
            }
            let (events, valid) = receiver.take(buffer[0..<n])
            if !events.isEmpty {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.deliver(events) } }
            }
            if !valid {
                print("[FileTransfer] dropping connection: oversized frame")
                source.cancel()
            }
        }
        source.setCancelHandler { [weak self] in
            _ = conn   // its descriptor is read until here
            let events = receiver.abandon()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.deliver(events)
                    // A reconnected agent may have replaced this connection already.
                    guard self.readSource === source else { return }
                    if ftDebug { print("[FileTransfer] guest disconnected") }
                    self.dropConnection()
                    self.onConnectionChanged?(false)
                }
            }
        }
        readSource = source
        source.resume()
    }

    private func deliver(_ events: [FileTransferReceiver.Event]) {
        for event in events {
            switch event {
            case .progress(let name, let received, let total):
                onTransferProgress?(name, received, total)
            case .failed(let name):
                onTransferFailed?(name)
            case .file(let name, let url):
                Self.quarantine(url)
                if let onFileSaved {
                    onFileSaved(name, url)
                } else if let onFileReceived {
                    // Mapped, so its pages come from the file and not from memory.
                    if let data = try? Data(contentsOf: url, options: .alwaysMapped) {
                        onFileReceived(name, data)
                    } else {
                        onTransferFailed?(name)
                    }
                }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

// MARK: - Protocol

/// The frames on the file transfer port:
///
///   Each frame: [type: u8] [reserved: 7 bytes] [length: u64be] [payload: length bytes]
///
///   Type 0x01 — FILE_META:  filename(UTF-8) + NUL + filesize(u64be)
///   Type 0x02 — FILE_DATA:  raw binary chunk (follows a FILE_META)
///   Type 0x03 — FILE_END:   empty payload (marks end of file)
enum FileTransferWire {
    enum FrameType: UInt8 { case meta = 0x01, data = 0x02, end = 0x03 }

    static let headerSize = 16
    static let maxFramePayload = 16 * 1024 * 1024
    static let maxFileSize = 10 * 1024 * 1024 * 1024
    private static let chunkSize = 1024 * 1024

    static func frame(_ type: FrameType, _ payload: Data = Data()) -> Data {
        var frame = Data([type.rawValue] + [UInt8](repeating: 0, count: 7))
        withUnsafeBytes(of: UInt64(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    /// Send a file, a chunk at a time. False when it couldn't be read, or the
    /// guest went away.
    static func send(_ url: URL, to fd: Int32) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }

        var meta = Data(url.lastPathComponent.utf8)
        meta.append(0)
        withUnsafeBytes(of: UInt64(info.st_size).bigEndian) { meta.append(contentsOf: $0) }
        guard writeFully(frame(.meta, meta), to: fd) else { return false }

        var complete = true
        while true {
            let ok: Bool? = autoreleasepool {
                let chunk: Data
                do { chunk = try file.read(upToCount: chunkSize) ?? Data() } catch {
                    complete = false
                    return nil
                }
                return chunk.isEmpty ? nil : writeFully(frame(.data, chunk), to: fd)
            }
            guard let ok else { break }
            guard ok else { return false }
        }
        return writeFully(frame(.end), to: fd) && complete
    }
}

/// Turns the guest's frames into files in a directory. Fed by one connection,
/// on one queue.
final class FileTransferReceiver {
    enum Event: Equatable {
        case progress(name: String, received: Int, total: Int)
        case file(name: String, URL)
        case failed(name: String)
    }

    private struct Incoming {
        let name: String
        let size: Int
        let url: URL
        let file: FileHandle
        var received = 0
    }

    private let directory: URL
    private var pending = Data()
    private var incoming: Incoming?

    init(directory: URL) { self.directory = directory }

    /// Take in bytes from the guest. Not `valid` when it announced a frame no
    /// agent sends: the stream can't be followed any further.
    func take(_ bytes: ArraySlice<UInt8>) -> (events: [Event], valid: Bool) {
        pending.append(contentsOf: bytes)
        var events: [Event] = []
        while pending.count >= FileTransferWire.headerSize {
            let start = pending.startIndex
            let length = Self.u64(pending[(start + 8)..<(start + 16)])
            guard length <= UInt64(FileTransferWire.maxFramePayload) else { return (events, false) }
            let end = start + FileTransferWire.headerSize + Int(length)
            guard pending.count >= end - start else { break }
            handle(pending[start], pending[(start + FileTransferWire.headerSize)..<end], &events)
            pending = Data(pending[end...])
        }
        return (events, true)
    }

    /// The connection ended: give up on the file it was in the middle of.
    func abandon() -> [Event] {
        guard let name = incoming?.name else { return [] }
        discard()
        return [.failed(name: name)]
    }

    private func handle(_ type: UInt8, _ payload: Data, _ events: inout [Event]) {
        switch FileTransferWire.FrameType(rawValue: type) {
        case .meta:
            events += abandon()
            begin(payload)

        case .data:
            guard var file = incoming else { return }
            do {
                // More than was announced isn't the file that was announced.
                guard file.received + payload.count <= file.size else { throw CocoaError(.fileReadCorruptFile) }
                try file.file.write(contentsOf: payload)
            } catch {
                print("[FileTransfer] dropping \(file.name): \(error.localizedDescription)")
                events += abandon()
                return
            }
            file.received += payload.count
            incoming = file
            events.append(.progress(name: file.name, received: file.received, total: file.size))

        case .end:
            guard let file = incoming else { return }
            // Shorter than announced (the guest's file changed, or its agent
            // stopped early): not a download to keep.
            guard file.received == file.size else {
                print("[FileTransfer] dropping \(file.name): \(file.received) of \(file.size) bytes")
                events += abandon()
                return
            }
            incoming = nil
            try? file.file.close()
            events.append(.file(name: file.name, file.url))

        case nil:
            break
        }
    }

    private func begin(_ payload: Data) {
        guard let nul = payload.firstIndex(of: 0), payload.endIndex - nul - 1 >= 8 else { return }
        // Only the last component: the name must not lead out of a directory.
        let rawName = String(data: payload[..<nul], encoding: .utf8) ?? "unknown"
        let name = (rawName as NSString).lastPathComponent
        let size = Self.u64(payload[(nul + 1)..<(nul + 9)])
        guard !["", ".", "..", "/"].contains(name), !name.hasSuffix(".crdownload"),
              size <= UInt64(FileTransferWire.maxFileSize) else { return }

        let url = directory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let file = try? FileHandle(forWritingTo: url) else {
            print("[FileTransfer] could not receive \(name): \(String(cString: strerror(errno)))")
            return
        }
        incoming = Incoming(name: name, size: Int(size), url: url, file: file)
    }

    private func discard() {
        guard let file = incoming else { return }
        incoming = nil
        try? file.file.close()
        try? FileManager.default.removeItem(at: file.url)
    }

    private static func u64(_ bytes: Data) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
}

// MARK: - VZVirtioSocketListenerDelegate

private final class ListenerDelegate: NSObject, VZVirtioSocketListenerDelegate {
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
