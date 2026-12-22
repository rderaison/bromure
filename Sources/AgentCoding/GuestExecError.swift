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
    case commandFailed(exitCode: Int, stderr: String)
    var errorDescription: String? {
        switch self {
        case .vmNotRunning: "The VM isn't running"
        case .vmOff: "The VM is off"
        case .vmSuspended: "The VM is suspended"
        case .connectionFailed: "Couldn't reach the VM's shell agent"
        case .commandFailed(let code, let stderr):
            stderr.isEmpty ? "Command failed (exit \(code))"
                           : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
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
