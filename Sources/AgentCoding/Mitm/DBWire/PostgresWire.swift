import Foundation
import CommonCrypto
import CryptoKit

/// PostgreSQL frontend/backend protocol 3.0: the pieces the wire proxy needs.
/// See https://www.postgresql.org/docs/current/protocol-message-formats.html
enum PGWire {
    static let protocol30: UInt32 = 196_608          // 3 << 16
    static let sslRequestCode: UInt32 = 80_877_103
    static let gssEncRequestCode: UInt32 = 80_877_104
    static let cancelRequestCode: UInt32 = 80_877_102

    /// A typed message (everything after the startup packet).
    struct Message: Equatable {
        var type: UInt8
        var body: Data

        var encoded: Data {
            var d = Data([type])
            d.appendBE32(UInt32(body.count + 4))
            d.append(body)
            return d
        }
    }

    /// The untyped first packet of a connection.
    enum StartupPacket: Equatable {
        case ssl
        case gssEnc
        case cancel(pid: UInt32, key: Data)
        case startup(major: UInt16, minor: UInt16, params: [(String, String)])

        static func == (a: StartupPacket, b: StartupPacket) -> Bool {
            switch (a, b) {
            case (.ssl, .ssl), (.gssEnc, .gssEnc): return true
            case let (.cancel(p1, k1), .cancel(p2, k2)): return p1 == p2 && k1 == k2
            case let (.startup(a1, b1, p1), .startup(a2, b2, p2)):
                return a1 == a2 && b1 == b2 && p1.elementsEqual(p2, by: { $0 == $1 })
            default: return false
            }
        }
    }

    /// Read one startup-phase packet (length-prefixed, no type byte).
    static func readStartupPacket(_ r: WireReader) throws -> StartupPacket {
        let len = Int(try r.exact(4).be32(at: 0))
        guard len >= 8, len <= 10_000 else { throw WireError.protocolViolation("startup length \(len)") }
        let body = try r.exact(len - 4)
        return try parseStartupBody(body)
    }

