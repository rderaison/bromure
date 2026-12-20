import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// SessionTranscriptCache.lines scans the raw buffer (a fat client froze
/// for seconds splitting a long transcript through Data's accessors on the
/// main thread): the same lines as before, whatever the buffer's shape.
@Suite("Transcript cache: splitting into lines")
struct TranscriptLinesTests {
    /// The old splitter, as the reference.
    static func reference(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            let nl = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<nl]
            if line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) { lines.append(Data(line)) }
            start = nl < data.endIndex ? data.index(after: nl) : data.endIndex
        }
        return lines
    }

    @Test("blank, whitespace-only, CRLF, unterminated and empty input split as before")
    func shapes() {
        let cases = ["", "\n", "\n\n\n", "a", "a\n", "a\nb", "a\n\nb\n", " \t\r\n{\"x\":1}\r\n  \n{\"y\":2}",
                     "{\"a\":1}\n \n\t\n{\"b\":2}\n", "\r\n", "x\r", "  y  \n"]
        for c in cases {
            let d = Data(c.utf8)
            #expect(SessionTranscriptCache.lines(d) == Self.reference(d), "\(c.debugDescription)")
        }
    }

    @Test("a slice that doesn't start at zero splits from its own start")
    func slice() {
        let whole = Data("skip\n{\"a\":1}\n\n{\"b\":2}\npartial".utf8)
        let s = whole[5...]
        #expect(s.startIndex == 5)
        #expect(SessionTranscriptCache.lines(s) == Self.reference(s))
        #expect(SessionTranscriptCache.lines(s).map { String(decoding: $0, as: UTF8.self) }
                == ["{\"a\":1}", "{\"b\":2}", "partial"])
    }

    @Test("random buffers split as before")
    func random() {
        var g = SystemRandomNumberGenerator()
        let alphabet: [UInt8] = [0x0A, 0x0A, 0x20, 0x09, 0x0D, 0x61, 0x7B, 0x7D]
        for _ in 0..<200 {
            let d = Data((0..<Int.random(in: 0..<200, using: &g)).map { _ in alphabet.randomElement(using: &g)! })
            #expect(SessionTranscriptCache.lines(d) == Self.reference(d))
        }
    }
}
