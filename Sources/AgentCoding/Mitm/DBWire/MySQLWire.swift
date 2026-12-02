import Foundation
import CryptoKit
import Security

/// MySQL client/server protocol (MySQL 5.7+/8.x, MariaDB): the pieces the
/// wire proxy needs. See https://dev.mysql.com/doc/dev/mysql-server/latest/PAGE_PROTOCOL.html
enum MySQLWire {
    // Capability flags.
    static let longPassword: UInt32       = 1 << 0
    static let foundRows: UInt32          = 1 << 1
    static let longFlag: UInt32           = 1 << 2
    static let connectWithDB: UInt32      = 1 << 3
    static let noSchema: UInt32           = 1 << 4
    static let compress: UInt32           = 1 << 5
    static let odbc: UInt32               = 1 << 6
    static let localFiles: UInt32         = 1 << 7
    static let ignoreSpace: UInt32        = 1 << 8
    static let protocol41: UInt32         = 1 << 9
    static let interactive: UInt32        = 1 << 10
    static let ssl: UInt32                = 1 << 11
    static let ignoreSigpipe: UInt32      = 1 << 12
    static let transactions: UInt32       = 1 << 13
    static let reserved: UInt32           = 1 << 14
    static let secureConnection: UInt32   = 1 << 15
    static let multiStatements: UInt32    = 1 << 16
    static let multiResults: UInt32       = 1 << 17
    static let psMultiResults: UInt32     = 1 << 18
    static let pluginAuth: UInt32         = 1 << 19
    static let connectAttrs: UInt32       = 1 << 20
    static let pluginAuthLenenc: UInt32   = 1 << 21
    static let canHandleExpired: UInt32   = 1 << 22
    static let sessionTrack: UInt32       = 1 << 23
    static let deprecateEOF: UInt32       = 1 << 24

    /// What the proxy lets the two sides negotiate. Left out: compression
    /// (zlib/zstd — the relay reads plain packets), query attributes (they
    /// change COM_QUERY's layout), optional result-set metadata, multi-factor
    /// auth and the capability extension.
    static let relayable: UInt32 = longPassword | foundRows | longFlag | connectWithDB | noSchema | odbc
        | localFiles | ignoreSpace | protocol41 | interactive | ignoreSigpipe | transactions | reserved
        | secureConnection | multiStatements | multiResults | psMultiResults | pluginAuth | connectAttrs
        | pluginAuthLenenc | canHandleExpired | sessionTrack | deprecateEOF
    /// What a server must offer for the proxy to work with it.
    static let required: UInt32 = protocol41 | secureConnection | pluginAuth

    // Commands.
    static let comQuit: UInt8 = 0x01
    static let comInitDB: UInt8 = 0x02
    static let comQuery: UInt8 = 0x03
    static let comFieldList: UInt8 = 0x04
    static let comStatistics: UInt8 = 0x09
    static let comPing: UInt8 = 0x0e
    static let comChangeUser: UInt8 = 0x11
    static let comBinlogDump: UInt8 = 0x12
    static let comTableDump: UInt8 = 0x13
    static let comRegisterSlave: UInt8 = 0x15
    static let comStmtPrepare: UInt8 = 0x16
    static let comStmtExecute: UInt8 = 0x17
    static let comStmtSendLongData: UInt8 = 0x18
    static let comStmtClose: UInt8 = 0x19
    static let comStmtReset: UInt8 = 0x1a
    static let comSetOption: UInt8 = 0x1b
    static let comStmtFetch: UInt8 = 0x1c
    static let comBinlogDumpGTID: UInt8 = 0x1e
    static let comResetConnection: UInt8 = 0x1f
    /// COM_CLONE (MySQL 8 clone plugin). MariaDB's COM_STMT_BULK_EXECUTE
    /// is 0xFA and runs a statement judged when it was prepared.
    static let comClone: UInt8 = 0x20

    static let maxPayload = 0xFF_FFFF

