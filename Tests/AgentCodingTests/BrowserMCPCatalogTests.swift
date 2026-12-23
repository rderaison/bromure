import Foundation
import Testing
@testable import bromure_ac

@Suite("The browser tools, as each machine is told them")
struct BrowserMCPCatalogTests {
    private static let go = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("sidecar/internal/browser")

    @Test("The Windows Sidecar's copy is this one (BROMURE_WRITE_CATALOG=1 rewrites it)")
    func goCopy() throws {
        let text = BrowserMCPCatalog.instructions(.machine)
        let tools = try JSONSerialization.data(withJSONObject: BrowserMCPCatalog.tools(.machine),
                                               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        let texts = Self.go.appendingPathComponent("catalog_instructions.txt")
        let list = Self.go.appendingPathComponent("catalog_tools.json")
        if ProcessInfo.processInfo.environment["BROMURE_WRITE_CATALOG"] == "1" {
            try Data(text.utf8).write(to: texts)
            try tools.write(to: list)
        }
        #expect(try String(contentsOf: texts, encoding: .utf8) == text)
        #expect(try Data(contentsOf: list) == tools)
    }

    @Test("localhost is this computer's on a Sidecar, and never a workspace's")
    func whereLocalhostLeads() throws {
        let machine = BrowserMCPCatalog.instructions(.machine), vm = BrowserMCPCatalog.instructions(.workspace)
        #expect(machine.contains("http://localhost:PORT") && !machine.contains("hostname -I") && !machine.contains("NEVER"))
        #expect(vm.contains("NEVER use http://localhost:PORT") && vm.contains("`hostname -I`"))
        func navigate(_ p: BrowserMCPCatalog.Place) throws -> (text: String, args: Set<String>) {
            let t = try #require(BrowserMCPCatalog.tools(p).first { $0["name"] as? String == "browser_navigate" })
            let schema = try #require(t["inputSchema"] as? [String: Any])
            #expect(schema["required"] as? [String] == ["url"])
            return (t["description"] as? String ?? "", Set((schema["properties"] as? [String: Any] ?? [:]).keys))
        }
        #expect(try navigate(.machine).args == ["url", "ports"])
        #expect(try navigate(.machine).text.contains("http://localhost:PORT"))
        #expect(try navigate(.workspace).args == ["url"])
        #expect(try navigate(.workspace).text.contains("NOT localhost/127.0.0.1"))
        #expect(BrowserMCPCatalog.tools(.machine).count == BrowserMCPCatalog.tools(.workspace).count)
    }
}
