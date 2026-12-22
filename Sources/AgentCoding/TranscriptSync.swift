import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Sync 2's conversation reads: a client says which bytes it holds and gets
/// only what came after them, compressed.
///
/// POST /agent-sessions/{id}/transcript-sync {start, end, sum, page?, background?}
///   `start..<end`: the bytes held (none: 0, 0), `sum`: their SHA-256.
///   `page`: with nothing usable held, the last `page` bytes are enough.
/// → {size, from, z?}: `z` is the zlib-compressed (base64) text from byte
///   `from` to the end, absent when there's none. `from` is `end` when what
///   the client holds still stands; anything else replaces it.
///
/// It used to be the whole conversation on every read, compressed only after
/// base64 (a third larger).
enum TranscriptSync {
    /// Part of a conversation: all of it from byte `start` on.
    struct Copy: Equatable, Sendable {
        var start = 0
        var data = Data()
        var end: Int { start + data.count }
        var isWhole: Bool { start == 0 && !data.isEmpty }
    }

    static func sum(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func request(have: Copy?, page: Int? = nil, background: Bool = false) -> [String: Any] {
        var body: [String: Any] = ["start": have?.start ?? 0, "end": have?.end ?? 0]
        if let have, !have.data.isEmpty { body["sum"] = sum(have.data) }
        if let page { body["page"] = page }
        if background { body["background"] = true }
        return body
    }

    /// The server's answer for the conversation `data`.
    static func reply(_ data: Data, to body: [String: Any], compress: (Data) -> Data?) -> [String: Any] {
        func int(_ k: String) -> Int { (body[k] as? NSNumber)?.intValue ?? 0 }
        let start = int("start"), end = int("end")
        var from = 0
        if let theirs = body["sum"] as? String, start >= 0, start < end, end <= data.count,
           sum(data.subdata(in: data.startIndex + start ..< data.startIndex + end)) == theirs {
            from = end
        } else if int("page") > 0 {
            from = data.count - tail(data, bytes: int("page")).count
        }
        var out: [String: Any] = ["size": data.count, "from": from]
        let rest = data.subdata(in: data.startIndex + from ..< data.endIndex)
        if !rest.isEmpty {
            guard let z = compress(rest) else { return ["error": "compression failed"] }
            out["z"] = z.base64EncodedString()
        }
        return out
    }

    /// The last `bytes`, from the start of a line (`SessionTranscriptCache.tail`).
    static func tail(_ data: Data, bytes: Int) -> Data {
        guard data.count > bytes else { return data }
        var cut = data.endIndex - bytes
        // The window's last line is the file's end: a cut there means the
        // last record is longer than the window — start at its beginning.
        let lastNL = data[data.startIndex..<(data.endIndex - 1)].lastIndex(of: 0x0A)
        if let lastNL, lastNL + 1 < cut { cut = lastNL + 1 }
        else if lastNL == nil { return data }
        else if cut > data.startIndex, data[cut - 1] != 0x0A,
                let nl = data[cut...].firstIndex(of: 0x0A) { cut = nl + 1 }
        return Data(data[cut...])
    }

    /// The largest conversation taken from a server.
    static let maxSize = 512 * 1024 * 1024

    /// `have` brought up to date by a server's answer; nil when it makes no
    /// sense (the caller reads the conversation anew).
    static func apply(_ reply: [String: Any], to have: Copy?, inflate: (Data) -> Data?) -> Copy? {
        guard let size = (reply["size"] as? NSNumber)?.intValue, let from = (reply["from"] as? NSNumber)?.intValue,
              from >= 0, size >= from, size <= maxSize else { return nil }
        var rest = Data()
        if let b64 = reply["z"] as? String {
            guard let z = Data(base64Encoded: b64), let d = inflate(z) else { return nil }
            rest = d
        }
        guard from + rest.count == size else { return nil }
        if let have, !have.data.isEmpty, from == have.end { return Copy(start: have.start, data: have.data + rest) }
        return Copy(start: from, data: rest)
    }
}

/// The conversations a client holds, by session: the latest used stay, up to
/// `limit` bytes. In memory only: they are another machine's.
struct TranscriptCopies {
    var limit = 96 * 1024 * 1024
    private var copies: [UUID: TranscriptSync.Copy] = [:]
    private var order: [UUID] = []

    init(limit: Int = 96 * 1024 * 1024) { self.limit = limit }

    subscript(_ id: UUID) -> TranscriptSync.Copy? { copies[id] }
    var bytes: Int { copies.values.reduce(0) { $0 + $1.data.count } }

    mutating func put(_ id: UUID, _ c: TranscriptSync.Copy) {
        copies[id] = c
        order.removeAll { $0 == id }
        order.append(id)
        // (The one just read stays, however long.)
        while bytes > limit, order.count > 1 { copies[order.removeFirst()] = nil }
    }
}