    struct Packet: Equatable {
        var seq: UInt8
        var payload: Data
        var encoded: Data {
            var d = Data()
            d.appendLE24(payload.count)
            d.append(seq)
            d.append(payload)
            return d
        }
    }

    /// Read one physical packet.
    static func readPacket(_ r: WireReader) throws -> Packet {
        let head = try r.exact(4)
        let len = head.le24(at: 0)
        return Packet(seq: head[head.startIndex + 3], payload: try r.exact(len))
    }

    /// Encode a logical payload as one or more physical packets (split at
    /// 16 MiB - 1), numbered from `seq`.
    static func encode(_ payload: Data, seq: UInt8) -> Data {
        var out = Data()
        var s = seq
        var off = 0
        repeat {
            let n = min(maxPayload, payload.count - off)
            out.appendLE24(n); out.append(s)
            out.append(payload[(payload.startIndex + off)..<(payload.startIndex + off + n)])
            off += n
            s &+= 1
            if n < maxPayload { break }
        } while true
        return out
    }

    // MARK: Handshake

    struct Greeting {
        var serverVersion: String
        var connectionID: UInt32
        var scramble: Data           // 20 bytes
        var capabilities: UInt32
        var charset: UInt8
        var status: UInt16
        var authPlugin: String

        static func parse(_ p: Data) throws -> Greeting {
            var i = p.startIndex
            guard p.count > 1, p[i] == 10 else {
                if p.first == 0xFF { throw WireError.upstream("server refused: \(MySQLWire.errMessage(p))") }
                throw WireError.protocolViolation("unsupported handshake version")
            }
            i += 1
            guard let z = p[i...].firstIndex(of: 0) else { throw WireError.protocolViolation("greeting") }
            let version = String(decoding: p[i..<z], as: UTF8.self)
            i = z + 1
            guard p.endIndex - i >= 4 + 8 + 1 + 2 + 1 + 2 + 2 + 1 + 10 else {
                throw WireError.protocolViolation("short greeting")
            }
            let connID = p.le32(at: i - p.startIndex); i += 4
            var scramble = Data(p[i..<(i + 8)]); i += 8
            i += 1   // filler
            var caps = UInt32(p.le16(at: i - p.startIndex)); i += 2
            let charset = p[i]; i += 1
            let status = p.le16(at: i - p.startIndex); i += 2
            caps |= UInt32(p.le16(at: i - p.startIndex)) << 16; i += 2
            let authLen = Int(p[i]); i += 1
            i += 10  // reserved (MariaDB keeps its extended capabilities here)
            if caps & MySQLWire.secureConnection != 0 {
                let n = max(13, authLen - 8)
                guard p.endIndex - i >= n else { throw WireError.protocolViolation("short scramble") }
                scramble.append(p[i..<(i + n)])
                i += n
                // The part-2 scramble is NUL-terminated (12 bytes + NUL).
                while scramble.last == 0 { scramble.removeLast() }
            }
            var plugin = "mysql_native_password"
            if caps & MySQLWire.pluginAuth != 0, i < p.endIndex {
                let z2 = p[i...].firstIndex(of: 0) ?? p.endIndex
                plugin = String(decoding: p[i..<z2], as: UTF8.self)
            }
            return Greeting(serverVersion: version, connectionID: connID, scramble: scramble,
                            capabilities: caps, charset: charset, status: status, authPlugin: plugin)
        }

        func encode() -> Data {
            var d = Data([10])
            d.appendCString(serverVersion)
            d.appendLE32(connectionID)
            d.append(scramble.prefix(8))
            d.append(0)
            d.appendLE16(UInt16(capabilities & 0xffff))
            d.append(charset)
            d.appendLE16(status)
            d.appendLE16(UInt16(capabilities >> 16))
            d.append(UInt8(scramble.count + 1))
            d.append(Data(repeating: 0, count: 10))
            d.append(scramble.dropFirst(8))
            d.append(0)
            d.appendCString(authPlugin)
            return d
        }
    }

