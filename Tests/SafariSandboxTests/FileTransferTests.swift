import Foundation
import Testing
@testable import BrowserBridges
@testable import SandboxEngine

@Suite("File transfer")
struct FileTransferTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ft-\(UUID().uuidString)")

    private func meta(_ name: String, _ size: Int) -> Data {
        var meta = Data(name.utf8) + [0]
        withUnsafeBytes(of: UInt64(size).bigEndian) { meta.append(contentsOf: $0) }
        return FileTransferWire.frame(.meta, meta)
    }

    private func leftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    @Test("A sent file arrives whole, whatever the pieces")
    func roundTrip() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("été.bin")
        let content = Data((0..<(2_500_000)).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try content.write(to: source)

        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[1]) }
        let writer = fds[0]
        Thread.detachNewThread {
            _ = FileTransferWire.send(source, to: writer)
            close(writer)
        }
        let receiver = FileTransferReceiver(directory: dir.appendingPathComponent("in"))
        var buffer = [UInt8](repeating: 0, count: 77_777)
        var events: [FileTransferReceiver.Event] = []
        while case let n = read(fds[1], &buffer, buffer.count), n > 0 {
            events += receiver.take(buffer[0..<n]).events
        }
        guard case .file(let name, let url)? = events.last else { Issue.record("no file"); return }
        #expect(name == "été.bin")
        #expect(try Data(contentsOf: url) == content)
        #expect(events.dropLast().last == .progress(name: name, received: content.count, total: content.count))
        #expect(try VirusTotalClient.sha256(ofFileAt: url) == VirusTotalClient.sha256(ofFileAt: source))
    }

    @Test("A file from the guest is marked downloaded, and stays so once moved")
    func quarantined() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let arrived = dir.appendingPathComponent("tool.command"), saved = dir.appendingPathComponent("saved.command")
        try Data("echo hi".utf8).write(to: arrived)
        FileTransferBridge.quarantine(arrived)
        try FileManager.default.moveItem(at: arrived, to: saved)
        #expect(getxattr(saved.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }

    @Test("A send to a guest that stopped reading ends with the connection")
    func blockedSend() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("big")
        try Data(count: 8_000_000).write(to: source)
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let fd = fds[0]
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        async let sent = Task.detached { FileTransferWire.send(source, to: fd) }.value
        try await Task.sleep(for: .milliseconds(100))
        shutdown(fd, SHUT_RDWR)
        #expect(await sent == false)
    }

    @Test("A transfer cut short, short or too long is reported and leaves nothing behind")
    func failures() {
        defer { try? FileManager.default.removeItem(at: dir) }
        let receiver = FileTransferReceiver(directory: dir)
        let chunk = FileTransferWire.frame(.data, Data(count: 4))
        let end = FileTransferWire.frame(.end)
        let failed = FileTransferReceiver.Event.failed(name: "a")

        _ = receiver.take(ArraySlice(meta("a", 10) + chunk))
        #expect(receiver.abandon() == [failed])
        #expect(receiver.take(ArraySlice(meta("a", 10) + chunk + end)).events.last == failed)
        #expect(receiver.take(ArraySlice(meta("a", 3) + chunk + end)).events == [failed])
        #expect(leftovers().isEmpty)
    }

    @Test("A name can't lead out of the directory, and a frame no agent sends ends it")
    func hostile() {
        defer { try? FileManager.default.removeItem(at: dir) }
        let receiver = FileTransferReceiver(directory: dir)
        let end = FileTransferWire.frame(.end)
        guard case .file(let name, let url)? = receiver.take(ArraySlice(meta("../../x", 0) + end)).events.first else {
            Issue.record("no file"); return
        }
        #expect(name == "x")
        #expect(url.deletingLastPathComponent().path == dir.path)
        for bad in ["..", "/", "", "a.crdownload"] {
            #expect(receiver.take(ArraySlice(meta(bad, 0) + end)).events.isEmpty)
        }
        #expect(!receiver.take(ArraySlice([2] + [UInt8](repeating: 0, count: 7) + [UInt8](repeating: 0xFF, count: 8))).valid)
    }
}

@Suite("VPN button")
struct VPNControlTests {
    private func connected() -> VPNControl {
        var vpn = VPNControl()
        _ = vpn.reply(["type": "status", "state": "connected"])
        return vpn
    }

    @Test("A click while a command runs is applied once it is answered")
    func queuedClick() {
        var vpn = connected()
        #expect(vpn.toggle() == .disable)
        #expect(vpn.toggle() == nil)
        #expect(vpn.reply(["type": "disable", "ok": true]) == .enable)
        #expect(vpn.state == .connecting)
        #expect(vpn.reply(["type": "enable", "ok": true]) == nil)
        #expect(vpn.state == .connected)
    }

    @Test("Two clicks while a command runs cancel out")
    func twoClicks() {
        var vpn = connected()
        #expect(vpn.toggle() == .disable)
        #expect(vpn.toggle() == nil)
        #expect(vpn.toggle() == nil)
        #expect(vpn.reply(["type": "disable", "ok": true]) == nil)
        #expect(vpn.state == .disconnected)
    }

    @Test("An agent that dies mid-command doesn't leave the button dead")
    func agentLost() {
        var vpn = connected()
        #expect(vpn.toggle() == .disable)
        vpn.agentLost()
        #expect(vpn.reply(["type": "status", "state": "connected"]) == nil)
        #expect(vpn.toggle() == .disable)
    }

    @Test("A click with no agent there is sent to the next one")
    func sendFailed() {
        var vpn = connected()
        #expect(vpn.toggle() == .disable)
        vpn.sendFailed()
        #expect(vpn.reply(["type": "status", "state": "connected"]) == .disable)
    }
}
