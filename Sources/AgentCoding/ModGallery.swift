import AppKit
import SwiftUI

extension ACAppDelegate {
    @objc func showModGallery() { ModGallery.open() }
}

/// Exercise the real Mod renderer without a running VM or an agent account.
private struct ModGallery: View {
    @State private var kind = "line"
    @State private var run = 0
    @State private var prompt = ""
    private let kinds = ["line", "bar", "area", "point"]

    static func open() {
        let window = NSWindow(contentViewController: NSHostingController(rootView: ModGallery()))
        window.title = "Mod Gallery"
        let height = min(810, (NSScreen.main?.visibleFrame.height ?? 860) - 70)
        window.setContentSize(NSSize(width: 680, height: height))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var panel: AgentMod? {
        let labels = (0..<9).map { "#\(112 + $0 + run)" }
        let mac = [61, 48, 52, 58, 43, 47, 36, 34, 28, 32, 26, 30, 25, 29, 27, 24]
        let linux = [36, 33, 38, 32, 30, 33, 27, 24, 19, 21, 18, 19, 21, 18, 20, 16]
        let series: [[String: Any]] = [
            ["name": "macOS", "values": Array(mac[run..<(run+9)])],
            ["name": "Linux", "values": Array(linux[run..<(run+9)])],
        ]
        let chart: [String: Any] = ["title": "Build time", "kind": kind, "unit": "s",
                                    "labels": labels, "series": series]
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

    private var reader: DisplayFileReader {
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

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Chart", selection: $kind) {
                    ForEach(kinds, id: \.self) { Text($0.capitalized).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 340)
                Spacer()
                Button("Next run", systemImage: "arrow.clockwise") { run = (run + 1) % 8 }
                    .buttonStyle(.borderedProminent)
            }.padding()
            Divider()
            ScrollView {
                if let panel {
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
            Text("Sample data · Select a chart point to inspect it. Actions preview a prompt and never send it.")
                .font(.callout).foregroundStyle(.secondary).padding(10)
        }.frame(minWidth: 510, idealWidth: 680, maxWidth: .infinity, minHeight: 400, idealHeight: 760, maxHeight: .infinity)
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
