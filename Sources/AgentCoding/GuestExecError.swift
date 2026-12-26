import Foundation

/// Errors from `guestExec`: the macOS app's and the Linux daemon's (ACAppDelegate
/// keeps the name as a typealias).
enum GuestExecError: LocalizedError {
    case vmNotRunning
    /// The workspace is powered off — nothing to talk to until it boots.
    case vmOff
    /// The workspace is suspended (RAM saved to disk) — resume it first.
    case vmSuspended
    case connectionFailed
    /// The machine is there, but every connection to it stayed in use.
    case busy
    case commandFailed(exitCode: Int, stderr: String)
    var isSuspended: Bool { if case .vmSuspended = self { true } else { false } }
    /// Off or suspended: no guest until it's started.
    var isDown: Bool { if case .vmOff = self { true } else { isSuspended } }

    /// A file op the host answers for a workspace that is off, from its
    /// disk (OfflineFiles). Suspended, only for who asks for the disk
    /// (`"offline": true`, the files pane, which says so): what the guest
    /// wrote last may still be in its memory.
    static func answeredOff(_ op: [String: Any], suspended: Bool = false) -> Bool {
        ["list", "read"].contains(op["op"] as? String ?? "") && op["path"] is String
            && (!suspended || op["offline"] as? Bool == true)
    }
    var errorDescription: String? {
        switch self {
        case .vmNotRunning: "The VM isn't running"
        case .vmOff: "The VM is off"
        case .vmSuspended: "The VM is suspended"
        case .connectionFailed: "The VM's shell agent didn't answer"
        case .busy: "The VM is up but busy: no free connection to it in time. Try again in a moment"
        case .commandFailed(let code, let stderr):
            stderr.isEmpty ? "Command failed (exit \(code))"
                           : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Who gets a guest's next free connection first, when several wait for one.
/// Set around the work (`GuestPriority.$current.withValue(.user) { … }`):
/// every guest command run inside takes it.
enum GuestPriority: Int, Sendable {
    /// Reads nobody is looking at (a chat kept warm, the Inbox's previews).
    case background = 0
    case normal = 1
    /// What the user just did: a message typed, an answer, a key.
    case user = 2

    @TaskLocal static var current: GuestPriority = .normal

    /// How long to wait for a connection to a machine that's up.
    static let wait: TimeInterval = 15
    /// To one still starting: its callers ask again themselves.
    static let bootWait: TimeInterval = 3
}

/// How a send's trouble is written to the app's log (`SendTrace`, and the
/// remote route of a client that has no trace of its own).
enum SendLog {
    static func errorText(_ e: Error) -> String {
        if let g = e as? GuestExecError, case let .commandFailed(code, stderr) = g {
            let s = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "exit \(code)" + (s.isEmpty ? "" : ": " + s)
        }
        return (e as? LocalizedError)?.errorDescription ?? String(describing: e)
    }

    /// One line, at most 300 characters.
    static func clip(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " | ")
        return one.count > 300 ? String(one.prefix(300)) + "…" : one
    }

    /// stderr, which the GUI process tees into its log file (`AppLog`).
    static func write(_ line: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        FileHandle.standardError.write(Data("[\(stamp)] send \(line)\n".utf8))
    }
}
