@testable import ACLinux
import Foundation
import Testing

/// The daemon's control socket reads a request head as macOS's
/// ACAutomationServer does (headerFields): CRLF lines, whole lowercased
/// names, trimmed values, the first of a repeated field. A fat client's
/// `X-Bromure-Viewing` keeps its last workspace (CWE-20 on macOS).
@Suite("The Linux control socket reads a request head")
struct ViewingHeaderLinuxTests {
    static func head(_ viewing: [UUID]) -> String {
        ControlClient.requestHead("GET", "/state", bodyBytes: 0, extraHeaders: [
            ("X-Bromure-Console-Idle-Ms", "1200"),
            ("X-Bromure-Viewing", viewing.map(\.uuidString).joined(separator: ",")),
        ])
    }

    @Test("several workspaces: the last one too")
    func several() {
        let ids = [UUID(), UUID(), UUID()]
        let f = ControlConnection.headerFields(Self.head(ids))
        #expect(f["x-bromure-viewing"] == ids.map(\.uuidString).joined(separator: ","))
        let v = RemoteViewers()
        v.keep(only: Set(ids))
        v.note(header: f["x-bromure-viewing"] ?? "")
        #expect(ids.allSatisfy { v.watching($0, within: 15) })
    }

    @Test("whole names, case-insensitive, values trimmed, the first of a repeat")
    func fields() {
        let f = ControlConnection.headerFields(ControlClient.requestHead("POST", "/x", bodyBytes: 42, extraHeaders: [
            ("X-Bromure-State-Delta", "1"), ("X-Not-Bromure-Viewing", "nope"),
        ]))
        #expect(f["content-length"] == "42" && f["connection"] == "close")
        #expect(f["x-bromure-state-delta"] == "1")
        #expect(f["x-bromure-viewing"] == nil)
        let g = ControlConnection.headerFields("GET /a:b HTTP/1.1\r\nX-A: 1\r\nx-a: 2\r\n Y-B :  3 \r\n\r\n")
        #expect(g == ["x-a": "1", "y-b": "3"])
    }
}
