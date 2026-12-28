import Foundation
import Glibc
import NIOConcurrencyHelpers
import NIOCore

/// A task's budget on the Linux proxy (macOS: driveTLS's spend steps and
/// relayUpstream's `spendTap`). A cloud POST to a model provider is matched
/// to its conversation (ModelSpendLedger.conversation); a conversation whose
/// task's budget is used up gets the 402 and isn't forwarded, any other has
/// its reply counted as it goes by, and recorded when the relay ends, also
/// when it breaks off. A turn the on-host engine serves isn't counted.
extension RequestReader {
    /// Whether a request past the inline cap is held whole before it's
    /// streamed on: what can be a model turn (a JSON body, not encoded, to a
    /// model provider) whose head doesn't name its conversation, so its body
    /// has to be read for it (macOS reads its spooled file, 0008). Anything
    /// else (an upload: multipart, a file) streams at once, as before. Not a
    /// body past what the conversation is read from (`SpendHold.maxRead`):
    /// holding it would find nothing.
    // @port-skip linux-only: macOS spools such a body to a file (readRequestSpooling) and reads it there
    static func spendNeedsBody(_ head: Data, host: String, length: Int?) -> Bool {
        let text = String(decoding: head, as: UTF8.self)
        guard text.hasPrefix("POST "), TraceLevel.isAIHost(host), (length ?? 0) <= SpendHold.maxRead else { return false }
        let type = SubscriptionAuthRewrite.headerValue("content-type", inHeaderSection: text)?.lowercased() ?? ""
        let media = type.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard media == "application/json" || media.hasSuffix("+json") else { return false }
        if let ce = SubscriptionAuthRewrite.headerValue("content-encoding", inHeaderSection: text)?
            .trimmingCharacters(in: .whitespaces).lowercased(), !ce.isEmpty, ce != "identity" { return false }
        return SquelchRewriter.sessionKey(headers: text) == nil
    }
}

/// A held body's bytes, on disk: a nameless file (O_TMPFILE, 0600) in the
/// daemon's own folder, so N bodies held at once cost the daemon no memory
/// and a crash leaves nothing behind. Closed (and so gone) with the last
/// reference: the request done, or the guest gone.
// @port-skip linux-only: readRequestSpooling's temp file, unnamed
final class SpendSpool {
    let fd: Int32
    private(set) var size = 0
    private var readAt = 0
    let directory: String
    /// Spools open now, by folder (tests).
    static let open = NIOLockedValueBox<[String: Int]>([:])
    // @port-skip linux-only: see SpendSpool
    static func openCount(in directory: String) -> Int { open.withLockedValue { $0[directory] ?? 0 } }

    // @port-skip linux-only: see SpendSpool
    init?(directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var f = Glibc.open(directory, Int32(0o20000000) | O_DIRECTORY | O_RDWR | O_CLOEXEC, 0o600)
        if f < 0 {
            // A file system without O_TMPFILE: a named one, unlinked at once.
            var path = Array((directory + "/spend-XXXXXX").utf8CString)
            f = mkstemp(&path)
            if f >= 0 {
                _ = fcntl(f, F_SETFD, FD_CLOEXEC)
                path.withUnsafeBufferPointer { _ = unlink($0.baseAddress!) }
            }
        }
        guard f >= 0 else { return nil }
        fd = f
        self.directory = directory
        Self.open.withLockedValue { $0[directory, default: 0] += 1 }
    }

    // @port-skip linux-only: see SpendSpool
    deinit {
        Glibc.close(fd)
        Self.open.withLockedValue { $0[directory, default: 0] -= 1 }
    }

    /// False: it couldn't be written (the disk full).
    // @port-skip linux-only: see SpendSpool
    func append(_ d: Data) -> Bool {
        d.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = pwrite(fd, raw.baseAddress! + off, raw.count - off, off_t(size + off))
                if n < 0 { if errno == EINTR { continue }; return false }
                off += n
            }
            size += off
            return true
        }
    }

    /// What a read of the spool gave: a piece, its end (all of it read),
    /// or a failure (an I/O error, or the file shorter than what was
    /// written to it), never taken for its end.
    enum Read: Equatable { case piece(Data), end, failed(Int32) }

    /// Its next piece, from the start.
    // @port-skip linux-only: see SpendSpool
    func next(_ max: Int) -> Read {
        guard readAt < size else { return .end }
        var d = Data(count: min(max, size - readAt))
        while true {
            let n = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, $0.count, off_t(readAt)) }
            if n < 0, errno == EINTR { continue }
            if n < 0 { return .failed(errno) }
            if n == 0 { return .failed(EIO) }    // shortened under it: not the end of what was written
            readAt += n
            return .piece(n == d.count ? d : d.prefix(n))
        }
    }

}

