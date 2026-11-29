import Testing
import Foundation
@testable import bromure_ac

/// /state carries a finished delegation summarized: a long-lived host had
/// 1,770 of them, each with its whole thread — 18 MB of the 28 MB first
/// update a hosted client waited ~9 s for over the relay.
@Suite("Delegation mirror summary")
struct DelegationMirrorTests {
    private func record(_ status: Delegation.Status, brief: String = String(repeating: "b", count: 5000)) -> Delegation {
        var d = Delegation(profileID: UUID(), parentSessionID: UUID(), childSessionID: UUID(),
                           title: "t", brief: brief)
        d.status = status
        var b = DelegationMessage(kind: .brief, from: .parent, to: .child, text: brief, files: ["/in/a.txt"])
        b.readAt = Date()
        var r = DelegationMessage(kind: .report, from: .child, to: .parent, text: String(repeating: "r", count: 4000))
        r.readAt = Date()
        var del = DelegationMessage(kind: .deliver, from: .child, to: .parent, text: "done")
        del.readAt = Date()
        d.messages = [b, r, del]
        return d
    }

    @Test("An open delegation is whole")
    func openWhole() {
        for s in [Delegation.Status.starting, .working, .waitingForParent, .delivered] {
            let d = record(s)
            #expect(d.mirrored == d)
        }
    }

    @Test("A finished one keeps its last word, files and a short brief")
    func finishedSummarized() {
        let d = record(.done)
        let m = d.mirrored
        #expect(m.summarized == true)
        #expect(m.brief.count == Delegation.mirroredBriefLimit + 1)
        #expect(m.lastMessage?.id == d.lastMessage?.id)
        #expect(m.lastMessage?.text == "done")
        #expect(m.messages.first?.files == ["/in/a.txt"])
        #expect((m.messages.first?.text.count ?? 0) <= Delegation.mirroredBriefLimit + 1)
        #expect(!m.messages.contains { $0.kind == .report })
        #expect(m.id == d.id && m.status == d.status && m.title == d.title)
    }

    @Test("Unread messages to the parent survive: a fat client still delivers them")
    func unreadKept() {
        var d = record(.failed)
        let note = DelegationMessage(kind: .note, from: .host, to: .parent, text: "ended")
        let unreadReport = DelegationMessage(kind: .report, from: .child, to: .parent, text: "late")
        d.messages.insert(unreadReport, at: 1)
        d.messages.append(note)
        let m = d.mirrored
        #expect(m.unread(for: .parent).map(\.id) == d.unread(for: .parent).map(\.id))
        #expect(m.unread(for: .parent).count == 2)
    }

    @Test("A short brief is left alone; it still decodes on an older client's shape")
    func shortBriefAndCodable() throws {
        let d = record(.cancelled, brief: "short")
        #expect(d.mirrored.brief == "short")
        let data = try JSONEncoder().encode(d.mirrored)
        let back = try JSONDecoder().decode(Delegation.self, from: data)
        #expect(back.summarized == true)
        var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        legacy.removeValue(forKey: "summarized")
        let old = try JSONDecoder().decode(Delegation.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.summarized == nil)
    }

    /// GET over the control socket; the status and JSON body.
    private func get(_ socketPath: String, _ path: String) throws -> (Int, [String: Any]) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            socketPath.utf8CString.withUnsafeBytes { raw.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0.prefix(raw.count))) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(ok == 0)
        let req = Data("GET \(path) HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".utf8)
        _ = req.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reply.append(contentsOf: buf[0..<n])
        }
        let text = String(decoding: reply, as: UTF8.self)
        let status = Int(text.split(separator: " ").dropFirst().first ?? "") ?? 0
        let bodyText = text.range(of: "\r\n\r\n").map { String(text[$0.upperBound...]) } ?? ""
        let obj = (try? JSONSerialization.jsonObject(with: Data(bodyText.utf8))) as? [String: Any] ?? [:]
        return (status, obj)
    }

    @Test("GET /delegations/{id} returns the whole record; an unknown or bad id doesn't")
    func wholeRecordRoute() async throws {
        let path = NSTemporaryDirectory() + "dm-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        let d = record(.done)
        server.onGetDelegation = { id in
            id == d.id ? ["id": d.id.uuidString, "brief": d.brief, "messages": d.messages.count] : nil
        }
        server.start()
        defer { server.stop(); unlink(path) }
        try await Task.sleep(for: .milliseconds(200))
        let hit = try await Task.detached { try get(path, "/delegations/\(d.id.uuidString)") }.value
        #expect(hit.0 == 200)
        #expect((hit.1["brief"] as? String)?.count == 5000)
        #expect(hit.1["messages"] as? Int == 3)
        let miss = try await Task.detached { try get(path, "/delegations/\(UUID().uuidString)") }.value
        #expect(miss.0 == 404)
        let bad = try await Task.detached { try get(path, "/delegations/not-an-id") }.value
        #expect(bad.0 == 400)
    }
}
