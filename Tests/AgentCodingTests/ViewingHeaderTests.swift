import Foundation
import Testing
@testable import bromure_ac

/// Finding (CWE-20): "Viewing header parser drops the last workspace on every
/// standard poll". The server cut the `X-Bromure-Viewing` value at "\r" or
/// "\n" Characters — but "\r\n" is ONE Character, equal to neither, so the
/// value ran on into `Connection: close`, the last id failed to parse, and a
/// one-workspace poll noted no viewer.
@Suite("The control server reads a fat client's request head")
struct ViewingHeaderTests {
    static func head(_ viewing: [UUID]) -> String {
        ControlClient.requestHead("GET", "/state", bodyBytes: 0, extraHeaders: [
            ("X-Bromure-Console-Idle-Ms", "1200"),
            ("X-Bromure-Viewing", viewing.map(\.uuidString).joined(separator: ",")),
        ])
    }

    @Test("one workspace, as ControlClient sends it, is noted")
    func oneWorkspace() {
        let a = UUID()
        let f = ACAutomationServer.headerFields(Self.head([a]))
        #expect(f["x-bromure-viewing"] == a.uuidString)
        let v = RemoteViewers()
        v.keep(only: [a])   // running, as Memory saver's tick says
        v.note(header: f["x-bromure-viewing"] ?? "")
        #expect(v.watching(a, within: 15))
    }

    @Test("several workspaces: the last one too")
    func several() {
        let ids = [UUID(), UUID(), UUID()]
        let v = RemoteViewers()
        v.keep(only: Set(ids))   // running, as Memory saver's tick says
        v.note(header: ACAutomationServer.headerFields(Self.head(ids))["x-bromure-viewing"] ?? "")
        #expect(ids.allSatisfy { v.watching($0, within: 15) })
    }

    @Test("the other fields: whole names, case-insensitive, values trimmed")
    func fields() {
        let f = ACAutomationServer.headerFields(ControlClient.requestHead("POST", "/x", bodyBytes: 42, extraHeaders: [
            ("X-Bromure-State-Delta", "1"), ("X-Not-Bromure-Viewing", "nope"),
        ]))
        #expect(f["content-length"] == "42" && f["x-bromure-gzip"] == "1")
        #expect(f["x-bromure-state-delta"] == "1" && f["connection"] == "close")
        #expect(f["x-bromure-viewing"] == nil)   // not matched inside another name
        // The request line is no field, and a repeated field keeps its first value.
        let g = ACAutomationServer.headerFields("GET /a:b HTTP/1.1\r\nX-A: 1\r\nx-a: 2\r\n\r\n")
        #expect(g == ["x-a": "1"])
    }

    @Test("CRLF elsewhere: lines and words split at it")
    func crlfElsewhere() {
        let (slug, msg) = ACAppDelegate.splitWorktreeError("run-slug: review-abc\r\nreview: refused")
        #expect(slug == "review-abc" && msg == "review: refused")
        #expect(NetworkLineage.words("ls\r\n-la") == ["ls", "-la"])
    }
}