/// A held body (see `spendNeedsBody`): taken as it comes, de-chunked, into
/// its spool, until it's all there.
// @port-skip linux-only: see RequestReader.spendNeedsBody
final class SpendHold {
    /// The conversation isn't read from a body past this
    /// (SquelchRewriter.sessionKey's own limit).
    static let maxRead = 64 << 20
    let head: Data
    /// The declared length; nil: chunked.
    let length: Int?
    let spool: SpendSpool
    private var chunks = HTTPRequestFraming.ChunkStream()

    // @port-skip linux-only: see RequestReader.spendNeedsBody
    init(head: Data, length: Int?, spool: SpendSpool) {
        self.head = head
        self.length = length
        self.spool = spool
        chunks.reframes = false
    }

    enum Progress: Equatable { case more, done, broken, failed }

    /// The body's next bytes (only what's new each time).
    // @port-skip linux-only: see RequestReader.spendNeedsBody
    func take(_ bytes: Data) -> Progress {
        if let length {
            let part = bytes.prefix(length - spool.size)
            guard part.isEmpty || spool.append(Data(part)) else { return .failed }
            return spool.size >= length ? .done : .more
        }
        let out = chunks.feed(bytes)
        if chunks.isBroken { return .broken }
        guard out.isEmpty || spool.append(out) else { return .failed }
        return chunks.isDone ? .done : .more
    }

