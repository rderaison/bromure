@testable import ACLinux

/// The shared tests (symlinked from Tests/AgentCodingTests) name macOS's app
/// delegate for the turn-end helpers; on a server they're the session host's.
typealias ACAppDelegate = LinuxSessionHost
