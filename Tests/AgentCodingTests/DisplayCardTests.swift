import Foundation
import Testing
@testable import bromure_ac

@Suite("Display MCP cards")
struct DisplayCardTests {
    @Test("a display call is read whatever the agent calls MCP tools")
    func parsesEveryAgentsNaming() {
        let media = #"{"path":"/tmp/a.png","title":"Dots","caption":"c"}"#
        for name in ["mcp__display__show_media", "display__show_media", "display.show_media", "show_media"] {
            #expect(DisplayRequest.parse(name: name, detail: media)
                    == .media(path: "/tmp/a.png", title: "Dots", caption: "c"), Comment(rawValue: name))
        }
        // A relative path can't be read off the machine: not a card.
        #expect(DisplayRequest.parse(name: "mcp__display__show_media", detail: #"{"path":"a.png"}"#) == nil)
        // Someone else's show_media isn't ours.
        #expect(DisplayRequest.parse(name: "mcp__gallery__show_media", detail: media) == nil)
        // A spec as an object or as a JSON string, normalized the same way.
        let obj = DisplayRequest.parse(name: "mcp__display__show_chart",
                                       detail: #"{"spec":{"mark":"bar","data":{"values":[]}}}"#)
        let str = DisplayRequest.parse(name: "mcp__display__show_chart",
                                       detail: #"{"spec":"{\"mark\":\"bar\",\"data\":{\"values\":[]}}"}"#)
        #expect(obj != nil)
        #expect(obj == str)
    }

    @Test("send_file becomes a download card")
    func parsesSendFile() {
        #expect(DisplayRequest.parse(name: "mcp__display__send_file", detail: #"{"path":"/tmp/out.zip","note":"the build"}"#)
                == .file(path: "/tmp/out.zip", note: "the build"))
        #expect(DisplayRequest.parse(name: "display.send_file", detail: #"{"path":"/tmp/out.zip"}"#)
                == .file(path: "/tmp/out.zip", note: nil))
        #expect(DisplayRequest.parse(name: "mcp__display__send_file", detail: #"{"path":"out.zip"}"#) == nil)
        #expect(DisplayRequest.parse(name: "mcp__mail__send_file", detail: #"{"path":"/tmp/out.zip"}"#) == nil)
    }

    @Test("a download streams in chunks and lands under a free name")
    func streamsDownload() async throws {
        let blob = Data((0..<(13 * 1024 * 1024)).map { UInt8($0 % 251) })
        var reads = 0
        let reader = DisplayFileReader(read: { _, _ in nil }, op: { op in
            reads += 1
            let off = (op["offset"] as? Int64).map(Int.init) ?? (op["offset"] as? Int) ?? 0
            let len = min((op["length"] as? Int) ?? 0, blob.count - off)
            let chunk = blob.subdata(in: off..<(off + len))
            return ["data": chunk.base64EncodedString(), "size": blob.count, "eof": off + len >= blob.count]
        })
        #expect(await reader.size("/x") == Int64(blob.count))
        let dir = testTemp.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        FileManager.default.createFile(atPath: dir.appendingPathComponent("out.zip").path, contents: Data())
        reads = 0
        let dest = try await reader.download("/x", to: .unique(folder: dir, name: "out.zip")) { _, _ in }
        #expect(dest.lastPathComponent == "out 2.zip")
        #expect(reads == 3)
        #expect(try Data(contentsOf: dest) == blob)
        // Nothing half-written is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["out 2.zip", "out.zip"])
    }

    private static var displayMCP: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AgentCoding/Resources/vm-setup/bromure-display-mcp.py")
    }

    private func python(_ code: String) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", code]
        proc.currentDirectoryURL = Self.displayMCP.deletingLastPathComponent()
        let out = Pipe(); proc.standardOutput = out; proc.standardError = out
        try proc.run(); proc.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("Claude terminal plugins offer recovery until a native mod arrives")
    func terminalPlugin() {
        let path = "/.claude/dev-mods/00000000-0000-0000-0000-000000000001/incident-os-heatmap/hooks/register.tsx"
        func write(_ home: String) -> TranscriptItem {
            TranscriptItem(id: 1, kind: .toolUse(name: "Write", summary: home + path, detail: ""))
        }
        let record = """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Write","input":{"file_path":"/home/ubuntu\(path)"}}]}}
        """
        let parsed = AgentTranscript.parse(Data(record.utf8), agent: "claude")
        #expect(AgentMod.terminalPlugin(parsed) == "incident-os-heatmap")
        #expect(AgentMod.terminalPlugin([write("~")]) == "incident-os-heatmap")
        #expect(AgentMod.terminalPlugin([write("/home/ubuntu")]) == "incident-os-heatmap")
        #expect(AgentMod.terminalPlugin([write("/tmp")]) == nil)
        let panel = TranscriptItem(id: 2, kind: .toolUse(name: "mcp__display__show_mod", summary: "",
            detail: #"{"id":"heatmap","title":"Incidents","note":"Ready"}"#))
        #expect(AgentMod.terminalPlugin([write("~"), panel]) == nil)
        #expect(AgentMod.terminalPlugin([panel, write("~")]) != nil)
    }

    @Test("Mods are discoverable and validated over display MCP stdio")
    func modStdio() throws {
        let result = try python("""
            import json, subprocess, sys
            proc = subprocess.Popen([sys.executable, "bromure-display-mcp.py"], text=True,
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            def rpc(method, params):
                print(json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)), file=proc.stdin, flush=True)
                return json.loads(proc.stdout.readline())["result"]
            assert "show_mod" in rpc("initialize", {})["instructions"]
            mod = next(t for t in rpc("tools/list", {})["tools"] if t["name"] == "show_mod")
            assert "Bromure mod" in mod["description"]
            panel = dict(id="ci", title="CI", rows=[dict(label="Linux", value="ready", percent=100)])
            for change in [{}, {"id":"../"}, {"script":"x"}, {"rows":[]}, {"actions":[{}]}]:
                response = rpc("tools/call", dict(name="show_mod", arguments={**panel, **change}))
                assert bool(response.get("isError")) == bool(change)
            chart = dict(kind="line", title="Latency", labels=["A","B"], series=[dict(name="p95",values=[3,1.5])])
            def publish(**fields):
                return not rpc("tools/call", dict(name="show_mod", arguments=dict(id="ci",title="CI",**fields))).get("isError")
            grid = dict(kind="heatmap",columns=["Low","High"],labels=["Linux"],values=[1,3])
            assert publish(widgets=[grid])
            assert not publish(widgets=[dict(grid,values=[1])])
            assert not publish(widgets=[dict(kind="link",href="file:///tmp/bad")])
            assert publish(widgets=[dict(kind="box",id="group"),dict(kind="input",parent="group",id="owner")])
            assert not publish(widgets=[dict(kind="input",id="owner",parent="missing")])
            assert publish(charts=[chart])
            assert not publish(charts=[dict(chart, labels=["a"])])
            assert not publish(charts=[dict(chart, labels=["a", "a"])])
            assert not publish(charts=[dict(chart, series=[dict(name="bad", values=[True, 2])])])
            # What the clients would drop is refused here, where the agent is told.
            donut = dict(chart, kind="donut")
            assert publish(charts=[donut])
            assert not publish(charts=[dict(donut, series=[dict(name="s", values=[1, -1])])])
            assert not publish(charts=[dict(donut, series=[dict(name="s", values=[0, 0])])])
            assert not publish(charts=[dict(donut, series=[dict(name=n, values=[1, 2]) for n in "ab"])])
            assert not publish(media=[dict(path="https://example.org/image.png")])
            import tempfile
            with tempfile.NamedTemporaryFile(suffix=".png") as image:
                assert publish(media=[dict(path=image.name)], files=[dict(path=image.name)], charts=[chart])
            proc.stdin.close()
            assert proc.wait() == 0
            print("ok")
            """)
        #expect(result == "ok")
    }

    @Test("the host finds the machine's kept copy under the name the display server gives it")
    func keptNamingMatches() throws {
        let path = "/tmp/shots/Home Page.PNG"
        let py = try python("""
            import importlib.util
            s = importlib.util.spec_from_file_location("d", "bromure-display-mcp.py")
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            print(m.kept_path("\(path)"))
            """)
        #expect(py == DisplayKeep.path(for: path))
        #expect(DisplayKeep.path(for: path).hasPrefix("/home/ubuntu/.bromure/display/"))
        #expect(DisplayKeep.path(for: path).hasSuffix(".png"))
    }

    @Test("showing a file keeps a copy, the oldest dropped past the budget")
    func serverKeepsCopies() throws {
        let out = try python("""
            import importlib.util, os, tempfile, time
            s = importlib.util.spec_from_file_location("d", "bromure-display-mcp.py")
            m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
            d = tempfile.mkdtemp(); m.KEEP_DIR = os.path.join(d, "keep"); m.KEEP_BUDGET = 25
            paths = []
            for i in range(3):
                p = os.path.join(d, "shot%d.png" % i)
                open(p, "wb").write(b"x" * 10)
                m.keep(p); paths.append(p); time.sleep(0.02)
            os.remove(paths[2])
            print(os.path.exists(m.kept_path(paths[2])), os.path.exists(m.kept_path(paths[1])),
                  os.path.exists(m.kept_path(paths[0])))
            """)
        // The newest survives its original's deletion; past 25 bytes the oldest goes.
        #expect(out == "True True False")
    }

    @Test("a card whose file is gone shows the kept copy; cache keys don't cross machines")
    func readerFallsBack() async {
        let kept = DisplayKeep.path(for: "/tmp/gone.png")
        var r = DisplayFileReader(read: { path, _ in path == kept ? Data([1, 2, 3]) : nil })
        r.scope = "host-a:ws:0"
        #expect(await r.readKept("/tmp/gone.png", 100) == Data([1, 2, 3]))
        #expect(await r.readKept("/tmp/never.png", 100) == nil)
        var other = r
        other.scope = "host-b:ws:0"
        #expect(r.cacheKey("/tmp/shot.png") != other.cacheKey("/tmp/shot.png"))
    }

    @Test("a display call is shown, never folded into the activity line")
    func notFolded() {
        let show = TranscriptItem(id: 1, kind: .toolUse(name: "mcp__display__show_chart", summary: "",
                                                        detail: #"{"spec":{"mark":"bar"}}"#), timestamp: nil)
        let bash = TranscriptItem(id: 2, kind: .toolUse(name: "Bash", summary: "ls", detail: "{}"), timestamp: nil)
        #expect(!TranscriptRow.isActivity(show))
        #expect(TranscriptRow.isActivity(bash))
    }

    @Test("every agent is given the display server, pre-approved")
    func registered() {
        let claude = SessionDisk.claudeCodeMCPConfig(servers: [])
        #expect(claude.contains("\"display\""))
        #expect(claude.contains("bromure-display-mcp.py"))
        let codex = SessionDisk.codexMCPConfig(servers: [])
        #expect(codex.contains("[mcp_servers.display]"))
        #expect(ProfileStore.claudeAlwaysAllowed.contains("mcp__display"))
    }
}

extension DisplayCardTests {
    @Test func widgetFeedKeepsPublishedControls() throws {
        let json = #"{"id":"os","title":"Demo","widgets":[{"kind":"tabs","id":"tab","options":["A","B"]},{"kind":"heatmap","id":"counts","when":"tab=A","columns":["Low"],"labels":["Linux"],"values":[2]}]}"#
        let mod = try #require(AgentMod.parse("mcp__display__show_mod", json))
        let feed = #"{"id":"os","title":"Data","widgets":[{"kind":"heatmap","id":"counts","columns":["Low"],"labels":["Linux"],"values":[7]}]}"#
        let next = try #require(mod.updating(from: Data(feed.utf8)))
        #expect(next.widgets.count == 2)
        #expect(next.widgets.first?.kind == "tabs")
        #expect(next.widgets.last?.values == [7])
        #expect(next.widgets.last?.when == "tab=A")
        #expect(mod.updating(from: Data(json.utf8)) == nil)
        #expect(AgentMod.parse("show_mod", feed.replacingOccurrences(of: "[7]", with: "[]")) == nil)
        #expect(AgentMod.parse("show_mod", feed.replacingOccurrences(of: "heatmap", with: "script")) == nil)
    }
}

extension DisplayCardTests {
    @Test func matrixOrdering() throws {
        let json = #"{"title":"Incidents","id":"sample","charts":[{"kind":"bar","title":"Distribution","labels":["A","B","C"],"series":[{"name":"M","values":[1,3,5]},{"name":"H","values":[2,4,6]}]}],"media":[{"title":"Heat map: Severity","path":"/tmp/image.png"}]}"#
        let mod = try #require(AgentMod.parse("show_mod", json))
        #expect(mod.preferHeatmap)
        let matrix = mod.charts[0].matrix(heat: true)
        #expect(matrix.labels == ["A","B","C"])
        #expect(matrix.columns == ["M","H"])
        #expect(matrix.values == [1,2,3,4,5,6])
        #expect(AgentMod.parse("show_mod", json.replacingOccurrences(of: "bar", with: "heatmap")) != nil)
        #expect(AgentMod.parse("show_mod", json.replacingOccurrences(of: "Heat map", with: "Screenshot"))?.preferHeatmap == false)
    }
}