    struct HandshakeResponse {
        var capabilities: UInt32
        var maxPacket: UInt32
        var charset: UInt8
        var user: String
        var authResponse: Data
        var database: String?
        var authPlugin: String?
        /// Raw connection attributes (the length-encoded block), passed through.
        var attributes: Data?

        /// The 32-byte SSLRequest is the head of a response with CLIENT_SSL.
        static func isSSLRequest(_ p: Data) -> Bool {
            p.count == 32 && p.le32(at: 0) & MySQLWire.ssl != 0
        }

        static func parse(_ p: Data) throws -> HandshakeResponse {
            guard p.count >= 32 else { throw WireError.protocolViolation("short handshake response") }
            let caps = p.le32(at: 0)
            guard caps & MySQLWire.protocol41 != 0 else {
                throw WireError.protocolViolation("pre-4.1 client")
            }
            var i = p.startIndex + 32
            func cstring() throws -> String {
                guard let z = p[i...].firstIndex(of: 0) else { throw WireError.protocolViolation("unterminated string") }
                defer { i = z + 1 }
                return String(decoding: p[i..<z], as: UTF8.self)
            }
            let user = try cstring()
            var auth = Data()
            if caps & MySQLWire.pluginAuthLenenc != 0 {
                let (n, used) = try MySQLWire.lenenc(p, at: i)
                i += used
                guard n <= p.endIndex - i else { throw WireError.protocolViolation("auth length") }
                auth = Data(p[i..<(i + n)]); i += n
            } else if caps & MySQLWire.secureConnection != 0 {
                guard i < p.endIndex else { throw WireError.protocolViolation("auth length") }
                let n = Int(p[i]); i += 1
                guard n <= p.endIndex - i else { throw WireError.protocolViolation("auth length") }
                auth = Data(p[i..<(i + n)]); i += n
            } else {
                auth = Data(try cstring().utf8)
            }
            var db: String?
            if caps & MySQLWire.connectWithDB != 0, i < p.endIndex { db = try cstring() }
            var plugin: String?
            if caps & MySQLWire.pluginAuth != 0, i < p.endIndex { plugin = try cstring() }
            var attrs: Data?
            if caps & MySQLWire.connectAttrs != 0, i < p.endIndex {
                let (n, used) = try MySQLWire.lenenc(p, at: i)
                guard n <= p.endIndex - i - used else { throw WireError.protocolViolation("attributes length") }
                attrs = Data(p[i..<(i + used + n)])
                i += used + n
            }
            return HandshakeResponse(capabilities: caps, maxPacket: p.le32(at: 4), charset: p[p.startIndex + 8],
                                     user: user, authResponse: auth, database: db, authPlugin: plugin,
                                     attributes: attrs)
        }

        func encodeSSLRequest() -> Data {
            var d = Data()
            d.appendLE32(capabilities | MySQLWire.ssl)
            d.appendLE32(maxPacket)
            d.append(charset)
            d.append(Data(repeating: 0, count: 23))
            return d
        }

        func encode() -> Data {
            var d = encodeSSLRequest()
            d.replaceSubrange(0..<4, with: { var c = Data(); c.appendLE32(capabilities); return c }())
            d.appendCString(user)
            if capabilities & MySQLWire.pluginAuthLenenc != 0 {
                d.append(MySQLWire.lenencInt(authResponse.count)); d.append(authResponse)
            } else {
                d.append(UInt8(min(authResponse.count, 255))); d.append(authResponse.prefix(255))
            }
            if capabilities & MySQLWire.connectWithDB != 0 { d.appendCString(database ?? "") }
            if capabilities & MySQLWire.pluginAuth != 0 { d.appendCString(authPlugin ?? "") }
            if capabilities & MySQLWire.connectAttrs != 0 {
                d.append(attributes ?? MySQLWire.lenencInt(0))
            }
            return d
        }
    }

