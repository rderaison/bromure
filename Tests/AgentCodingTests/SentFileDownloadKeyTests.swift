import Foundation
import Testing
@testable import bromure_ac

/// Board task: "File downloads can't share the same name". An agent sends
/// TEST.json, is asked for a change, and sends TEST.json again: the second
/// card already said "Downloaded" -- a download's state was keyed by the
/// file's path, so it was the first card's -- and the new file couldn't be
/// fetched. Now each send is its own download (the tool call behind it),
/// per chat.
@Suite("Sent files: each send_file is its own download")
@MainActor
struct SentFileDownloadKeyTests {
    @Test("two sends of one path are two downloads; one send keeps its key across redraws")
    func keys() {
        let first = DisplayDownloads.key(scope: "s1", path: "/home/ubuntu/TEST.json", sendID: "101")
        let again = DisplayDownloads.key(scope: "s1", path: "/home/ubuntu/TEST.json", sendID: "202")
        #expect(first != again)
        #expect(first == DisplayDownloads.key(scope: "s1", path: "/home/ubuntu/TEST.json", sendID: "101"))
        // Another chat's (another machine's) TEST.json is another file.
        #expect(first != DisplayDownloads.key(scope: "s2", path: "/home/ubuntu/TEST.json", sendID: "101"))
    }

    @Test("a second send's card starts fresh while the first one's download is done")
    func freshState() {
        let d = DisplayDownloads.shared
        let first = DisplayDownloads.key(scope: "t-\(UUID())", path: "/tmp/TEST.json", sendID: "1")
        let second = DisplayDownloads.key(scope: "t-\(UUID())", path: "/tmp/TEST.json", sendID: "2")
        #expect(d.state(first) == .idle && d.state(second) == .idle)
    }

    private func src(_ path: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path), encoding: .utf8)
    }

    @Test("the card's download, progress and size go by its send, which the transcript row passes down")
    func wired() throws {
        let cards = try src("Sources/AgentCoding/DisplayCards.swift")
        #expect(cards.contains("private var key: String { DisplayDownloads.key(scope: reader?.scope ?? \"\", path: path, sendID: sendID) }"))
        #expect(!cards.contains("private var key: String { path }"))
        #expect(cards.contains("downloads.sizes[key]"))
        #expect(cards.contains("FileDownloadCard(path: path, note: note, sendID: sendID)"))
        let transcript = try src("Sources/AgentCoding/ClaudeTranscriptView.swift")
        #expect(transcript.contains("ToolCallCard(name: name, summary: summary, detail: detail, callID: String(item.id))"))
        #expect(transcript.contains("DisplayCard(request: display, sendID: callID)"))
    }
}
