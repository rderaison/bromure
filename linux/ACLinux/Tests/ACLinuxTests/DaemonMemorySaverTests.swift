import Foundation
import Testing
@testable import ACLinux

/// The daemon's Memory saver rule (Daemon.memorySaverWatches), which the
/// shutdown looks at again on the daemon's actor after the probe's await
/// (CWE-362: an in-flight probe once shut down a workspace whose setting
/// was turned off, or that began a reboot or pause, while it ran).
@Suite("Memory saver on the daemon")
struct DaemonMemorySaverTests {
    static func watches(setting: Bool = true, cluster: Bool = false, running: Bool = true, stopping: Bool = false,
                        rebooting: Bool = false, unresponsive: Bool = false, paused: Bool = false) -> Bool {
        Daemon.memorySaverWatches(setting: setting, cluster: cluster, running: running, stopping: stopping,
                                  rebooting: rebooting, unresponsive: unresponsive, paused: paused)
    }

    @Test("Only an eligible workspace is shut down: every exclusion refuses it")
    func rule() {
        #expect(Self.watches())
        #expect(!Self.watches(setting: false), "the setting turned off")
        #expect(!Self.watches(cluster: true))
        #expect(!Self.watches(running: false))
        #expect(!Self.watches(stopping: true))
        #expect(!Self.watches(rebooting: true), "a reboot (or the guest's reboot intent) under way")
        #expect(!Self.watches(unresponsive: true))
        #expect(!Self.watches(paused: true), "held paused by a question")
    }
}
