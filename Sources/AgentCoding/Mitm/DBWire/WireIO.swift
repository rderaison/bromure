import Foundation

/// One side of a database connection the wire proxy relays: the guest's
/// (`MitmServerStream`, plaintext or TLS-terminated) or the upstream server's
/// (`MitmClientStream`). Closures, so both protocol families (and test
/// doubles) fit without a shared protocol.
struct WireEnd: @unchecked Sendable {
    let fd: Int32
    let read: (Int) throws -> Data
    let write: (Data) throws -> Void
    let setNonBlocking: () -> Void
    let readNB: (Int) throws -> StreamReadOutcome
    let writeNB: (Data) throws -> Int

    init(server s: MitmServerStream) {
        fd = s.pumpFD
        read = { try s.read(maxBytes: $0) }
        write = { try s.write($0) }
        setNonBlocking = { s.setNonBlocking() }
        readNB = { try s.readNB(maxBytes: $0) }
        writeNB = { try s.writeNB($0) }
    }

    init(client c: MitmClientStream, fd: Int32) {
        self.fd = fd
        read = { try c.read(maxBytes: $0) }
        write = { try c.write($0) }
        setNonBlocking = { c.setNonBlocking() }
        readNB = { try c.readNB(maxBytes: $0) }
        writeNB = { try c.writeNB($0) }
    }

    init(fd: Int32, read: @escaping (Int) throws -> Data, write: @escaping (Data) throws -> Void,
         setNonBlocking: @escaping () -> Void = {},
         readNB: ((Int) throws -> StreamReadOutcome)? = nil,
         writeNB: ((Data) throws -> Int)? = nil) {
        self.fd = fd
        self.read = read
        self.write = write
        self.setNonBlocking = setNonBlocking
        self.readNB = readNB ?? { n in
            let d = try read(n)
            return d.isEmpty ? .eof : .bytes(d)
        }
        self.writeNB = writeNB ?? { d in try write(d); return d.count }
    }
}

enum WireError: Error, CustomStringConvertible {
    case closed
    case protocolViolation(String)
    case authFailed(String)
    case tooLarge(Int)
    case upstream(String)

    var description: String {
        switch self {
        case .closed: return "connection closed"
        case .protocolViolation(let s): return "protocol violation: \(s)"
        case .authFailed(let s): return "authentication failed: \(s)"
        case .tooLarge(let n): return "message too large (\(n) bytes)"
        case .upstream(let s): return s
        }
    }
}

/// Buffered blocking reads over a `WireEnd`, for the handshake phase (before
/// the relay pump takes the stream over). `leftover` hands any bytes read
/// past the handshake to the pump.
final class WireReader {
    private let end: WireEnd
    private var buf = Data()
    /// Most a single read may ask for — a hostile peer can't make us allocate
    /// a declared length up front.
    static let maxMessage = 64 * 1024 * 1024

    init(_ end: WireEnd) { self.end = end }

    func exact(_ n: Int) throws -> Data {
        guard n >= 0, n <= Self.maxMessage else { throw WireError.tooLarge(n) }
        while buf.count < n {
            let d = try end.read(64 * 1024)
            if d.isEmpty { throw WireError.closed }
            buf.append(d)
        }
        let out = Data(buf.prefix(n))
        buf.removeFirst(n)
        return out
    }

    /// The bytes read but not consumed. Empties the reader.
    func takeLeftover() -> Data {
        let d = buf
        buf = Data()
        return d
    }

    var hasBuffered: Bool { !buf.isEmpty }
}

extension Data {
    func be32(at i: Int) -> UInt32 {
        let b = self.startIndex + i
        return UInt32(self[b]) << 24 | UInt32(self[b + 1]) << 16 | UInt32(self[b + 2]) << 8 | UInt32(self[b + 3])
    }
    func be16(at i: Int) -> UInt16 {
        let b = self.startIndex + i
        return UInt16(self[b]) << 8 | UInt16(self[b + 1])
    }
    func le16(at i: Int) -> UInt16 {
        let b = self.startIndex + i
        return UInt16(self[b]) | UInt16(self[b + 1]) << 8
    }
    func le24(at i: Int) -> Int {
        let b = self.startIndex + i
        return Int(self[b]) | Int(self[b + 1]) << 8 | Int(self[b + 2]) << 16
    }
    func le32(at i: Int) -> UInt32 {
        let b = self.startIndex + i
        return UInt32(self[b]) | UInt32(self[b + 1]) << 8 | UInt32(self[b + 2]) << 16 | UInt32(self[b + 3]) << 24
    }
    mutating func appendBE32(_ v: UInt32) {
        append(contentsOf: [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)])
    }
    mutating func appendBE16(_ v: UInt16) {
        append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xff)])
    }
    mutating func appendLE16(_ v: UInt16) { append(contentsOf: [UInt8(v & 0xff), UInt8(v >> 8)]) }
    mutating func appendLE24(_ v: Int) {
        append(contentsOf: [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff)])
    }
    mutating func appendLE32(_ v: UInt32) {
        append(contentsOf: [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24 & 0xff)])
    }
    mutating func appendCString(_ s: String) {
        append(Data(s.utf8)); append(0)
    }
}

/// Constant-time comparison for secrets.
func wireConstantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}