    static func parseStartupBody(_ body: Data) throws -> StartupPacket {
        let code = body.be32(at: 0)
        switch code {
        case sslRequestCode: return .ssl
        case gssEncRequestCode: return .gssEnc
        case cancelRequestCode:
            guard body.count >= 12 else { throw WireError.protocolViolation("short cancel request") }
            return .cancel(pid: body.be32(at: 4), key: Data(body.dropFirst(8)))
        default:
            let major = UInt16(code >> 16), minor = UInt16(code & 0xffff)
            guard major == 3 else { throw WireError.protocolViolation("unsupported protocol \(major).\(minor)") }
            var params: [(String, String)] = []
            var fields = body.dropFirst(4).split(separator: 0, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            // Trailing terminator (and the empty element after it).
            while fields.last == "" { fields.removeLast() }
            guard fields.count % 2 == 0 else { throw WireError.protocolViolation("odd startup parameters") }
            var i = 0
            while i < fields.count { params.append((fields[i], fields[i + 1])); i += 2 }
            return .startup(major: major, minor: minor, params: params)
        }
    }

    static func encodeStartup(params: [(String, String)]) -> Data {
        var body = Data()
        body.appendBE32(protocol30)
        for (k, v) in params { body.appendCString(k); body.appendCString(v) }
        body.append(0)
        var d = Data()
        d.appendBE32(UInt32(body.count + 4))
        d.append(body)
        return d
    }

    static func encodeSSLRequest() -> Data {
        var d = Data(); d.appendBE32(8); d.appendBE32(sslRequestCode); return d
    }

    static func encodeCancel(pid: UInt32, key: Data) -> Data {
        var d = Data(); d.appendBE32(UInt32(12 + key.count)); d.appendBE32(cancelRequestCode)
        d.appendBE32(pid); d.append(key); return d
    }

    /// Read one typed message.
    static func readMessage(_ r: WireReader) throws -> Message {
        let head = try r.exact(5)
        let len = Int(head.be32(at: 1))
        guard len >= 4 else { throw WireError.protocolViolation("message length \(len)") }
        let body = try r.exact(len - 4)
        return Message(type: head[head.startIndex], body: body)
    }

    // MARK: Builders (backend → guest)

    static func authOK() -> Message { auth(0) }
    static func authCleartext() -> Message { auth(3) }
    private static func auth(_ code: UInt32) -> Message {
        var b = Data(); b.appendBE32(code); return Message(type: UInt8(ascii: "R"), body: b)
    }

    /// An ErrorResponse. `code` is a SQLSTATE.
    static func error(_ message: String, code: String = "42501", severity: String = "ERROR",
                      detail: String? = nil) -> Message {
        var b = Data()
        b.append(UInt8(ascii: "S")); b.appendCString(severity)
        b.append(UInt8(ascii: "V")); b.appendCString(severity)
        b.append(UInt8(ascii: "C")); b.appendCString(code)
        b.append(UInt8(ascii: "M")); b.appendCString(message)
        if let detail { b.append(UInt8(ascii: "D")); b.appendCString(detail) }
        b.append(0)
        return Message(type: UInt8(ascii: "E"), body: b)
    }

    /// NegotiateProtocolVersion: the newest minor we speak (0) and the
    /// `_pq_.` options we didn't recognise.
    static func negotiateProtocolVersion(unrecognized: [String]) -> Message {
        var b = Data(); b.appendBE32(protocol30); b.appendBE32(UInt32(unrecognized.count))
        for o in unrecognized { b.appendCString(o) }
        return Message(type: UInt8(ascii: "v"), body: b)
    }

    /// The fields of an ErrorResponse / NoticeResponse body.
    static func errorFields(_ body: Data) -> [Character: String] {
        var out: [Character: String] = [:]
        var i = body.startIndex
        while i < body.endIndex, body[i] != 0 {
            let t = Character(UnicodeScalar(body[i]))
            i += 1
            guard let z = body[i...].firstIndex(of: 0) else { break }
            out[t] = String(decoding: body[i..<z], as: UTF8.self)
            i = z + 1
        }
        return out
    }

    /// The query text of a 'Q' (simple query) or 'P' (Parse) body; Parse also
    /// yields its statement name.
    static func queryText(_ m: Message) -> (statement: String?, sql: String)? {
        switch m.type {
        case UInt8(ascii: "Q"):
            let z = m.body.firstIndex(of: 0) ?? m.body.endIndex
            return (nil, String(decoding: m.body[m.body.startIndex..<z], as: UTF8.self))
        case UInt8(ascii: "P"):
            guard let z1 = m.body.firstIndex(of: 0) else { return nil }
            let name = String(decoding: m.body[m.body.startIndex..<z1], as: UTF8.self)
            let rest = m.body[(z1 + 1)...]
            let z2 = rest.firstIndex(of: 0) ?? rest.endIndex
            return (name, String(decoding: rest[rest.startIndex..<z2], as: UTF8.self))
        default:
            return nil
        }
    }

    /// Replace a 'Q' or 'P' message's SQL with `sql`, keeping a Parse's
    /// statement name and declared parameter types.
    static func replacingQuery(_ m: Message, with sql: String) -> Message {
        if m.type == UInt8(ascii: "Q") {
            var b = Data(); b.appendCString(sql)
            return Message(type: m.type, body: b)
        }
        guard let z1 = m.body.firstIndex(of: 0) else { return m }
        let rest = m.body[(z1 + 1)...]
        guard let z2 = rest.firstIndex(of: 0) else { return m }
        var b = Data(m.body[m.body.startIndex...z1])
        b.appendCString(sql)
        b.append(m.body[(z2 + 1)...])
        return Message(type: m.type, body: b)
    }

    /// A statement that fails on the server with `message` — what a blocked
    /// statement is replaced by, so the server (not the proxy) produces the
    /// error and the protocol's state (transaction status, the extended
    /// protocol's skip-to-Sync) stays exactly as the client expects.
    static func raisingStatement(_ message: String) -> String {
        // Dollar-quote with a tag that can't appear in the message.
        let clean = message.replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: "\0", with: "")
        let quoted = "'" + clean.replacingOccurrences(of: "'", with: "''") + "'"
        return "DO $bromure$BEGIN RAISE EXCEPTION USING MESSAGE = \(quoted), ERRCODE = 'insufficient_privilege'; END$bromure$"
    }

    /// The statement a blocked Parse is replaced by: it fails while the
    /// server parses it (an unknown-typed literal is cast right then), so the
    /// error comes back exactly where the client's own Parse would have
    /// failed — before its Bind, whatever parameters that carries — and the
    /// server skips to the Sync as the client expects.
    static func failingParseStatement(_ message: String) -> String {
        let clean = message.replacingOccurrences(of: "\0", with: "")
        return "SELECT '" + clean.replacingOccurrences(of: "'", with: "''") + "'::pg_catalog.int4"
    }

    // MARK: Upstream authentication

    /// md5 password hash for `AuthenticationMD5Password`.
    static func md5Password(user: String, password: String, salt: Data) -> String {
        func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }
        let inner = hex(Insecure.MD5.hash(data: Data((password + user).utf8)))
        var outer = Data(inner.utf8); outer.append(salt)
        return "md5" + hex(Insecure.MD5.hash(data: outer))
    }
}

