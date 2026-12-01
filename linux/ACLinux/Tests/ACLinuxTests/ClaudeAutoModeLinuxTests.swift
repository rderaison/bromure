@testable import ACLinux
import Testing

/// What Claude's auto-mode classifier is told about a Linux server's VMs:
/// the server and its proxy, not a Mac.
@Suite("Claude auto mode on a Linux server")
struct ClaudeAutoModeLinuxTests {
    @Test func theClassifierIsToldTheVMsRunOnTheServer() {
        let line = ClaudeAutoMode.environment(userText: "", host: .linuxServer)[0]
        #expect(line.contains("a Linux VM on a Linux server running Bromure"))
        #expect(line.contains("through the server's Bromure proxy"))
        #expect(!line.contains("Mac"))
        #expect(ClaudeAutoMode.environment(userText: "", host: .mac)[0].contains("a Linux VM on the user's Mac"))
    }
}
