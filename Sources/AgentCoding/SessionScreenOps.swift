import Foundation

// A session's screen and transcript as the inbox and the Switchboard read
// them, wherever the session runs: on this Mac (the engine's exec), or on
// the server a rich client mirrors (its guest exec) — macOS and iOS alike.

/// A refusal to act on a session, said to the user as is.
enum SessionActError: LocalizedError {
    case refused(String)
    var errorDescription: String? { if case .refused(let s) = self { return s }; return nil }
}

enum SwitchboardKeys {
    /// Named keys a session's tab may be sent: enough to answer a TUI prompt,
    /// nothing that can smuggle arbitrary text or escape sequences.
    static let allowed: Set<String> = [
        "Enter", "Escape", "Tab", "BTab", "Space", "BSpace", "Up", "Down", "Left", "Right",
        "C-c", "y", "n", "a", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
    ]

    /// A question's own answer in words, typed into the picker's free-text
    /// row: "Text:" and the text in base64 (one line, at most 2,000
    /// characters), so nothing in it can reach the shell or name a key.
    static let textPrefix = "Text:"
    static let textLimit = 2000

    /// `s` as a text key; nil when there's nothing to type, or more than
    /// the limit -- never cut short: a picker answer losing its end while
    /// it reads as sent (Finding: "Typed picker answers silently lose
    /// everything after 2,000 characters"). Check `overLimit` first.
    static func text(_ s: String) -> String? {
        guard let clean = typed(s), clean.count <= textLimit else { return nil }
        return textPrefix + Data(clean.utf8).base64EncodedString()
    }

    /// `s` as it'd be typed: one line, no control characters.
    static func typed(_ s: String) -> String? {
        let line = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let clean = String(String.UnicodeScalarView(line.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        })).trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }

    /// Why `s` can't be typed as an answer: longer than the limit. nil when
    /// it fits.
    static func overLimit(_ s: String) -> String? {
        guard let n = typed(s)?.count, n > textLimit else { return nil }
        let f = NumberFormatter(); f.numberStyle = .decimal
        return String(format: NSLocalizedString("An answer in words can be at most %@ characters; this one has %@. Shorten it, then send again.",
                                                comment: "picker answer too long"),
                      f.string(from: NSNumber(value: textLimit)) ?? "\(textLimit)", f.string(from: NSNumber(value: n)) ?? "\(n)")
    }

    /// The base64 of a text key, if `k` is a valid one.
    static func textPayload(_ k: String) -> String? {
        guard k.hasPrefix(textPrefix) else { return nil }
        let b64 = String(k.dropFirst(textPrefix.count))
        guard !b64.isEmpty, b64.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0)) }),
              let d = Data(base64Encoded: b64), let t = String(data: d, encoding: .utf8),
              !t.isEmpty, t.count <= textLimit,
              !t.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return b64
    }

    /// A lone single-select's confirmation: Enter, but only while the
    /// picker is still on screen showing the picked option -- an older
    /// Claude Code, whose digit only moved the highlight. Claude Code 2.1
    /// took the digit and closed the picker, so nothing more is sent (an
    /// Enter would land in the chat). Still showing after the Enter: the
    /// answer fails, never reads as sent (Finding: "Digit-only answers
    /// leave older Claude pickers waiting for confirmation").
    /// A picker still up that doesn't show the option fails too, never a
    /// blind Enter or a silent skip (Finding: "Wrapped option labels make a
    /// pending picker answer look delivered").
    /// "Confirm:" and the start of the option's label in base64: what the
    /// screen is searched for, whitespace left out on both sides, so a label
    /// the picker wrapped across rows still matches.
    static let confirmPrefix = "Confirm:"
    static let confirmLabelLength = 24

    static func confirm(label: String) -> String? {
        guard let clean = typed(label) else { return nil }
        return confirmPrefix + Data(String(clean.prefix(confirmLabelLength)).utf8).base64EncodedString()
    }

    /// The base64 of a confirm key's label, if `k` is a valid one.
    static func confirmPayload(_ k: String) -> String? {
        guard k.hasPrefix(confirmPrefix) else { return nil }
        return textPayload(textPrefix + k.dropFirst(confirmPrefix.count))
    }

    /// A key a question's answer may send: a named one, a text key, or a
    /// confirm key.
    static func answerKeyAllowed(_ k: String) -> Bool {
        allowed.contains(k) || textPayload(k) != nil || confirmPayload(k) != nil
    }
}

extension PaneTarget {
    /// The pane a session's agent runs in, as the guarded tmux commands
    /// address it. `onMachine`: the session is on an attached machine (a
    /// Bromure Sidecar), where a renamed session's tab shows its current
    /// title.
    static func session(_ s: AgentSession, foreground: Foreground = .agent, onMachine: Bool) -> PaneTarget? {
        guard let w = s.windowIndex else { return nil }
        var t = PaneTarget(ref: s.windowID.map { .windowID($0) } ?? .index(w), foreground: foreground)
        t.expectDisplay = s.launchDisplay
        // A renamed Bromure Sidecar session's tab shows its current title,
        // not the launch one: without it every typed notice, Switchboard
        // message and finding hand-over was refused as another's tab.
        // Only there, and only pinned to the window the probe stamped: on a
        // VM the tab keeps its launch name, and the title is whatever the
        // agent's terminal title says — not unique, the agent's to choose.
        // Accepted by index (a rebind clears the id), it let another tab
        // wearing that title take the notice, the resume text or the
        // relaunch line (finding: typing guard accepts the session title
        // as tab identity on VMs).
        if onMachine, let id = s.windowID, PaneTypeGuard.isWindowID(id),
           let d = s.launchDisplay, !d.isEmpty, !s.title.isEmpty, s.title != d {
            t.expectDisplayAlt = s.title
            t.expectWindowID = id
        }
        return t
    }
}