    /// The conversation its head and body name (macOS:
    /// ModelSpendLedger.conversation(request:bodyFile:), which parses the
    /// body whole): the two values it's read from are found by a scan of the
    /// spool, a piece at a time, and decided by the same rule
    /// (SquelchRewriter.sessionKey(root:)). Off the event loop.
    // @port-skip linux-only: see RequestReader.spendNeedsBody
    func conversation() -> String? {
        if let k = SquelchRewriter.sessionKey(headers: String(decoding: head, as: UTF8.self)) { return k }
        guard spool.size <= Self.maxRead else { return nil }
        var scan = TurnKeyScan()
        var at = 0
        var piece = Data(count: 1 << 20)
        while at < spool.size, !scan.failed {
            let n = piece.withUnsafeMutableBytes { pread(spool.fd, $0.baseAddress!, min($0.count, spool.size - at), off_t(at)) }
            guard n > 0 else { return nil }
            piece.withUnsafeBytes { scan.feed(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            at += n
        }
        guard let root = scan.root else { return nil }
        return SquelchRewriter.sessionKey(root: root)
    }
}

/// A held body upstream from its spool, as far as the upstream takes it
/// (the rest when it's writable again), each piece flushed as it goes: a
/// TLS upstream holds unflushed writes where its writability doesn't see
/// them, and the whole body would pile up there. A chunked one is framed
/// again (macOS sends a spooled body with its length; the head here kept
/// its chunked framing), with one last chunk, only once all of it was
/// read back.
// @port-skip linux-only: relayUpstream's upload of a spooled body, on NIO
final class SpoolPump {
    enum Outcome: Equatable {
        /// The upstream is full: called again when it's writable.
        case waiting
        /// Called from inside its own write (a flush that drained at once
        /// fires channelWritabilityChanged there): nothing done, the loop
        /// under way goes on by the upstream's writability, read again after
        /// every write. A change while it runs is no lost wake-up: that
        /// loop sees it; one after it stopped (not writable) finds it idle.
        case inside
        /// All of it sent (and its last chunk).
        case sent
        /// The upstream closed first: the rest not sent.
        case closed
        /// Its spool couldn't be read back: not sent whole, nothing more
        /// written (no last chunk).
        case failed(Int32)
    }

    let spool: SpendSpool
    let chunked: Bool
    private var pumping = false
    /// Sent, closed or failed: nothing more is written, whoever calls.
    private var over: Outcome?

    // @port-skip linux-only: see SpoolPump
    init(_ spool: SpendSpool, chunked: Bool) {
        self.spool = spool
        self.chunked = chunked
    }

    // @port-skip linux-only: see SpoolPump
    func pump(to upstream: Channel) -> Outcome {
        guard !pumping else { return .inside }
        if let over { return over }
        pumping = true
        defer { pumping = false }
        while true {
            guard upstream.isActive else { over = .closed; return .closed }
            guard upstream.isWritable else { return .waiting }
            switch spool.next(256 << 10) {
            case .end:
                over = .sent
                if chunked { upstream.write(upstream.allocator.buffer(string: "0\r\n\r\n"), promise: nil) }
                upstream.flush()
                return .sent
            case .failed(let e):
                over = .failed(e)
                return .failed(e)
            case .piece(let d):
                let out = chunked ? Data((String(d.count, radix: 16) + "\r\n").utf8) + d + Data("\r\n".utf8) : d
                upstream.writeAndFlush(upstream.allocator.buffer(bytes: out), promise: nil)
            }
        }
    }
}

/// The values of a JSON body a conversation is told by (`prompt_cache_key`,
/// `metadata.user_id`), found without parsing the body: its strings, objects
/// and arrays followed byte by byte, only short keys and values at those
/// two places kept. `root`: them, as SquelchRewriter.sessionKey(root:) reads
/// a parsed body. Not a JSON body (nothing at the top but an object): nil.
// @port-skip linux-only: see SpendHold.conversation
struct TurnKeyScan {
    /// Longest literal kept (an id is at most 80; Claude's user_id, JSON, more).
    static let maxLiteral = 4096
    private(set) var failed = false
    private var stack: [UInt8] = []          // "{" or "["
    private var started = false
    private var inString = false
    private var escaped = false
    /// The string under way, while it's short enough to keep.
    private var literal: [UInt8]? = nil
    /// In an object: the next string is a key.
    private var expectKey = false
    private var key: [UInt8]? = nil
    /// The key of the object each level of `stack` is the value of.
    private var path: [[UInt8]?] = []
    private var cacheKey: String?
    private var userID: String?

    // @port-skip linux-only: see TurnKeyScan
    var root: [String: Any]? {
        guard started, !failed else { return nil }
        var r: [String: Any] = [:]
        if let cacheKey { r["prompt_cache_key"] = cacheKey }
        if let userID { r["metadata"] = ["user_id": userID] }
        return r
    }

    // @port-skip linux-only: see TurnKeyScan
    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        for c in bytes where !failed {
            if inString {
                if escaped { escaped = false; literal?.append(c); continue }
                if c == UInt8(ascii: "\\") { escaped = true; literal?.append(c); continue }
                if c == UInt8(ascii: "\"") { inString = false; endString(); continue }
                if literal != nil { if literal!.count < Self.maxLiteral { literal!.append(c) } else { literal = nil } }
                continue
            }
            switch c {
            case UInt8(ascii: " "), 0x09, 0x0a, 0x0d: break
            case UInt8(ascii: "\""):
                inString = true
                literal = []
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                if !started { started = true; guard c == UInt8(ascii: "{") else { failed = true; break } }
                path.append(stack.last == UInt8(ascii: "{") ? key : nil)
                stack.append(c)
                expectKey = c == UInt8(ascii: "{")
                key = nil
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                guard !stack.isEmpty else { failed = true; break }
                stack.removeLast()
                key = path.popLast() ?? nil
                expectKey = false
            case UInt8(ascii: ","):
                if stack.last == UInt8(ascii: "{") { expectKey = true; key = nil }
            case UInt8(ascii: ":"):
                expectKey = false
            default:
                if !started { failed = true }   // a body that isn't an object
            }
        }
    }

    // @port-skip linux-only: see TurnKeyScan
    private mutating func endString() {
        defer { literal = nil }
        guard stack.last == UInt8(ascii: "{") else { return }
        if expectKey { key = literal; expectKey = false; return }
        // A value: kept at the two places the conversation is told by.
        guard let lit = literal, let value = Self.decoded(lit) else { return }
        if stack.count == 1, key == Array("prompt_cache_key".utf8) { cacheKey = value }
        if stack.count == 2, key == Array("user_id".utf8), path.last == Array("metadata".utf8) { userID = value }
    }

    /// A string literal's text (its escapes undone, as a parser would).
    // @port-skip linux-only: see TurnKeyScan
    private static func decoded(_ lit: [UInt8]) -> String? {
        guard lit.contains(UInt8(ascii: "\\")) else { return String(decoding: lit, as: UTF8.self) }
        return (try? JSONSerialization.jsonObject(with: Data([UInt8(ascii: "\"")] + lit + [UInt8(ascii: "\"")]),
                                                  options: .fragmentsAllowed)) as? String
    }
}

/// One reply's spend, read off the upstream's raw bytes (macOS: the tap
/// relayUpstream feeds URLSession's decoded body): its heads skipped (an
/// interim 1xx too), a chunked body de-chunked, a declared length kept to.
/// A body still encoded (gzip or br, though identity was asked for) isn't
/// read: nothing here decodes it.
// @port-skip linux-only: relayUpstream's spendTap feed, on NIO's raw reply
struct SpendReplyFeed {
    let tap = ModelSpendTap()
    let conversation: String
    private var head = Data()
    private var inBody = false
    private var off = false
    private var chunks: HTTPRequestFraming.ChunkStream?
    private var left: Int?
    static let maxHead = 64 << 10

