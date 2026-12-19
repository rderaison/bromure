import Foundation
import Testing
@testable import SandboxEngine

/// Finding: "Queued DHCP refresh leaves the browser guest clock behind after
/// resume". A network change while the VM is paused queues a `refresh` ahead
/// of the resume's `clock`; the guest runs them in turn, so the clock is set
/// to a host time as old as the DHCP took, and the bridge, ignoring the
/// guest's replies, never sent another. Now a refresh's reply -- success or
/// failure -- sends the time again.
@Suite("Network refresh bridge: a refresh's reply re-sends the time")
struct NetworkRefreshRepliesTests {
    private func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }
    private func take(_ r: inout NetworkRefreshReplies, _ b: [UInt8]) -> Bool { r.take(b) }

    @Test("the finding: a refresh's reply, done or failed, asks for the time again; a clock reply doesn't")
    func refreshReplies() {
        var r = NetworkRefreshReplies()
        #expect(take(&r, bytes(#"{"type": "refresh", "ok": true}"# + "\n")))
        #expect(take(&r, bytes(#"{"type": "refresh", "ok": false, "error": "udhcpc failed (rc=1)"}"# + "\n")))
        #expect(!take(&r, bytes(#"{"type": "clock", "ok": true}"# + "\n")))
        #expect(!take(&r, bytes("not json\n\n")))
    }

    @Test("a reply split across reads counts once it's whole; two in one read count")
    func framing() {
        var r = NetworkRefreshReplies()
        #expect(!take(&r, bytes(#"{"type": "refr"#)))
        #expect(take(&r, bytes(#"esh", "ok": true}"# + "\n" + #"{"type": "clo"#)))
        #expect(!take(&r, bytes(#"ck", "ok": true}"# + "\n")))
        #expect(take(&r, bytes(#"{"type": "clock", "ok": true}"# + "\n" + #"{"type": "refresh", "ok": true}"# + "\n")))
    }

    @Test("an endless line is dropped, and what follows still reads")
    func overlong() {
        var r = NetworkRefreshReplies()
        #expect(!take(&r, [UInt8](repeating: 0x41, count: NetworkRefreshReplies.maxLine + 10)))
        #expect(take(&r, bytes("\n" + #"{"type": "refresh", "ok": true}"# + "\n")))
    }

    @Test("the bridge reads the guest's replies, and a refresh's sends the time")
    func wired() throws {
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SandboxEngine/NetworkRefreshBridge.swift"), encoding: .utf8)
        #expect(src.contains("""
                if replies.take(buf[0..<n]) {
                    MainActor.assumeIsolated { self?.syncClock() }
                }
"""))
        #expect(!src.contains("Responses are best-effort log lines; we don't parse them."))
    }
}
