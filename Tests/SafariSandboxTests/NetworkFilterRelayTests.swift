import Foundation
import Testing
@testable import SandboxEngine

/// The filter between the shared switch and one VM, with a plain socket in
/// the switch's place.
@Suite("NetworkFilter relay")
struct NetworkFilterRelayTests {
    private struct Rig {
        let filter: NetworkFilter
        /// The switch's end of the port.
        let switchFD: Int32
        let port: FileHandle
        var vmFD: Int32 { filter.vmFileHandle.fileDescriptor }

        init(dns: [UInt32] = []) throws {
            var fds: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0)
            switchFD = fds[0]
            var size: Int32 = 1 << 20
            for fd in fds {
                setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, 4)
                setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4)
            }
            port = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
            filter = try #require(NetworkFilter(networkInfo: .offline, dnsOverrideServers: dns, switchPort: port))
            _ = fcntl(vmFD, F_SETFL, O_NONBLOCK)
        }

        func send(_ frame: [UInt8]) { _ = write(switchFD, frame, frame.count) }

        /// The next frame the VM gets, if one comes within two seconds.
        func receive() -> [UInt8]? {
            var poller = pollfd(fd: vmFD, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 2000) > 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = read(vmFD, &buf, buf.count)
            return n > 0 ? Array(buf[0..<n]) : nil
        }

        func end() {
            filter.stop()
            close(switchFD)
        }
    }

    @Test("A VM that stops reading for a while loses frames, not its network")
    func survivesFullSocket() throws {
        let rig = try Rig()
        defer { rig.end() }
        let frame = [UInt8](repeating: 1, count: 1500)
        for i in 0..<4000 {
            rig.send(frame)
            if i % 100 == 0 { usleep(1000) }   // let the relay keep up
        }
        usleep(200_000)
        var buf = [UInt8](repeating: 0, count: 65536)
        var delivered = 0
        while read(rig.vmFD, &buf, buf.count) > 0 { delivered += 1 }
        #expect(delivered > 0 && delivered < 4000)

        rig.send([9, 9, 9])
        var last: [UInt8]?
        while let next = rig.receive() { last = next; if next.count == 3 { break } }
        #expect(last == [9, 9, 9])
    }

    @Test("A closed socket ends the relay")
    func closedSocket() throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0)
        close(fds[1])
        let sent = [UInt8](repeating: 0, count: 60).withUnsafeBytes { NetworkFilter.sendFrame($0, to: fds[0]) }
        close(fds[0])
        #expect(!sent)
    }

    @Test("The DNS servers from Settings replace the ones the VM is offered")
    func dnsOverride() throws {
        let servers = VMPool.parseDNSServers(" 9.9.9.9, bogus,10.0.0.53")
        #expect(servers == [0x0909_0909, 0x0A00_0035])
        #expect(VMPool.parseDNSServers(nil).isEmpty && VMPool.parseDNSServers("").isEmpty)

        let rig = try Rig(dns: servers)
        defer { rig.end() }
        rig.send(VMNetSwitch.buildDHCPReply(
            replyType: 2, xid: 1, broadcast: true, clientMAC: [2, 0, 0, 0, 0, 1],
            yourIP: 0xC0A8_4102, serverIP: 0xC0A8_4101, mask: 0xFFFF_FF00, lease: 60))
        let offer = try #require(rig.receive())
        let wanted: [UInt8] = [6, 8, 9, 9, 9, 9, 10, 0, 0, 53]
        #expect(offer.indices.contains { offer[$0...].starts(with: wanted) })
    }
}