    // @port-skip linux-only: see SpendReplyFeed
    init(conversation: String) { self.conversation = conversation }

    // @port-skip linux-only: see SpendReplyFeed
    mutating func feed(_ bytes: Data) {
        guard !off else { return }
        var d = bytes
        while !inBody {
            head.append(d)
            d = Data()
            guard let end = head.range(of: Data("\r\n\r\n".utf8)) else {
                if head.count > Self.maxHead { off = true }
                return
            }
            let text = String(decoding: head[head.startIndex..<end.upperBound], as: UTF8.self)
            let rest = Data(head[end.upperBound...])
            head = Data()
            let status = text.split(separator: " ", maxSplits: 2).dropFirst().first.flatMap { Int($0) } ?? 0
            if (100..<200).contains(status) {
                d = rest
                guard !d.isEmpty else { return }
                continue
            }
            if let ce = SubscriptionAuthRewrite.headerValue("content-encoding", inHeaderSection: text),
               !ce.trimmingCharacters(in: .whitespaces).isEmpty, ce.lowercased() != "identity" {
                off = true
                return
            }
            if SubscriptionAuthRewrite.headerValue("transfer-encoding", inHeaderSection: text)?
                .lowercased().contains("chunked") == true {
                chunks = HTTPRequestFraming.ChunkStream()
                chunks?.reframes = false
            } else if let cl = SubscriptionAuthRewrite.headerValue("content-length", inHeaderSection: text)
                .flatMap({ HTTPRequestFraming.contentLength($0.trimmingCharacters(in: .whitespaces)) }) {
                left = cl
            }
            inBody = true
            d = rest
        }
        guard !d.isEmpty else { return }
        if chunks != nil {
            let out = chunks!.feed(d)
            if !out.isEmpty { tap.feed(out) }
        } else if let l = left {
            let take = d.prefix(l)
            left = l - take.count
            if !take.isEmpty { tap.feed(Data(take)) }
        } else {
            tap.feed(d)
        }
    }

    /// The reply ended or broke off: what it said so far is counted.
    // @port-skip linux-only: see SpendReplyFeed
    func record(profileID: UUID, in ledger: ModelSpendLedger) {
        ledger.record(tap.finish(), profileID: profileID, conversation: conversation)
    }
}

extension RequestReader {
    /// Each Fusion sub-call's reply counted to the turn's conversation
    /// (macOS: driveTLS's loop over `outcome.subCalls`).
    // @port-skip linux-only: the subCalls loop of HTTPMitmConnection.driveTLS, in MitmFusion's step
    static func recordFusionSpend(_ subCalls: [Fusion.SubCall], profileID: UUID, conversation: String?,
                                  in ledger: ModelSpendLedger) {
        for sc in subCalls {
            let counted = ModelSpendTap()
            if let end = sc.responseBlob.range(of: Data("\r\n\r\n".utf8)) {
                counted.feed(sc.responseBlob.subdata(in: end.upperBound..<sc.responseBlob.endIndex))
            }
            ledger.record(counted.finish(), profileID: profileID, conversation: conversation)
        }
    }
}
