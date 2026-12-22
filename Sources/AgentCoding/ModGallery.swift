import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ACAppDelegate {
    @objc func showModGallery() { ModGallery.open() }
}

/// Exercise the real Mod renderer without a running VM or an agent account.
private struct ModGallery: View {
    @State private var kind = "overview"
    @State private var run = 0
    @State private var imported: AgentMod?
    @State private var picking = false
    @State private var problem: String?
    @State private var prompt = ""

    static func open() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ModGallery()))
        window.title = "Mod Gallery"
        let height = min(810, (NSScreen.main?.visibleFrame.height ?? 860) - 70)
        window.setContentSize(NSSize(width: 680, height: height))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var panel: AgentMod? { ModSamples.panel(kind, run: run) }
    private var reader: DisplayFileReader { ModSamples.reader(run: run) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if imported != nil {
                    Button("Samples", systemImage: "chevron.left") { imported = nil }
                    Spacer()
                } else {
                    Picker("Chart", selection: $kind) {
                        ForEach(ModSamples.kinds, id: \.self) { Text(verbatim: $0.capitalized).tag($0) }
                    }.labelsHidden().fixedSize()
                    Spacer()
                    Button("Next run", systemImage: "arrow.clockwise") { run = (run + 1) % 8 }
                        .buttonStyle(.borderedProminent)
                }
                Button("Import…", systemImage: "square.and.arrow.down") { picking = true }
                    .help("Preview a Claude dashboard")
            }.padding()
            Divider()
            ScrollView {
                if let panel = imported ?? panel {
                    ModPanel(mod: panel)
                        .environment(\.displayFileReader, reader)
                        .environment(\.modDraft, { prompt = $0 })
                        .padding()
                }
            }
            Divider()
            if !prompt.isEmpty {
                HStack {
                    TextField("Sample draft", text: $prompt, axis: .vertical).lineLimit(1...4)
                    Button("Clear") { prompt = "" }
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                    }
                }.padding()
            }
            Text(imported == nil ? "Sample data · Select a chart point to inspect it. Actions preview a prompt and never send it." : "Preview only · To keep this dashboard, import it from a session’s menu.")
                .font(.callout).foregroundStyle(.secondary).padding(10)
        }.frame(minWidth: 510, idealWidth: 680, maxWidth: .infinity, minHeight: 400, idealHeight: 760, maxHeight: .infinity)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data, .folder]) { result in
            Task {
                do {
                    let url = try result.get()
                    imported = try await Task.detached { try ClaudeDashboardImport.read(url).mod }.value
                    prompt = ""
                } catch { problem = error.localizedDescription }
            }
        }
        .alert("Couldn’t preview dashboard", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(verbatim: problem ?? "") }
    }
}

/// The gallery's sample panels, one per kind of chart and one of widgets.
enum ModSamples {
    static let kinds = ["overview", "line", "area", "bar", "donut", "point", "heatmap", "table", "sankey", "gantt", "widgets"]

