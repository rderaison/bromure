import Foundation

/// What became of one message typed into an agent's tab, step by step --
/// always written to the app's log (~/Library/Logs/BromureAC/bromure-ac.log)
/// when it didn't go in cleanly or was slow, so a "Not sent" has a reason
/// to read. Before, every such failure was the same row: a guest command
/// that exited non-zero (tmux refusing the keystrokes, the pane gone) threw
/// its exit code and stderr away (`try?`), as did a timeout or a link that
/// dropped, and nothing was logged unless the app ran with BROMURE_AC_DEBUG.
///
/// Never the message itself, nor the screen: lengths, timings, which step,
/// the guard's markers, and the guest's error (tmux's stderr).
@MainActor
final class SendTrace {
    private let label: String
    private let target: PaneTarget?
    private let started = Date()
    private var steps: [String] = []

    init(_ label: String, target: PaneTarget?, chars: Int) {
        self.label = label
        self.target = target
        steps.append("\(chars) chars")
    }

    /// One guest step: run, timed, and noted.
    func step(_ command: String, _ run: () async -> Result<String, Error>) async -> String? {
        let t = Date()
        let r = await run()
        steps.append(Self.describe(kind: Self.kind(command, target: target), result: r,
                                   seconds: Date().timeIntervalSince(t)))
        if case .success(let out) = r { return out }
        return nil
    }

    /// A step that isn't a guest command (a remote route's answer).
    func note(_ s: String) { steps.append(s) }

    /// A machine's own /type route typed it (or didn't answer).
    func routeAnswered(_ route: String, _ out: String?, since t: Date) {
        note("typed by \(route) \(String(format: "%.1fs", Date().timeIntervalSince(t))) "
             + (out.map { "[\(Self.markers($0))]" } ?? "NO ANSWER (see that machine's log)"))
    }

    /// Written to the log when it didn't go in, or took long; with
    /// BROMURE_AC_DEBUG, always.
    func finish(_ outcome: ChatQueueStore.Outcome) {
        let seconds = Date().timeIntervalSince(started)
        let line = summary(outcome, seconds: seconds)
        if Self.worthLogging(outcome, seconds: seconds) { Self.write(line) } else { BACDebug.log("send", line) }
    }

    /// The line `finish` writes.
    func summary(_ outcome: ChatQueueStore.Outcome, seconds: TimeInterval) -> String {
        Self.line(label: label, outcome: outcome, seconds: seconds, steps: steps)
    }

    /// A send slower than this is logged even when it went in.
    nonisolated static let slowSeconds: TimeInterval = 10

    nonisolated static func worthLogging(_ outcome: ChatQueueStore.Outcome, seconds: TimeInterval) -> Bool {
        outcome != .typed || seconds >= slowSeconds
    }

    nonisolated static func line(label: String, outcome: ChatQueueStore.Outcome, seconds: TimeInterval,
                                 steps: [String]) -> String {
        "\(label) -> \(name(outcome)) after \(String(format: "%.1f", seconds))s: " + steps.joined(separator: "; ")
    }

    nonisolated static func name(_ o: ChatQueueStore.Outcome) -> String {
        switch o {
        case .typed: "typed"
        case .held: "held (a menu or dialog was up)"
        case .refused(let r): "refused (\(r.rawValue))"
        case .unreachable: "UNREACHABLE (no answer from the machine)"
        case .failed: "FAILED (no marker in the output)"
        case .unconfirmed: "unconfirmed (its Enter never took)"
        case .dropped: "dropped (Enter never took, box empty)"
        }
    }

    /// Which step of a guarded type a guest command is.
    nonisolated static func kind(_ command: String, target: PaneTarget?) -> String {
        if let target {
            if command == PaneTypeGuard.boxProbeCommand(target) { return "box probe" }
            if command == PaneTypeGuard.enterCommand(target) { return "enter again" }
        }
        if command.contains(PaneTypeGuard.typedMarker) { return "type" }
        if command.hasPrefix("rm -f ") { return "unstage" }
        return "stage"
    }

    /// The guard's markers in an output, never its other text (a box probe's
    /// output is the screen).
    nonisolated static func markers(_ out: String) -> String {
        var found: [String] = []
        if let r = PaneTypeGuard.refusal(in: out) { found.append("REFUSED:\(r.rawValue)") }
        if PaneTypeGuard.held(in: out) { found.append("HELD") }
        if PaneTypeGuard.typed(in: out) { found.append("OK") }
        if PaneTypeGuard.unconfirmed(in: out) { found.append("UNCONFIRMED") }
        if PaneTypeGuard.dropped(in: out) { found.append("DROPPED") }
        return found.isEmpty ? "no marker" : found.joined(separator: ",")
    }

    nonisolated static func describe(kind: String, result: Result<String, Error>, seconds: TimeInterval) -> String {
        let t = String(format: "%.1fs", seconds)
        switch result {
        case .success(let out):
            return kind == "box probe" ? "\(kind) \(t) \(out.utf8.count)B"
                : "\(kind) \(t) \(out.utf8.count)B [\(markers(out))]"
        case .failure(let e):
            return "\(kind) \(t) ERROR \(clip(errorText(e)))"
        }
    }

    nonisolated static func errorText(_ e: Error) -> String {
        if let g = e as? GuestExecError, case let .commandFailed(code, stderr) = g {
            let s = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "exit \(code)" + (s.isEmpty ? "" : ": " + s)
        }
        return (e as? LocalizedError)?.errorDescription ?? String(describing: e)
    }

    /// One line, at most 300 characters.
    nonisolated static func clip(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " | ")
        return one.count > 300 ? String(one.prefix(300)) + "…" : one
    }

    /// stderr, which the GUI process tees into its log file (`AppLog`).
    nonisolated static func write(_ line: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        FileHandle.standardError.write(Data("[\(stamp)] send \(line)\n".utf8))
    }
}

/// An exec whose failure is only "nil" (no reason to give).
struct NoAnswer: LocalizedError {
    var errorDescription: String? { "no answer (timed out, or the machine couldn't be asked)" }
}