/// SCRAM-SHA-256 client (RFC 5802 / RFC 7677), without channel binding.
struct SCRAMClient {
    let password: String
    let clientNonce: String
    private(set) var clientFirstBare = ""
    private(set) var serverSignature = Data()

    init(password: String, clientNonce: String? = nil) {
        self.password = password
        if let clientNonce {
            self.clientNonce = clientNonce
        } else {
            var bytes = [UInt8](repeating: 0, count: 18)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            self.clientNonce = Data(bytes).base64EncodedString()
        }
    }

    /// client-first-message (with the "n,," GS2 header). Postgres ignores the
    /// SCRAM user name (it uses the startup packet's), so it's empty.
    mutating func clientFirst(user: String = "") -> String {
        clientFirstBare = "n=\(user),r=\(clientNonce)"
        return "n,," + clientFirstBare
    }

    /// client-final-message for `serverFirst`.
    mutating func clientFinal(serverFirst: String) throws -> String {
        var attrs: [Character: String] = [:]
        for part in serverFirst.split(separator: ",") {
            guard let eq = part.firstIndex(of: "="), let key = part.first else { continue }
            attrs[key] = String(part[part.index(after: eq)...])
        }
        guard let nonce = attrs["r"], nonce.hasPrefix(clientNonce), nonce.count > clientNonce.count,
              let saltB64 = attrs["s"], let salt = Data(base64Encoded: saltB64),
              let iterStr = attrs["i"], let iterations = Int(iterStr), iterations > 0
        else { throw WireError.authFailed("malformed SCRAM server-first message") }
        // A hostile server could ask for billions of rounds to wedge the proxy.
        guard iterations <= 10_000_000 else { throw WireError.authFailed("SCRAM iteration count too high") }

        let salted = try Self.pbkdf2(password: Self.saslPrep(password), salt: salt, iterations: iterations)
        let clientKey = Self.hmac(salted, "Client Key")
        let storedKey = Data(SHA256.hash(data: clientKey))
        let withoutProof = "c=biws,r=\(nonce)"
        let authMessage = "\(clientFirstBare),\(serverFirst),\(withoutProof)"
        let clientSignature = Self.hmac(storedKey, authMessage)
        let proof = Data(zip(clientKey, clientSignature).map { $0 ^ $1 })
        let serverKey = Self.hmac(salted, "Server Key")
        serverSignature = Self.hmac(serverKey, authMessage)
        return "\(withoutProof),p=\(proof.base64EncodedString())"
    }

    /// Check the server's proof of knowing the password (server-final-message).
    func verifyServerFinal(_ serverFinal: String) throws {
        if serverFinal.hasPrefix("e=") {
            throw WireError.authFailed("SCRAM error from server: \(serverFinal.dropFirst(2))")
        }
        guard let v = serverFinal.split(separator: ",").first(where: { $0.hasPrefix("v=") }),
              let sig = Data(base64Encoded: String(v.dropFirst(2))),
              wireConstantTimeEqual(sig, serverSignature)
        else { throw WireError.authFailed("SCRAM server signature mismatch") }
    }

    static func hmac(_ key: Data, _ msg: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
    }

    static func pbkdf2(password: String, salt: Data, iterations: Int) throws -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        let pw = Array(password.utf8)
        let rc = salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                 pw.map { Int8(bitPattern: $0) }, pw.count,
                                 s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                                 &out, out.count)
        }
        guard rc == kCCSuccess else { throw WireError.authFailed("PBKDF2 failed (\(rc))") }
        return Data(out)
    }

    /// The subset of SASLprep (RFC 4013) Postgres applies that matters in
    /// practice: non-ASCII spaces map to a space, "commonly mapped to nothing"
    /// characters are removed, the result is NFKC-normalised. Like libpq, a
    /// password that fails preparation is used as is.
    static func saslPrep(_ s: String) -> String {
        if s.unicodeScalars.allSatisfy({ $0.isASCII }) { return s }
        let nothing: Set<UInt32> = [0x00AD, 0x034F, 0x1806, 0x180B, 0x180C, 0x180D, 0x200B, 0x200C, 0x200D,
                                    0x2060, 0xFE00, 0xFE01, 0xFE02, 0xFE03, 0xFE04, 0xFE05, 0xFE06, 0xFE07,
                                    0xFE08, 0xFE09, 0xFE0A, 0xFE0B, 0xFE0C, 0xFE0D, 0xFE0E, 0xFE0F, 0xFEFF]
        var scalars = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if nothing.contains(u.value) { continue }
            if u.properties.generalCategory == .spaceSeparator { scalars.append(" ") } else { scalars.append(u) }
        }
        return String(scalars).precomposedStringWithCompatibilityMapping
    }
}
