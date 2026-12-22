import Foundation
import Testing
@testable import bromure_ac

/// The Mac Sidecar's display tools: what the chat can draw is accepted, what
/// it would drop is refused, and what's shown stays readable.
@Suite("The Mac Sidecar's display MCP server")
struct DisplayMCPTests {
    let home: String
    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("display-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    private func write(_ name: String, _ bytes: Int = 2048) -> String {
        let p = home + "/" + name
        FileManager.default.createFile(atPath: p, contents: Data(count: bytes))
        return p
    }

    @Test("it lists the four tools a workspace has, and leaves notifications unanswered")
    func handshake() throws {
        let list = try #require(DisplayMCP.answer(["id": 1, "method": "tools/list"], home: home))
        let tools = try #require((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(Set(tools.compactMap { $0["name"] as? String }) == ["show_mod", "show_media", "show_chart", "send_file"])
        #expect(DisplayMCP.answer(["method": "notifications/initialized"], home: home) == nil)
        #expect(DisplayMCP.answer(["id": 2, "method": "nope"], home: home)?["error"] != nil)
    }

    @Test("a PNG is shown, and its copy sits where the chat looks for it")
    func media() throws {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let png = write("shot.png")
        #expect(!DisplayMCP.call("show_media", ["path": png], home: home).isError)
        let kept = DisplayMCP.real(DisplayKeep.path(for: png), home: home)
        #expect(FileManager.default.fileExists(atPath: kept))
        let mode = try FileManager.default.attributesOfItem(atPath: kept)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // The home as a client names it.
        #expect(!DisplayMCP.call("show_media", ["path": "/home/ubuntu/shot.png"], home: home).isError)
    }

    @Test("a wrong path is refused", arguments: ["shot.png", "/nope/x.png", ""])
    func badPath(path: String) {
        #expect(DisplayMCP.call("show_media", ["path": path], home: home).isError)
        #expect(DisplayMCP.call("send_file", ["path": path], home: home).isError)
    }

    @Test("a folder and a text file aren't pictures; the text file can be sent")
    func kinds() {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let txt = write("a.txt")
        #expect(DisplayMCP.call("show_media", ["path": txt], home: home).isError)
        #expect(DisplayMCP.call("show_media", ["path": home], home: home).isError)
        #expect(DisplayMCP.call("send_file", ["path": home], home: home).isError)
        #expect(!DisplayMCP.call("send_file", ["path": txt], home: home).isError)
    }

    @Test("a chart needs a mark and inline data")
    func chart() {
        func bad(_ spec: Any) -> Bool { DisplayMCP.call("show_chart", ["spec": spec], home: home).isError }
        #expect(!bad(["mark": "bar", "data": ["values": [["a": 1]]]]))
        #expect(!bad(#"{"mark":"bar"}"#))
        #expect(bad(["mark": "bar", "data": ["url": "https://example.com/x.csv"]]))
        #expect(bad(["layer": [["mark": "bar", "data": ["url": "x"]]]]))
        #expect(bad(["encoding": [:]]))
        #expect(bad("nope"))
    }

    @Test("a mod the chat can't draw is refused")
    func mod() {
        defer { try? FileManager.default.removeItem(atPath: home) }
        func bad(_ more: [String: Any]) -> Bool {
            DisplayMCP.call("show_mod", ["id": "m", "title": "T"].merging(more) { $1 }, home: home).isError
        }
        func donut(_ values: [Double]) -> [String: Any] {
            ["charts": [["title": "C", "kind": "donut", "labels": ["a", "b"], "series": [["name": "s", "values": values]]]]]
        }
        #expect(!bad(["note": "hello"]))
        #expect(bad([:]))
        #expect(!bad(donut([1, 2])))
        #expect(bad(donut([-1, 2])))
        #expect(bad(donut([1])))
        #expect(!bad(["media": [["path": write("m.png")]]]))
        #expect(bad(["media": [["path": home + "/gone.png"]]]))
        #expect(bad(["note": String(repeating: "x", count: 70_000)]))
    }

    @Test("the oldest copies go past the budget, never the one just shown")
    func budget() {
        defer { try? FileManager.default.removeItem(atPath: home) }
        let a = write("a.png"), b = write("b.png")
        DisplayMCP.keep(a, home: home, budget: 3000)
        DisplayMCP.keep(b, home: home, budget: 3000)
        #expect(!FileManager.default.fileExists(atPath: DisplayMCP.keptURL(a, home: home).path))
        #expect(FileManager.default.fileExists(atPath: DisplayMCP.keptURL(b, home: home).path))
    }

    @Test("the Sidecars' tool lists are the workspace script's")
    func catalogCurrent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", root.appendingPathComponent("scripts/gen-display-catalog.py").path, "--check"]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }
}
