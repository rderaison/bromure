import Foundation

/// How many tokens each session's conversation uses, for the fat clients'
/// session headers (`AgentSession.tokens` in /state), and what the
/// conversation says a session still called "<Agent> in <folder>" is about.
///
/// macOS's TranscriptSearchIndex also keeps every conversation's words, for
/// its sidebar's search and previews. A server has no sidebar (a fat client
/// searches its own mirror), so this one keeps the counts (and each first
/// request, to know a stand-in name by) alone, in memory: read again after a start from the ends of the transcript copies the
/// session engine keeps (SessionTranscriptCache).
// @port-skip linux-only: TranscriptSearchIndex's token count and titles (the index itself is macOS's sidebar search)
@MainActor
final class TranscriptSearchIndex {
    static let shared = TranscriptSearchIndex()

    /// What one copy says, as of its last read.
    private struct Entry: Sendable {
        var size: UInt64
        var modified: Date
        var tokens: SessionTokens
        var conversationID: String?
        /// The agent's own title and the user's first request, read only for
        /// a session whose name may still be a stand-in.
        var agentTitle: String?
        var firstPrompt: String?
    }

    private var entries: [UUID: Entry] = [:]
    private var refreshing = false
    private let dir: URL
    /// Sessions removed while their copy was still on disk: a pass already
    /// under way mustn't put one back.
    private var forgotten: Set<UUID> = []

    // @port-skip linux-only: see TranscriptSearchIndex
    init(dir: URL? = nil) {
        // Where SessionTranscriptCache.shared keeps them.
        self.dir = dir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("BromureAC/transcripts", isDirectory: true)
    }

    // @port-skip linux-only: see TranscriptSearchIndex
    func forget(_ id: UUID) {
        forgotten.insert(id)
        entries[id] = nil
    }

    /// The session's token use, read only from its own conversation; nil
    /// when nothing was counted.
    // @port-skip linux-only: see TranscriptSearchIndex
    func tokens(for s: AgentSession) -> SessionTokens? {
        guard let e = entries[s.id], TranscriptTokenSniff.holds(e.conversationID, conversationOf: s),
              e.tokens.total > 0 else { return nil }
        return e.tokens
    }

    /// Reads the copies that changed since the last pass, off the main actor.
    /// `store`'s sessions still under a stand-in name then take the agent's
    /// own title for the conversation, or its first request (macOS: the
    /// index's onUpdate, set in UnifiedSessionWindow).
    // @port-skip linux-only: see TranscriptSearchIndex
    @discardableResult
    func refresh(naming store: AgentSessionStore? = nil) -> Task<Void, Never>? {
        guard !refreshing else { return nil }
        refreshing = true
        let known = entries, dir = self.dir
        // Not for a name the user or the agent gave: nothing would take the
        // place of one. Unknown until its first request has been read once.
        let unnamed = Set((store?.sessions ?? []).filter { s in
            guard s.userTitled != true else { return false }
            guard let first = known[s.id]?.firstPrompt else { return true }
            return AgentSession.isPlaceholderTitle(s.title, of: s, firstPrompt: first)
        }.map(\.id))
        return Task.detached(priority: .utility) {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            var updates: [UUID: Entry] = [:]
            var present: Set<UUID> = []
            for url in files where url.pathExtension == "jsonl" {
                guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
                present.insert(id)
                guard let at = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let size = (at[.size] as? NSNumber)?.uint64Value, let date = at[.modificationDate] as? Date
                else { continue }
                if let k = known[id], k.size == size, k.modified == date { continue }
                var e = Self.read(url, size: size, modified: date)
                if unnamed.contains(id), let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                    let names = TranscriptNames.read(data)
                    e?.agentTitle = names.agentTitle
                    e?.firstPrompt = names.firstPrompt
                } else {
                    e?.firstPrompt = known[id]?.firstPrompt
                }
                updates[id] = e
            }
            let found = updates, seen = present
            await MainActor.run {
                for (id, e) in found where !self.forgotten.contains(id) { self.entries[id] = e }
                for id in self.entries.keys where !seen.contains(id) { self.entries[id] = nil }
                self.forgotten.formIntersection(seen)   // its copy gone from disk: done
                self.refreshing = false
                store?.adoptTranscriptTitles(found.keys.filter(unnamed.contains)) { id in
                    // Never what another session's conversation says.
                    guard let e = self.entries[id], let s = store?.session(id),
                          TranscriptTokenSniff.holds(e.conversationID, conversationOf: s) else { return nil }
                    return (e.agentTitle, e.firstPrompt)
                }
            }
        }
    }

    // @port-skip linux-only: see TranscriptSearchIndex
    nonisolated private static func read(_ url: URL, size: UInt64, modified: Date) -> Entry? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        // The copies are replaced whole: `h`'s own size, not the listing's.
        guard let end = try? h.seekToEnd() else { return nil }
        func bytes(_ from: UInt64, _ count: Int) -> Data {
            guard (try? h.seek(toOffset: from)) != nil else { return Data() }
            return (try? h.read(upToCount: count)) ?? Data()
        }
        return Entry(size: size, modified: modified, tokens: lastTokens(size: end, read: bytes),
                     conversationID: TranscriptTokenSniff.conversationID(in: bytes(0, 262_144)))
    }

    nonisolated static let window = 256 * 1024
    nonisolated static let longestLine = 4_000_000
    /// As far back as macOS's index reads (its `indexCap`).
    nonisolated static let reach = 100 * 1_048_576

    /// The last count in a transcript, looked for from its end a window of
    /// whole lines at a time: almost always in the first one, so a long
    /// conversation costs no more to follow than a short one.
    // @port-skip linux-only: see TranscriptSearchIndex
    nonisolated static func lastTokens(size: UInt64, window: Int = window, longestLine: Int = longestLine,
                                       reach: Int = reach, read: (UInt64, Int) -> Data) -> SessionTokens {
        var end = size, span = window
        while end > 0, size - end < UInt64(reach) {
            var start = end > UInt64(span) ? end - UInt64(span) : 0
            var data = read(start, Int(end - start))
            guard !data.isEmpty else { break }
            if start > 0 {
                if let nl = data.firstIndex(of: 0x0A), nl + 1 < data.endIndex {
                    start += UInt64(nl - data.startIndex + 1)
                    data = Data(data[(nl + 1)...])
                } else if span < longestLine {
                    span = min(span * 2, longestLine)   // inside one long line: more of it
                    continue
                }
            }
            let t = TranscriptTokenSniff.tokens(in: data)
            if t.total > 0 { return t }
            end = start
            span = window
        }
        return SessionTokens()
    }
}

