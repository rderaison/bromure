import Foundation
import Testing
@testable import bromure_ac

struct ClaudeDashboardImportTests {
    private func convert(_ source: String, _ name: String = "metrics.tsx") throws -> ClaudeDashboardImport {
        try ClaudeDashboardImport.convert(Data(source.utf8), name: name)
    }

    @Test func pluginSnapshot() throws {
        let mod = try #require(convert("""
        throw Error("must never run");
        const region: string = 'Montréal';
        const values = [[1, 2], [3, 4]];
        export function draw() {return <Box flexDirection="column">
          <Text bold>{region}</Text><Heatmap data={values} columns={["A","B"]} rows={["1","2"]}/>
          <Table headers={["Name","Count"]} rows={[[region,10]]}/>
          <Progress label="Capacity" value={0.75}/><Text>{loadData()}</Text>
        </Box>}
        """).mod)
        #expect(mod.widgets.map(\.kind) == ["box","text","heatmap","table"])
        #expect(mod.widgets[1].text == "Montréal")
        #expect(mod.widgets[1].parent == mod.widgets[0].id)
        #expect(mod.widgets[2].values == [1,2,3,4])
        #expect(mod.widgets[3].text == "Montréal\t10")
        #expect(mod.rows.first?.percent == 75)
        #expect(mod.note?.contains("skipped") == true)
    }

    @Test func offlineHTML() throws {
        let source = "<!doctype html><button onclick='this.textContent=42'>Count</button>"
        let mod = try #require(convert(source, "counter.html").mod)
        #expect(mod.localHTML == source)
        #expect(ImportedHTMLView.document(source).contains("default-src 'none'"))
        let remote = AgentMod.parse("show_mod", #"{"id":"panel","title":"A","note":"hi","localHTML":"<script>wrong()</script>"}"#)
        #expect(remote?.localHTML == nil)
    }

    @Test func validation() throws {
        let svg = try #require(convert("<svg viewBox='0 0 20 20'><circle r='4'/></svg>", "demo.svg").mod)
        #expect(svg.widgets.first?.kind == "svg")
        for (source,name) in [
            ("export const f=()=> <Text>{getTitle()}</Text>", "dynamic.tsx"),
            ("not a dashboard", "report.html"),
            (#"{"widgets":[{"kind":"text","text":"Hello"}],"files":[{"path":"/tmp/test"}]}"#, "unsafe.json"),
            (#"{"widgets":[{"kind":"bogus"}]}"#, "bad.json"),
            ("{}", "bad.json"), (String(repeating: "x", count: 524289), "huge.tsx")
        ] { #expect(throws: Error.self) { try convert(source,name) } }
    }

    @Test func importScopeAndRemoval() throws {
        let scope = UUID().uuidString
        let folder = try ClaudeDashboardImport.directory(scope)
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = try convert(#"{"title":"Weekly","rows":[{"label":"Runs","value":"42"}]}"#, "weekly.json")
        let saved = try record.save(in: scope)
        #expect(ClaudeDashboardImport.load(scope) == [saved])
        #expect(ClaudeDashboardImport.load(UUID().uuidString).isEmpty)
        try ClaudeDashboardImport.remove(saved, from: scope)
        #expect(ClaudeDashboardImport.load(scope).isEmpty)
    }
}
