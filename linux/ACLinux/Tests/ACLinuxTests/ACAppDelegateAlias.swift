@testable import ACLinux

/// The shared tests (symlinked from Tests/AgentCodingTests) name macOS's app
/// delegate for the turn-end helpers; on a server they're the session host's.
typealias ACAppDelegate = LinuxSessionHost

/// macOS parses the guest's tabs.txt in UbuntuSandboxVM.parseRoster; a server
/// in GuestOutbox.parseRoster (AgentSessionStoreTests).
typealias UbuntuSandboxVM = GuestOutbox
