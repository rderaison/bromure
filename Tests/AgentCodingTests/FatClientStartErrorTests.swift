import Foundation
import Testing
@testable import bromure_ac

/// A start refused here for its files' size said nothing: it returned
/// before `lastStartError` was set, and the new-session alert showed a
/// blank reason (or the last attempt's server error). Finding: "Oversized
/// attachment failures show a blank or stale session start error".
@Suite("Fat-client session start errors")
@MainActor
struct FatClientStartErrorTests {
    @Test("files too large for the server's read: refused before sending, with the reason")
    func tooLarge() async {
        let c = RemoteHostController(host: RemoteHost(name: "t", address: "127.0.0.1", port: 1, user: "nobody"))
        let big = DroppedFile(name: "big.bin", data: Data(count: 12 * 1024 * 1024), isImage: false)
        let id = await c.startSession(profileID: UUID(), tool: .claude, cwd: "/home/ubuntu",
                                      cloneURL: nil, message: "look", attachments: [big])
        #expect(id == nil)
        #expect(c.lastStartError == RemoteHostController.startTooLarge)
        #expect(c.lastStartError?.isEmpty == false)
    }
}
