import Foundation
import Testing

/// Every text the code asks for by `NSLocalizedString` is translated in every
/// language: a missing one shows in English amid the rest.
@Suite("Translation coverage")
struct TranslationCoverageTests {
    static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources")
    static let languages = ["fr", "de", "es", "pt", "ja", "zh-Hans", "zh-Hant"]
    /// Names that read the same everywhere.
    static let untranslated: Set = ["Hermes Agent", "OpenShell + Sentry"]

    @Test("Every NSLocalizedString key is in every language", arguments: ["AgentCoding", "Browser"])
    func coverage(app: String) throws {
        let folder = Self.sources.appendingPathComponent(app)
        let call = try NSRegularExpression(pattern: #"NSLocalizedString\(\s*("(?:[^"\\\n]|\\.)*"(?:\s*\+\s*"(?:[^"\\\n]|\\.)*")*)"#)
        let join = #""\s*\+\s*""#   // "one part " + "and the next"
        var used: [String: String] = [:]
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in call.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let literal = text[Range(match.range(at: 1), in: text)!].dropFirst().dropLast()
                let key = Self.unescaped(literal.replacingOccurrences(of: join, with: "", options: .regularExpression))
                // Interpolated, or nothing but a placeholder or a symbol.
                let words = key.replacingOccurrences(of: #"%[\d$.]*l*[@dufsx]"#, with: "", options: .regularExpression)
                guard !key.contains("\\("), words.range(of: "[A-Za-z]{2}", options: .regularExpression) != nil else { continue }
                used[key] = file.lastPathComponent
            }
        }
        #expect(used.count > 100)
        for language in Self.languages {
            let table = folder.appendingPathComponent("\(language).lproj/Localizable.strings")
            let have = try #require(NSDictionary(contentsOf: table) as? [String: String], "\(table.path) doesn't parse")
            let missing = used.keys.filter { have[$0] == nil && !Self.untranslated.contains($0) }.sorted()
            #expect(missing.isEmpty, "\(language): \(missing.map { "\(used[$0]!): \($0)" }.joined(separator: "\n"))")
        }
    }

    /// A Swift literal's text: `\n`, `\"`, `\\` and `\u{…}`.
    static func unescaped(_ literal: String) -> String {
        var out = "", rest = Substring(literal)
        while let c = rest.popFirst() {
            guard c == "\\", let next = rest.first else { out.append(c); continue }
            switch next {
            case "n": out.append("\n"); rest.removeFirst()
            case "t": out.append("\t"); rest.removeFirst()
            case "\"", "\\", "'": out.append(next); rest.removeFirst()
            case "u":
                guard let end = rest.firstIndex(of: "}"),
                      let code = UInt32(rest[..<end].dropFirst(2), radix: 16), let scalar = Unicode.Scalar(code)
                else { out.append(c); continue }
                out.unicodeScalars.append(scalar)
                rest = rest[rest.index(after: end)...]
            default: out.append(c)   // `\(`: an interpolation, left as it is
            }
        }
        return out
    }
}
