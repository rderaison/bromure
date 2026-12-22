import Foundation

/// The app delegate's source, for the tests that check how it is wired:
/// `BromureAC.swift`, then its extensions (`App+*.swift`), then the files
/// that were once part of it.
enum AppSource {
    static func text() throws -> String {
        let dir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AgentCoding")
        let parts = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("App+") && $0.hasSuffix(".swift") }.sorted()
        return try (["BromureAC.swift"] + parts + ["AppCommands.swift", "MainMenu.swift", "RunningSession.swift", "RebuildBaseImage.swift"])
            .map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }
            .joined(separator: "\n")
    }
}
