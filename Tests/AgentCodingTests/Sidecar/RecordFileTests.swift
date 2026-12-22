import Foundation
import Testing

@Suite("Mac Sidecar: its session list survives a bad record")
struct MacSidecarRecordFileTests {
    private struct Record: Codable, Equatable { var id: UUID; var title: String }

    private func folder() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private func aside(_ d: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: d.path).filter { $0.contains(".unreadable-") }
    }

    @Test("the good records stay, and the file is kept aside once")
    func badRecord() throws {
        let d = try folder(); defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("sessions.json")
        let a = UUID(), b = UUID()
        let body = #"[{"id":"\#(a)","title":"a"},{"id":"\#(UUID())"},7,{"id":"\#(b)","title":"b"}]"#
        try body.write(to: url, atomically: true, encoding: .utf8)
        var f = RecordFile(url)
        let (records, problem) = f.load(Record.self, decoder: JSONDecoder())
        #expect(records == [.init(id: a, title: "a"), .init(id: b, title: "b")])
        #expect(problem != nil)
        for _ in 0..<2 { try f.save(JSONEncoder().encode(records)) }
        let kept = try aside(d)
        #expect(kept.count == 1)
        #expect(try String(contentsOf: d.appendingPathComponent(try #require(kept.first)), encoding: .utf8) == body)
        var again = RecordFile(url)
        #expect(again.load(Record.self, decoder: JSONDecoder()).problem == nil)
    }

    @Test("no file is no problem; a cut one is kept aside")
    func missingAndCut() throws {
        let d = try folder(); defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("sessions.json")
        var f = RecordFile(url)
        #expect(f.load(Record.self, decoder: JSONDecoder()).problem == nil)
        try f.save(Data("[]".utf8))
        #expect(try aside(d).isEmpty)
        try Data(#"[{"id":"#.utf8).write(to: url)
        var g = RecordFile(url)
        #expect(g.load(Record.self, decoder: JSONDecoder()).problem != nil)
        try g.save(Data("[]".utf8))
        #expect(try aside(d).count == 1)
    }

    @Test("a write that fails leaves the file")
    func failedWrite() throws {
        let d = try folder()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
                try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("sessions.json")
        try Data("[]".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: d.path)
        var f = RecordFile(url)
        #expect(throws: (any Error).self) { try f.save(Data("[1]".utf8)) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "[]")
    }
}