    static func lenenc(_ p: Data, at i: Int) throws -> (Int, Int) {
        guard i < p.endIndex else { throw WireError.protocolViolation("lenenc") }
        let b = p[i]
        func need(_ n: Int) throws { if p.endIndex - i < n + 1 { throw WireError.protocolViolation("lenenc") } }
        switch b {
        case 0..<0xfb: return (Int(b), 1)
        case 0xfc: try need(2); return (Int(p.le16(at: i + 1 - p.startIndex)), 3)
        case 0xfd: try need(3); return (p.le24(at: i + 1 - p.startIndex), 4)
        case 0xfe:
            try need(8)
            let lo = Int(p.le32(at: i + 1 - p.startIndex)), hi = Int(p.le32(at: i + 5 - p.startIndex))
            guard hi == 0, lo <= Int(Int32.max) else { throw WireError.tooLarge(lo) }
            return (lo, 9)
        default: throw WireError.protocolViolation("lenenc prefix \(b)")
        }
    }

    static func lenencInt(_ n: Int) -> Data {
        var d = Data()
        if n < 0xfb { d.append(UInt8(n)) }
        else if n < 1 << 16 { d.append(0xfc); d.appendLE16(UInt16(n)) }
        else if n < 1 << 24 { d.append(0xfd); d.appendLE24(n) }
        else { d.append(0xfe); d.appendLE32(UInt32(truncatingIfNeeded: n)); d.appendLE32(UInt32(truncatingIfNeeded: n >> 32)) }
        return d
    }

    // MARK: Packets

    static func ok(status: UInt16 = 0x0002) -> Data {
        var d = Data([0x00, 0x00, 0x00])
        d.appendLE16(status)
        d.appendLE16(0)
        return d
    }

    static func err(code: UInt16 = 1045, state: String = "28000", message: String) -> Data {
        var d = Data([0xFF])
        d.appendLE16(code)
        d.append(UInt8(ascii: "#"))
        d.append(Data(state.utf8.prefix(5)))
        d.append(Data(message.utf8))
        return d
    }

    static func errMessage(_ p: Data) -> String {
        guard p.count > 3, p.first == 0xFF else { return "" }
        var body = p.dropFirst(3)
        if body.first == UInt8(ascii: "#") { body = body.dropFirst(6) }
        return String(decoding: body, as: UTF8.self)
    }

    static func authSwitch(plugin: String, data: Data) -> Data {
        var d = Data([0xFE])
        d.appendCString(plugin)
        d.append(data)
        d.append(0)
        return d
    }

