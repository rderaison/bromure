import Foundation

/// A task's budget on the Linux proxy (macOS: driveTLS's spend steps and
/// relayUpstream's `spendTap`). A cloud POST to a model provider is matched
/// to its conversation (ModelSpendLedger.conversation); a conversation whose
/// task's budget is used up gets the 402 and isn't forwarded, any other has
/// its reply counted as it goes by, and recorded when the relay ends, also
/// when it breaks off. A turn the on-host engine serves isn't counted.
extension RequestReader {
    /// Whether a request past the inline cap is held whole before it's
    /// streamed on: a model turn whose head doesn't name its conversation, so
    /// its body has to be read for it (macOS reads its spooled file, 0008).
    /// Held in memory up to `MitmProxy.maxBody`, as any other request is.
    // @port-skip linux-only: macOS spools such a body to a file (readRequestSpooling) and reads it there
    static func spendNeedsBody(_ head: Data, host: String) -> Bool {
        let text = String(decoding: head, as: UTF8.self)
        guard text.hasPrefix("POST "), TraceLevel.isAIHost(host) else { return false }
        return SquelchRewriter.sessionKey(headers: text) == nil
    }

    /// The conversation of a held request: its head, and its body (de-chunked).
    // @port-skip linux-only: see spendNeedsBody
    static func spendConversation(head: Data, body: Data) -> String? {
        ModelSpendLedger.conversation(request: head + body)
    }
}

/// A held body (see `spendNeedsBody`): how much of it is in, and when it's
/// all there.
// @port-skip linux-only: see RequestReader.spendNeedsBody
struct SpendHold {
    let head: Data
    /// The declared length; nil: chunked.
    let length: Int?
    private var chunks = HTTPRequestFraming.ChunkStream()
    private var fed = 0
    private(set) var body = Data()

    // @port-skip linux-only: see RequestReader.spendNeedsBody
    init(head: Data, length: Int?) {
        self.head = head
        self.length = length
        chunks.reframes = false
    }

    enum Progress: Equatable { case more, done, broken }

    /// `bytes`: the body as far as it came (all of it, each time); only
    /// what's new is read.
    // @port-skip linux-only: see RequestReader.spendNeedsBody
    mutating func take(_ bytes: Data) -> Progress {
        if let length {
            guard bytes.count >= length else { return .more }
            body = bytes.prefix(length)
            return .done
        }
        if bytes.count > fed {
            body.append(chunks.feed(bytes.suffix(from: bytes.startIndex + fed)))
            fed = bytes.count
        }
        if chunks.isBroken { return .broken }
        return chunks.isDone ? .done : .more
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