    static func panel(_ kind: String, run: Int) -> AgentMod? {
        if kind == "widgets" {
            let demo = #"""
            {"id":"fleet-demo","title":"Incident explorer · Sample data","widgets":[
                {"kind":"tabs","id":"view","options":["Severity","History","Details"]},
                {"kind":"heatmap","when":"view=Severity","label":"Incidents by OS version","color":"#DF673A",
                 "columns":["Low","Medium","High","Critical"],"labels":["Ubuntu 22.04","Ubuntu 24.04","macOS 15.2","macOS 15.3"],
                 "values":[6,9,2,0,4,3,1,0,2,8,11,3,0,3,2,1]},
                {"kind":"markdown","when":"view=Severity","text":"**Tip** · Select a cell for the exact count."},
                {"kind":"raster","when":"view=History","label":"Daily volume","columns":["M","T","W","T","F","S","S"],
                 "labels":["A","B","C"],"values":[4,6,2,5,6,3,1,1,2,5,8,0,1,5,5,1,2,1,3,2,6]},
                {"kind":"box","id":"filters","layout":"row","when":"view=Details"},
                {"kind":"input","parent":"filters","id":"owner","label":"Team","value":"Platform"},
                {"kind":"select","parent":"filters","id":"severity","label":"Severity","options":["Critical","High"]},
                {"kind":"text","when":"view=Details","text":"{{owner}} · {{severity}}","style":"heading"},
                {"kind":"diff","when":"view=Details","text":"- 5 open\n+ 3 open"}]}
            """#
            return AgentMod.parse("show_mod", demo)
        }
        if kind == "overview" {
            let up = Double(run)
            let hosts = ["Ubuntu 24.04", "Ubuntu 22.04", "Debian 12", "macOS 15", "RHEL 9", "Windows 11", "Alpine", "FreeBSD"]
            let payload: [String: Any] = [
                "id": "fleet", "title": "Fleet overview", "note": "Sample data · Last 12 hours",
                "rows": [["label": "Hosts online", "value": "\(182 + run)", "tone": "good"],
                         ["label": "Patched", "value": "169 of 184", "percent": 92],
                         ["label": "Disk used", "value": "7.4 TB", "percent": 78, "tone": "warning"],
                         ["label": "Open alerts", "value": "3", "tone": "bad"]],
                "charts": [
                    ["title": "Requests", "kind": "area", "unit": "k/min",
                     "labels": (8..<20).map { "\($0):00" },
                     "series": [["name": "Requests", "values": [18, 24, 31, 29, 36, 42, 39, 47, 52, 49, 58, 64].map { $0 + up }]]],
                    ["title": "Hosts by system", "kind": "donut", "unit": "hosts", "labels": hosts,
                     "series": [["name": "Hosts", "values": [68 + up, 41, 29, 18, 13, 8, 4, 3]]]],
                    ["title": "Alerts by severity", "kind": "bar", "labels": ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"],
                     "series": [["name": "Warning", "values": [8, 6, 9, 5, 7, 3, 2]], ["name": "Critical", "values": [2, 1, 3, 1, 2, 0, 1]]]],
                    ["title": "Response time", "kind": "line", "unit": "ms",
                     "labels": (8..<20).map { "\($0):00" },
                     "series": [["name": "p95", "values": [210, 198, 240, 225, 190, 182, 205, 176, 168, 172, 159, 151]],
                                ["name": "Median", "values": [84, 80, 92, 88, 76, 74, 81, 70, 68, 69, 64, 61]]]]] as [[String: Any]],
                "actions": [["label": "Explain alerts", "prompt": "What caused the three open alerts?"]]
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
            return AgentMod.parse("show_mod", String(decoding: data, as: UTF8.self))
        }
        let chart: [String: Any]
        switch kind {
        case "donut":
            chart = ["title": "Hosts by system", "kind": "donut", "unit": "hosts",
                     "labels": ["Ubuntu", "Debian", "RHEL", "macOS", "Windows"],
                     "series": [["name": "Hosts", "values": [42 + run, 18, 12, 9, 6]]]]
        case "sankey":
            let links: [(String, String, Double)] = [
                ("Search", "Signed up", 420), ("Referral", "Signed up", 260), ("Ads", "Signed up", 180), ("Ads", "Left", 140),
                ("Signed up", "Trial", 610), ("Signed up", "Left", 250), ("Trial", "Paid", 340), ("Trial", "Left", 270)]
            chart = ["title": "Where customers come from", "kind": "sankey", "unit": "people",
                     "links": links.map { ["source": $0.0, "target": $0.1, "value": $0.2 + Double(run * 5)] as [String: Any] }]
        case "gantt":
            chart = ["title": "Release plan", "kind": "gantt", "tasks": [
                ["name": "Design", "start": "2027-03-01", "end": "2027-03-08", "progress": 100],
                ["name": "Server", "start": "2027-03-06", "end": "2027-03-19", "progress": 70, "dependsOn": ["Design"]],
                ["name": "Mac app", "start": "2027-03-09", "end": "2027-03-24", "progress": 45, "dependsOn": ["Design"]],
                ["name": "Testing", "start": "2027-03-22", "end": "2027-03-30", "progress": 10, "dependsOn": ["Server", "Mac app"]],
                ["name": "Release", "start": "2027-03-31", "end": "2027-04-02", "progress": 0, "dependsOn": ["Testing"]]] as [[String: Any]]]
        default:
            let labels = (0..<9).map { "#\(112 + $0 + run)" }
            let mac = [61, 48, 52, 58, 43, 47, 36, 34, 28, 32, 26, 30, 25, 29, 27, 24]
            let linux = [36, 33, 38, 32, 30, 33, 27, 24, 19, 21, 18, 19, 21, 18, 20, 16]
            let series: [[String: Any]] = [
                ["name": "macOS", "values": Array(mac[run..<(run+9)])],
                ["name": "Linux", "values": Array(linux[run..<(run+9)])],
            ]
            chart = ["title": "Build time", "kind": kind, "unit": "s", "labels": labels, "series": series]
        }
        let payload: [String: Any] = [
            "id": "builds", "title": "Release checks · Run #\(120 + run)",
            "charts": [chart],
            "media": [["title": "Test history", "path": "/sample/checks-\(run).png",
                       "caption": "Each column is one run. Amber checks needed a retry."]],
            "rows": [["label": "Checks", "value": "48 passed", "tone": "good"],
                     ["label": "Release branch", "value": "main"]],
            "actions": [["label": "Inspect retries", "prompt": "Which tests needed a retry in the latest run? Summarize the failures."],
                        ["label": "Compare builds", "prompt": "Compare the last two build times by platform and explain what changed."]]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return AgentMod.parse("show_mod", String(decoding: data, as: UTF8.self))
    }

    static func reader(run: Int) -> DisplayFileReader {
        let number = run
        return DisplayFileReader(read: { path, _ in
            guard path == "/sample/checks-\(number).png" else { return nil }
            return await MainActor.run {
                let image = ImageRenderer(content: TestHistory(run: number))
                image.scale = 2
                guard let cg = image.cgImage else { return nil }
                return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            }
        }, scope: "mod-gallery")
    }
}

/// Generate a PNG in memory, using the same path-based reader as workspace media.
private struct TestHistory: View {
    let run: Int
    var body: some View {
        VStack(spacing: 7) {
            ForEach(0..<6, id: \.self) { row in
                HStack(spacing: 5) {
                    Text(["Unit", "API", "UI", "Storage", "Network", "Smoke"][row])
                        .frame(width: 72, alignment: .leading)
                    ForEach(0..<24, id: \.self) { column in
                        let retry = ((column + run) * 11 + row * 7) % 23 < 2
                        RoundedRectangle(cornerRadius: 3)
                            .fill(retry ? Color.orange : Color.mint.opacity(0.78))
                            .frame(width: 15, height: 12)
                    }
                }
            }
        }.font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
            .padding(16).background(Color(red: 0.08, green: 0.12, blue: 0.18))
    }
}

/// Standalone gallery entry point. Doesn't attach to the VM store, start servers
/// or compete with a running host for its control socket.
@MainActor
final class ModGalleryApp: NSObject, NSApplicationDelegate {
    static func run() {
        let app = NSApplication.shared
        let delegate = ModGalleryApp()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appMenu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item); item.submenu = appMenu
        appMenu.addItem(withTitle: "Quit Mod Gallery", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        ModGallery.open()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// `bromure-ac __shot-ui mod-<sample>[-window]`: a sample as the chat draws it,
/// or as its own window does.
@MainActor
enum ModGalleryPreview {
    static func view(_ which: String) -> (AnyView, NSSize) {
        let window = which.hasSuffix("-window")
        let kind = window ? String(which.dropLast(7)) : which
        guard let mod = ModSamples.panel(kind, run: 0) else { return (AnyView(Text(verbatim: "No sample \(kind)")), NSSize(width: 400, height: 80)) }
        let reader = ModSamples.reader(run: 0)
        if window {
            return (AnyView(DashboardLayout(mod: mod, compact: false).environment(\.displayFileReader, reader)),
                    NSSize(width: 1120, height: kind == "overview" ? 960 : 780))
        }
        return (AnyView(VStack { ModPanel(mod: mod).environment(\.displayFileReader, reader); Spacer(minLength: 0) }.padding(20)
                    .background(ModBackdrop())),
                NSSize(width: 680, height: kind == "overview" ? 1240 : 760))
    }
}