/// What a transcript copy says its conversation is called, as macOS's index
/// has it for the same bytes, without parsing all of them.
// @port-skip linux-only: see TranscriptSearchIndex
enum TranscriptNames {
    // @port-skip linux-only: see TranscriptSearchIndex
    static func read(_ data: Data, window: Int = 256 * 1024) -> (agentTitle: String?, firstPrompt: String?) {
        // Its first lines say whose format it is (a later window alone can
        // look like another agent's). Whole lines: a cut one isn't UTF-8.
        let agent = AgentTranscript.sniff(Data(data[data.startIndex..<lineEnd(data, data.startIndex, window)]))
        // Only Claude logs a title, or starts over in the same file.
        let isClaude = agent == "claude"
        return (isClaude ? TranscriptTitleSniff.agentTitleRecord(in: data)?.title : nil,
                firstPrompt(data, from: isClaude ? lastClear(data) : data.startIndex, agent: agent, window: window))
    }

    /// The first message from `from` on in the user's own words, looked for a
    /// window of whole lines at a time: almost always in the first one.
    // @port-skip linux-only: see TranscriptSearchIndex
    private static func firstPrompt(_ data: Data, from: Data.Index, agent: String, window: Int) -> String? {
        var at = from
        while at < data.endIndex {
            let end = lineEnd(data, at, window)
            for item in AgentTranscript.parse(Data(data[at..<end]), agent: agent) {
                if case .userText(let t) = item.kind, TranscriptTitleSniff.isOwnWords(t) { return t }
            }
            at = end
        }
        return nil
    }

    /// Where the line at least `window` bytes past `at` ends.
    // @port-skip linux-only: see TranscriptSearchIndex
    private static func lineEnd(_ data: Data, _ at: Data.Index, _ window: Int) -> Data.Index {
        guard data.endIndex - at > window else { return data.endIndex }
        return data[(at + window)...].firstIndex(of: 0x0A).map { $0 + 1 } ?? data.endIndex
    }

    /// The start of the last `/clear`'s line (what came before isn't part of
    /// the conversation), or of the file. A message that only quotes one
    /// isn't one.
    // @port-skip linux-only: see TranscriptSearchIndex
    private static func lastClear(_ data: Data) -> Data.Index {
        let mark = Data("<command-name>/clear</command-name>".utf8)
        var end = data.endIndex
        while let r = data.range(of: mark, options: .backwards, in: data.startIndex..<end) {
            let start = data[..<r.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? data.startIndex
            let stop = data[r.upperBound...].firstIndex(of: 0x0A) ?? data.endIndex
            if ClaudeTranscriptParser.parseNotingClear(Data(data[start..<stop])).cleared { return start }
            end = start
        }
        return data.startIndex
    }
}
