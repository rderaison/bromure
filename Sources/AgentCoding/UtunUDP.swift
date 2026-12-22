import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - UDP over a forward channel (multiplexed per guest)

/// All UDP to one remote guest rides a single `forward-udp` SSH channel, since a
/// fresh ssh process per datagram (DNS!) would be absurd. Each datagram is
/// length-prefixed and carries its flow's return info so the guest relay can send
/// it to `127.0.0.1:<dstPort>` and route the reply back:
///
///   frame = [u16 bodyLen][u32 srcIP][u16 srcPort][u16 dstPort][payload]
///
/// The guest relay keeps a UDP socket per (srcIP, srcPort, dstPort) and frames
/// replies back the same way; we rebuild them into UDP packets for the utun.
final class UDPChannel {
    private let host: RemoteHost
    private let guestIP: UInt32            // the LOCAL dst the process used (reply source)
    private let targetIP: String          // remote address to dial (alias-resolved)
    private let udpDial: (RemoteHost, String) -> Int32?
    private let emit: ([UInt8]) -> Void
    private let onClosed: (UInt32) -> Void

    private let lock = NSLock()        // guards the state below
    private var rfd: Int32 = -1       // closed only by its read loop
    private var connecting = false
    private var closed = false
    /// Frames waiting for the channel to open or to take them, and their size.
    private var pending: [[UInt8]] = []
    private var pendingBytes = 0
    private var writing = false
    /// The fd's only writer, so frames never interleave on the stream.
    private let writeQueue = DispatchQueue(label: "io.bromure.utun.udp-write")
    /// Past this a datagram is dropped, as a network that can't keep up does.
    static let maxPendingBytes = 256 << 10

    init(host: RemoteHost, guestIP: UInt32, targetIP: String,
         udpDial: @escaping (RemoteHost, String) -> Int32?,
         emit: @escaping ([UInt8]) -> Void, onClosed: @escaping (UInt32) -> Void) {
        self.host = host; self.guestIP = guestIP; self.targetIP = targetIP
        self.udpDial = udpDial; self.emit = emit; self.onClosed = onClosed
    }

    func send(srcIP: UInt32, srcPort: UInt16, dstPort: UInt16, payload: ArraySlice<UInt8>) {
        let frame = Self.frame(srcIP: srcIP, srcPort: srcPort, dstPort: dstPort, payload: payload)
        lock.lock()
        if closed || pendingBytes + frame.count > Self.maxPendingBytes { lock.unlock(); return }
        pending.append(frame)
        pendingBytes += frame.count
        let startDial = rfd < 0 && !connecting
        if startDial { connecting = true }
        startWriting()
        lock.unlock()
        if startDial { dialAsync() }
    }

    /// Have `writeQueue` write what waits (lock held). Never written by the
    /// caller: it is the tunnel's only packet reader, and one guest that
    /// stopped reading held up every other flow.
    private func startWriting() {
        guard rfd >= 0, !writing, !pending.isEmpty else { return }
        writing = true
        writeQueue.async { [self] in
            while true {
                lock.lock()
                guard rfd >= 0, !pending.isEmpty else { writing = false; lock.unlock(); return }
                let (fd, frame) = (rfd, pending.removeFirst())
                pendingBytes -= frame.count
                lock.unlock()
                writeAll(fd, frame)
            }
        }
    }

    func close() {
        lock.lock()
        closed = true
        // Wakes the writer and the read loop, which closes it.
        if rfd >= 0 { Darwin.shutdown(rfd, SHUT_RDWR) }
        lock.unlock()
    }

    private func dialAsync() {
        let host = self.host, target = self.targetIP
        Thread.detachNewThread { [weak self] in
            let fd = self?.udpDial(host, target) ?? -1
            guard let self else { if fd >= 0 { Darwin.close(fd) }; return }
            self.lock.lock()
            if self.closed || fd < 0 {
                self.connecting = false; self.lock.unlock()
                if fd >= 0 { Darwin.close(fd) }
                self.onClosed(self.guestIP); return
            }
            self.rfd = fd
            self.startWriting()
            self.lock.unlock()
            self.readLoop(fd)
        }
    }

    /// Read length-prefixed reply frames and rebuild them into UDP packets.
    private func readLoop(_ fd: Int32) {
        var acc = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { if n < 0 && errno == EINTR { continue }; break }
            acc.append(contentsOf: buf[0..<n])
            while acc.count >= 2 {
                let bodyLen = (Int(acc[0]) << 8) | Int(acc[1])
                guard acc.count >= 2 + bodyLen else { break }
                let body = Array(acc[2..<(2 + bodyLen)])
                acc.removeFirst(2 + bodyLen)
                // More than a UDP packet holds is no datagram, whatever the
                // guest says: its length doesn't fit the header's 16 bits.
                guard (8...(8 + 65_507)).contains(body.count) else { continue }
                let srcIP = UtunPacket.u32(body, 0)
                let srcPort = UtunPacket.u16(body, 4)
                let dstPort = UtunPacket.u16(body, 6)
                // Reply travels guest → process: src = (the local guest addr,
                // dstPort), dst = (the process, srcPort).
                let pkt = UtunPacket.buildUDP(.init(srcIP: guestIP, dstIP: srcIP,
                    srcPort: dstPort, dstPort: srcPort, payload: body[8...]))
                emit(pkt)
            }
        }
        // The relay dropped the channel, or close() did: close the fd once the
        // writer is off it, and drop the channel so a later datagram re-dials.
        lock.lock()
        let dropped = !closed
        closed = true
        rfd = -1
        lock.unlock()
        Darwin.shutdown(fd, SHUT_RDWR)
        writeQueue.sync {}
        Darwin.close(fd)
        if dropped { onClosed(guestIP) }
    }

    private static func frame(srcIP: UInt32, srcPort: UInt16, dstPort: UInt16, payload: ArraySlice<UInt8>) -> [UInt8] {
        let bodyLen = 8 + payload.count
        var f = [UInt8](); f.reserveCapacity(2 + bodyLen)
        f.append(UInt8(bodyLen >> 8)); f.append(UInt8(bodyLen & 0xff))
        f.append(UInt8(srcIP >> 24)); f.append(UInt8((srcIP >> 16) & 0xff))
        f.append(UInt8((srcIP >> 8) & 0xff)); f.append(UInt8(srcIP & 0xff))
        f.append(UInt8(srcPort >> 8)); f.append(UInt8(srcPort & 0xff))
        f.append(UInt8(dstPort >> 8)); f.append(UInt8(dstPort & 0xff))
        f.append(contentsOf: payload)
        return f
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
        var off = 0
        bytes.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            while off < bytes.count {
                let n = Darwin.write(fd, base + off, bytes.count - off)
                if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { break }
            }
        }
    }
}
