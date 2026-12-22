import Foundation

/// One WebSocket frame, as a client writes and reads them.
public struct WebSocketFrame {
    public let opcode: UInt8
    public let payload: Data

    public init(opcode: UInt8 = 0x1, payload: Data) {
        self.opcode = opcode
        self.payload = payload
    }

    /// The other end broke the protocol, or claims more than we will buffer.
    public struct Malformed: Error {}

    /// Larger than any reply the DevTools protocol gives us (screenshots and
    /// PDFs come as one frame).
    public static let maxPayload = 256 * 1024 * 1024

    /// The frame as bytes. Client frames must be masked.
    public func masked() -> Data {
        var out = Data([0x80 | opcode])
        let length = payload.count
        if length < 126 {
            out.append(0x80 | UInt8(length))
        } else if length <= 0xFFFF {
            out.append(contentsOf: [0x80 | 126, UInt8(length >> 8), UInt8(length & 0xFF)])
        } else {
            out.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((length >> shift) & 0xFF)) }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        out.append(contentsOf: mask)
        var body = [UInt8](payload)
        for i in body.indices { body[i] ^= mask[i & 3] }
        out.append(contentsOf: body)
        return out
    }

    /// The first complete frame in `data` and the bytes it takes, or nil if
    /// more are needed.
    public static func parse(_ data: Data) throws -> (frame: WebSocketFrame, consumed: Int)? {
        func byte(_ i: Int) -> UInt8 { data[data.startIndex + i] }
        guard data.count >= 2 else { return nil }
        var length = UInt64(byte(1) & 0x7F)
        var offset = 2
        let lengthBytes = length == 126 ? 2 : length == 127 ? 8 : 0
        if lengthBytes > 0 {
            guard data.count >= 2 + lengthBytes else { return nil }
            length = (0..<lengthBytes).reduce(0) { $0 << 8 | UInt64(byte(2 + $1)) }
            offset += lengthBytes
        }
        guard length <= UInt64(maxPayload) else { throw Malformed() }
        var mask: [UInt8] = []
        if byte(1) & 0x80 != 0 {
            guard data.count >= offset + 4 else { return nil }
            mask = (0..<4).map { byte(offset + $0) }
            offset += 4
        }
        let end = offset + Int(length)
        guard data.count >= end else { return nil }
        var payload = Data(data[(data.startIndex + offset)..<(data.startIndex + end)])
        if !mask.isEmpty {
            for i in 0..<payload.count { payload[i] ^= mask[i & 3] }
        }
        return (WebSocketFrame(opcode: byte(0) & 0x0F, payload: payload), end)
    }
}