/// A session's transcript parsed off the main thread, and not parsed again
/// while its bytes end the same. A long Grok or Claude session is tens of
/// MB of JSON: parsed on the main thread, the inbox's read-ahead froze the
/// app for seconds, every time it looked again.
@MainActor
final class ParsedTranscriptMemo {
    private var memo: [UUID: (key: Int, items: [TranscriptItem])] = [:]
    /// The inbox reads at most 8 ahead; a few more are what the user opens.
    private let limit: Int
    /// How many parses ran (tests).
    private(set) var parses = 0

    init(limit: Int = 12) { self.limit = limit }

    func items(_ id: UUID, _ data: Data, agent: String?) async -> [TranscriptItem] {
        let key = Self.key(data)
        if let m = memo[id], m.key == key { return m.items }
        parses += 1
        let items = await Task.detached(priority: .utility) {
            AgentTranscript.parse(data, agent: agent)
        }.value
        if memo[id] == nil, memo.count >= limit { memo.removeAll() }
        memo[id] = (key, items)
        return items
    }

    /// Its size and its last 4 KB: a transcript grows at its end, and a
    /// rewrite (a compaction, a clear) changes its size.
    nonisolated static func key(_ data: Data) -> Int {
        var h = Hasher()
        h.combine(data.count)
        data.suffix(4096).withUnsafeBytes { h.combine(bytes: $0) }
        return h.finalize()
    }
}

/// A session's screen, read and answered with a command run where its
/// agent runs: the local engine's exec, or a rich client's guest exec on
/// its server — the same guarded tmux either way.
enum SessionScreenOps {
    typealias Exec = (_ command: String, _ timeout: Int) async throws -> String

    /// The last lines on its screen (nil: no live tab, or unreadable).
    static func screen(_ s: AgentSession, lines: Int = 40, exec: Exec) async -> String? {
        guard let w = s.windowIndex, !s.hasEnded else { return nil }
        let out = try? await exec(
            // awk drops the blank rows under the last line of output.
            "tmux capture-pane -p -J -t bromure:\(w) 2>/dev/null "
                + "| awk 'NF{n=NR} {l[NR]=$0} END{for(i=1;i<=n;i++)print l[i]}' | tail -n \(lines)",
            10)
        return out?.trimmingCharacters(in: .newlines)
    }

    /// Press `keys` (1–12 named keys) in its own window — resolved once to
    /// its id and checked to still be its agent's, never whatever took its
    /// index.
    static func press(_ s: AgentSession, _ keys: [String], target: PaneTarget, exec: Exec) async throws {
        try await GuestPriority.$current.withValue(.user) { try await pressNow(s, keys, target: target, exec: exec) }
    }

    private static func pressNow(_ s: AgentSession, _ keys: [String], target: PaneTarget, exec: Exec) async throws {
        guard s.windowIndex != nil, !s.hasEnded else {
            throw SessionActError.refused("That session has no live tab to type into.")
        }
        guard !keys.isEmpty, keys.count <= 12, keys.allSatisfy(SwitchboardKeys.allowed.contains) else {
            throw SessionActError.refused("Keys must be 1–12 of: " + SwitchboardKeys.allowed.sorted().joined(separator: " "))
        }
        let cmd = PaneTypeGuard.prelude(target) + "if _bg; then "
            + keys.map { "tmux send-keys -t \"$_bt\" \($0)" }.joined(separator: " && sleep 0.15 && ")
            + "; fi"
        let out = try await exec(cmd, 15)
        if PaneTypeGuard.refusal(in: out) != nil {
            throw SessionActError.refused("That session's tab no longer shows its agent — nothing was pressed.")
        }
    }

    /// Answer the AskUserQuestion picker on its screen — only while it's
    /// there: keys sent after it closed land in the agent's input and
    /// interrupt it, which reads as declining.
    static func answerQuestions(_ s: AgentSession, keys: [String], target: PaneTarget?, exec: Exec) async throws {
        try await GuestPriority.$current.withValue(.user) { try await answerNow(s, keys: keys, target: target, exec: exec) }
    }

    private static func answerNow(_ s: AgentSession, keys: [String], target: PaneTarget?, exec: Exec) async throws {
        guard let w = s.windowIndex, !s.hasEnded else {
            throw SessionActError.refused(NSLocalizedString("That session has no live tab to answer in.", comment: "inbox error"))
        }
        guard !keys.isEmpty, keys.count <= 64, keys.allSatisfy(SwitchboardKeys.answerKeyAllowed) else {
            throw SessionActError.refused("Not an answer.")
        }
        let shown = try? await exec(CodingTaskEngine.pickerVisibleCommand(tabIndex: w) + " && echo BROMURE_PICKER", 8)
        guard shown?.contains("BROMURE_PICKER") == true else {
            throw SessionActError.refused(NSLocalizedString("The question isn't on the agent's screen anymore.", comment: "inbox error"))
        }
        let out = try await exec(PaneTypeGuard.answerKeysCommand(target: target ?? .index(w), keys: keys), 60)
        if PaneTypeGuard.refusal(in: out) != nil {
            throw SessionActError.refused(NSLocalizedString("That session's tab no longer shows its agent — nothing was answered.", comment: "inbox error"))
        }
    }
}
