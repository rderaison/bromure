import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

// Board: "Over a slow link, loading a transcript can take a very long time".
// A fat client opened a chat on a 1.5 MB read, and a resting session on the
// whole conversation (tens of MB on a client just started, with no copy of
// its own): nothing on screen until all of it came. Now the last page comes
// first and the rest follows behind it.

@Suite("A slow link shows the transcript's last page first")
@MainActor
struct TranscriptFirstPageTests {

    // MARK: The server's last page

    private static func lines(_ n: Int, size: Int) -> Data {
        var d = Data()
        for i in 0..<n {
            let pad = String(repeating: "x", count: max(0, size - 12))
            d.append(Data(#"{"i":\#(i),"p":"\#(pad)"}"#.utf8)); d.append(0x0A)
        }
        return d
    }

    @Test("the tail is whole lines from the end; a short transcript comes whole")
    func tailLines() {
        let d = Self.lines(100, size: 100)
        let t = SessionTranscriptCache.tail(d, bytes: 1_000)
        #expect(t.count <= 1_000 && t.count > 800)
        #expect(t.first == UInt8(ascii: "{") && t.last == 0x0A)
        #expect(d.suffix(t.count) == t)
        // A line before the cut starts it, never a piece of one.
        #expect(d[d.count - t.count - 1] == 0x0A)
        #expect(SessionTranscriptCache.tail(d, bytes: d.count) == d)
        #expect(SessionTranscriptCache.tail(d, bytes: d.count + 10) == d)
    }

    @Test("a last record longer than the page still comes, from its start")
    func tailLongRecord() {
        var d = Self.lines(10, size: 100)
        let big = Self.lines(1, size: 5_000)
        d.append(big)
        #expect(SessionTranscriptCache.tail(d, bytes: 1_000) == big)
        // One line only, no newline at the end: all of it.
        let one = Data(String(repeating: "y", count: 3_000).utf8)
        #expect(SessionTranscriptCache.tail(one, bytes: 1_000) == one)
        // Without a final newline, the last line is still whole.
        var open = Self.lines(20, size: 100)
        open.append(Data(#"{"last":true}"#.utf8))
        let t = SessionTranscriptCache.tail(open, bytes: 500)
        #expect(t.first == UInt8(ascii: "{") && String(decoding: t, as: UTF8.self).hasSuffix(#"{"last":true}"#))
    }

    // The app's server and its chat; the Linux daemon's route is tested in
    // linux/ACLinux (SessionReadTests).
    #if !canImport(ACLinux)
    private nonisolated static func get(_ socketPath: String, _ path: String) throws -> (Int, [String: Any]) {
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
        let head = "GET \(path) HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        _ = Data(head.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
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

    @Test("GET …/transcript-tail sends the last page and the whole size; …/transcript the whole")
    func route() async throws {
        let path = NSTemporaryDirectory() + "tt-\(UUID().uuidString.prefix(6)).sock"
        let server = ACAutomationServer(unixSocketPath: path)
        let whole = Self.lines(3_000, size: 100)   // 300 KB, past one page
        let sid = UUID()
        server.onAgentSessionTranscript = { id in id == sid ? whole : nil }
        server.start()
        defer { server.stop(); unlink(path) }
        try await Task.sleep(for: .milliseconds(200))
        let tail = try await Task.detached { try Self.get(path, "/agent-sessions/\(sid.uuidString)/transcript-tail") }.value
        #expect(tail.0 == 200)
        let page = try #require((tail.1["transcript"] as? String).flatMap { Data(base64Encoded: $0) })
        #expect(page == SessionTranscriptCache.tail(whole, bytes: SessionTranscriptCache.tailBytes))
        #expect(page.count < whole.count && page.count > SessionTranscriptCache.tailBytes - 200)
        #expect((tail.1["size"] as? NSNumber)?.intValue == whole.count)
        let full = try await Task.detached { try Self.get(path, "/agent-sessions/\(sid.uuidString)/transcript") }.value
        #expect(full.0 == 200 && (full.1["transcript"] as? String).flatMap { Data(base64Encoded: $0) } == whole)
        #expect(full.1["size"] == nil)
        let none = try await Task.detached { try Self.get(path, "/agent-sessions/\(UUID().uuidString)/transcript-tail") }.value
        #expect(none.0 == 404)
    }

    // MARK: A live chat's first read

    /// A machine serving `file` the way the guest's chunk command reads it,
    /// noting each read's window.
    private final class Provider: BeautifiedTranscriptProvider {
        let file: Data
        let first: Int?, window: Int
        var reads: [(mode: String, bytes: Int)] = []
        init(file: Data, first: Int?, window: Int) { self.file = file; self.first = first; self.window = window }
        var accent: Color { .blue }
        var historyBytesHint: Int? { window }
        var firstReadBytesHint: Int? { first }
        func activeTabIndex() -> Int? { 0 }
        func isWorking() -> Bool { false }
        func guestFileOp(_ op: [String: Any]) async -> [String: Any]? { nil }
        func execGuest(_ command: String, timeout: Int) async -> String? {
            if command.contains("capture-pane") { return "" }
            if command.contains("pane_current_path") { return "/home/ubuntu/p\n0\n" }
            let path = "/home/ubuntu/.claude/projects/p/s.jsonl"
            let re = try! NSRegularExpression(pattern: #"python3 - "\$f" ('[^']*'|\S+) (-?\d+) (\d+) (tail|earlier)"#)
            let ns = command as NSString
            guard let r = re.firstMatch(in: command, range: NSRange(location: 0, length: ns.length)) else { return nil }
            let g = { (i: Int) in ns.substring(with: r.range(at: i)) }
            let known = g(1).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            let off = Int(g(2))!, want = Int(g(3))!
            let earlier = g(4) == "earlier"
            reads.append((g(4), want))
            let size = file.count
            var start: Int, end: Int
            if earlier {
                end = min(max(off, 0), size)
                start = max(0, end - want)
                if start > 0, let nl = file[start..<end].firstIndex(of: 0x0A) { start = nl + 1 }
            } else {
                let fresh = known != path || off < 0 || off > size
                start = fresh ? max(0, size - want) : off
                if fresh, start > 0 { start = (file[..<start].lastIndex(of: 0x0A) ?? -1) + 1 }
                end = size
            }
            return "\(path)\n\n\(size)\n\(start)\n\(end)\n" + String(decoding: file[start..<end], as: UTF8.self)
        }
    }

    private static func conversation(_ n: Int, answer: Int) -> Data {
        var d = Data()
        for i in 1...n {
            let a = String(repeating: "w", count: answer)
            d.append(Data((#"{"type":"user","message":{"role":"user","content":"prompt \#(i)"},"timestamp":"2026-01-01T00:00:00Z"}"# + "\n").utf8))
            d.append(Data((#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"answer \#(i) \#(a)"}]},"timestamp":"2026-01-01T00:00:00Z"}"# + "\n").utf8))
        }
        return d
    }

    private func run(_ p: Provider, until done: @escaping (BeautifiedSessionModel) -> Bool) async -> BeautifiedSessionModel {
        let model = BeautifiedSessionModel(provider: p)
        model.start()
        let until = Date().addingTimeInterval(60)
        while !done(model), Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
        // A poll after the backfill, to see the window the next reads take.
        let n = p.reads.count
        while p.reads.count == n, Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
        model.stop()
        return model
    }

    @Test("the first read takes the last page; the turns before it follow, and polls keep the full window")
    func firstPageThenBackfill() async {
        let p = Provider(file: Self.conversation(12, answer: 3_000), first: 1_000, window: 8_000)
        let model = await run(p) { BeautifiedSessionModel.userPrompts(in: $0.items) >= BeautifiedSessionModel.continuityPrompts }
        #expect(p.reads.first?.mode == "tail" && p.reads.first?.bytes == 1_000)
        #expect(p.reads.dropFirst().allSatisfy { $0.bytes == 8_000 }, "\(p.reads)")
        #expect(p.reads.contains { $0.mode == "earlier" })
        #expect(p.reads.dropFirst().contains { $0.mode == "tail" })
        #expect(BeautifiedSessionModel.userPrompts(in: model.items) >= 5)
        #expect(model.canLoadEarlier)
    }

    @Test("a first page already holding the last prompts is still topped up to the full window")
    func shortTurnsTopUp() async {
        let file = Self.conversation(60, answer: 40)
        let p = Provider(file: file, first: 2_500, window: 8_000)
        let model = await run(p) { $0.historyHeldBytes >= 8_000 }
        #expect(p.reads.first?.bytes == 2_500)
        // The last page alone already holds the prompts continuity wants.
        #expect(SessionTranscriptCache.tail(file, bytes: 2_500).split(separator: 0x0A)
                    .filter { $0.starts(with: Data(#"{"type":"user""#.utf8)) }.count >= BeautifiedSessionModel.continuityPrompts)
        #expect(model.historyHeldBytes >= 8_000)
        #expect(model.historyHeldBytes < file.count)
    }

    @Test("without a first-page hint, the first read is the window, as before")
    func noHint() async {
        let p = Provider(file: Self.conversation(12, answer: 3_000), first: nil, window: 8_000)
        _ = await run(p) { BeautifiedSessionModel.userPrompts(in: $0.items) >= BeautifiedSessionModel.continuityPrompts }
        #expect(p.reads.first?.bytes == 8_000)
    }

    @Test("the fat client's and an attached machine's chats ask for the last page first")
    func wiring() throws {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = { (p: String) in try String(contentsOf: top.appendingPathComponent(p), encoding: .utf8) }
        for f in ["Sources/AgentCoding/FatClientController.swift", "Sources/AgentCoding/MachineChat.swift"] {
            #expect(try src(f).contains("var firstReadBytesHint: Int? { BeautifiedSessionModel.firstPageBytes }"), "\(f)")
        }
        // The resting view's last page on the fat client.
        #expect(try src("Sources/AgentCoding/FatClientController.swift").contains("await c.fetchSessionTranscriptTail(s.id)"))
        #expect(try src("linux/ACLinux/Sources/ACLinux/Daemon.swift").contains("agentSessionTranscript(id, tailOnly: true)"))
    }
    #endif
}
