import AppKit
import Foundation

// MARK: - Bromure Cloud: leaving an environment asleep
//
// Any request about an environment keeps its VMs from being suspended, and
// starts a server when there is none. A window nobody looks at must
// therefore send nothing at all: no state feed, no poll, no terminal, no
// attempt to reconnect.

/// Whether an environment is left asleep. Every dial asks (CloudDialer), so
/// nothing goes around it. A file says so, since each terminal is a process
/// of its own (`__attach-window`); it names the app's, so that one left by a
/// crash counts for nothing.
enum CloudSleep {
    private static func marker(_ host: UUID) -> URL {
        RemoteTransport.dir.appendingPathComponent("hosts", isDirectory: true)
            .appendingPathComponent(host.uuidString, isDirectory: true).appendingPathComponent("asleep")
    }

    static func isAsleep(_ host: UUID) -> Bool {
        guard let s = try? String(contentsOf: marker(host), encoding: .utf8), let pid = pid_t(s), pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    static func set(_ asleep: Bool, _ host: UUID) {
        let m = marker(host)
        if asleep {
            try? FileManager.default.createDirectory(at: m.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("\(getpid())".utf8).write(to: m, options: .atomic)
        } else { try? FileManager.default.removeItem(at: m) }
    }
}

/// When to leave an environment asleep, and when to wake it.
struct CloudSleepPolicy {
    static let after: TimeInterval = 600
    private(set) var asleep = false
    /// The user last could see it, being there.
    private var attended: Date

    init(now: Date) { attended = now }

    /// `seen`: one of its windows can be seen. `idle`: since the Mac's last
    /// input. `busy`: an agent works, or waits for the user: its VM is on
    /// anyway, and the user is to hear of it. `down`: the link dropped.
    /// Returns whether `asleep` changed.
    mutating func update(now: Date, seen: Bool, idle: TimeInterval, busy: Bool, down: Bool) -> Bool {
        if seen { attended = max(attended, now.addingTimeInterval(-idle)) }
        let away = now.timeIntervalSince(attended)
        let was = asleep
        if asleep {
            // Seen again, or the user is back in front of it.
            if seen, idle < 5 { asleep = false }
        } else if !busy {
            asleep = away >= Self.after || (down && !seen)
        }
        return asleep != was
    }

    mutating func wake(now: Date) { asleep = false; attended = now }
}

@MainActor
enum CloudAttention {
    /// Since the last key, click or move anywhere on this Mac.
    static var idle: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static func canSee(_ windows: [NSWindow]) -> Bool {
        guard !NSApp.isHidden, CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return false }
        if let s = CGSessionCopyCurrentDictionary() as? [String: Any],
           s["CGSSessionScreenIsLocked"] as? Bool == true || s[kCGSessionOnConsoleKey as String] as? Bool == false { return false }
        return windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
    }
}