    /// A statement that fails on the server with `message`: what a blocked
    /// command is replaced by, so the server answers it in order (an ERR
    /// packet, just as for a refused statement) even when the client
    /// pipelines commands.
    static func raisingStatement(_ message: String) -> String {
        // MESSAGE_TEXT holds at most 128 characters.
        let m = String(message.prefix(120)).replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "'", with: "''")
        return "SIGNAL SQLSTATE '42000' SET MESSAGE_TEXT = '\(m)', MYSQL_ERRNO = 1142"
    }

    // MARK: Auth scrambles

    /// mysql_native_password: SHA1(pw) XOR SHA1(scramble + SHA1(SHA1(pw))).
    static func nativePassword(_ password: String, scramble: Data) -> Data {
        guard !password.isEmpty else { return Data() }
        let s1 = Data(Insecure.SHA1.hash(data: Data(password.utf8)))
        let s2 = Data(Insecure.SHA1.hash(data: s1))
        var m = Data(scramble.prefix(20)); m.append(s2)
        let s3 = Data(Insecure.SHA1.hash(data: m))
        return Data(zip(s1, s3).map { $0 ^ $1 })
    }

    /// caching_sha2_password fast path:
    /// SHA256(pw) XOR SHA256(SHA256(SHA256(pw)) + scramble).
    static func cachingSHA2(_ password: String, scramble: Data) -> Data {
        guard !password.isEmpty else { return Data() }
        let s1 = Data(SHA256.hash(data: Data(password.utf8)))
        let s2 = Data(SHA256.hash(data: s1))
        var m = s2; m.append(scramble.prefix(20))
        let s3 = Data(SHA256.hash(data: m))
        return Data(zip(s1, s3).map { $0 ^ $1 })
    }

    /// The auth response a client computes for `plugin`, nil for a plugin the
    /// proxy doesn't speak.
    static func authResponse(plugin: String, password: String, scramble: Data, secure: Bool) -> Data? {
        switch plugin {
        case "mysql_native_password": return nativePassword(password, scramble: scramble)
        case "caching_sha2_password": return cachingSHA2(password, scramble: scramble)
        // Cleartext and sha256's first message only over TLS; without it,
        // sha256 asks for the server's key (a lone 0x01).
        case "mysql_clear_password": return secure ? Data(password.utf8) + Data([0]) : nil
        case "sha256_password": return secure ? Data(password.utf8) + Data([0]) : Data([1])
        default: return nil
        }
    }

    /// RSA-OAEP(SHA-1) of (password + NUL) XOR scramble, for caching_sha2 /
    /// sha256 full authentication without TLS.
    static func rsaEncryptedPassword(_ password: String, scramble: Data, publicKeyPEM: String) throws -> Data {
        var pw = Data(password.utf8); pw.append(0)
        let s = scramble.prefix(20)
        guard !s.isEmpty else { throw WireError.authFailed("empty scramble") }
        let xored = Data(pw.enumerated().map { $0.element ^ s[s.startIndex + $0.offset % s.count] })
        let b64 = String(publicKeyPEM.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("-----") }.joined()
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") })
        guard var der = Data(base64Encoded: b64) else { throw WireError.authFailed("bad server public key") }
        // SubjectPublicKeyInfo → strip the header so Security gets PKCS#1.
        if let pkcs1 = Self.pkcs1FromSPKI(der) { der = pkcs1 }
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        var cfErr: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, &cfErr) else {
            throw WireError.authFailed("unusable server public key")
        }
        guard let enc = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, xored as CFData, &cfErr) else {
            throw WireError.authFailed("RSA encryption failed")
        }
        return enc as Data
    }

    /// The RSAPublicKey inside a SubjectPublicKeyInfo DER, nil if `der`
    /// isn't one (it may already be PKCS#1).
    static func pkcs1FromSPKI(_ der: Data) -> Data? {
        let b = [UInt8](der)
        func readLen(_ i: inout Int) -> Int? {
            guard i < b.count else { return nil }
            var n = Int(b[i]); i += 1
            if n & 0x80 != 0 {
                let k = n & 0x7f
                guard k <= 4, i + k <= b.count else { return nil }
                n = 0
                for _ in 0..<k { n = n << 8 | Int(b[i]); i += 1 }
            }
            return n
        }
        var i = 0
        guard b.first == 0x30 else { return nil }
        i += 1
        guard readLen(&i) != nil else { return nil }
        // AlgorithmIdentifier SEQUENCE.
        guard i < b.count, b[i] == 0x30 else { return nil }
        i += 1
        guard let algLen = readLen(&i) else { return nil }
        i += algLen
        // BIT STRING.
        guard i < b.count, b[i] == 0x03 else { return nil }
        i += 1
        guard let bitLen = readLen(&i), i + bitLen <= b.count, bitLen > 1 else { return nil }
        return Data(b[(i + 1)..<(i + bitLen)])   // skip the unused-bits byte
    }

    /// A random 20-byte scramble of printable characters (what servers send;
    /// some clients mishandle NULs in it).
    static func makeScramble() -> Data {
        var bytes = [UInt8](repeating: 0, count: 20)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes.map { 0x21 + $0 % 0x5e })
    }
}
