import ArgumentParser
import Cocoa
import Crypto
import Foundation
import IOKit
import SandboxEngine
import Sparkle
import SwiftUI
@preconcurrency import Virtualization

/// SPM resource bundle, with a fallback for the .app layout. SPM's
/// auto-generated `Bundle.module` looks for the bundle next to
/// `Bundle.main.bundleURL` (the .app root), but codesign requires
/// resources under `Contents/Resources/`. Reading `Bundle.module`
/// directly traps on a fresh-system .app launch — check the resource
/// dir first and only fall back to `Bundle.module` for `swift run`.
let acResourceBundle: Bundle = {
    let bundleName = "bromure_bromure-ac"
    if let resourceURL = Bundle.main.resourceURL,
       let bundle = Bundle(url: resourceURL.appendingPathComponent("\(bundleName).bundle")) {
        return bundle
    }
    return Bundle.module
}()

/// Makes Sparkle's scheduled update checks non-intrusive — a gentle reminder
/// instead of a focus-stealing modal that blocks the app (and, on a fat-client
/// server, its control loop) until answered. The user can still trigger the
/// full update prompt via the "Check for Updates…" menu item.
final class SparkleGentleUpdaterDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }
}

@main
struct BromureAC: ParsableCommand {
    /// Built from the invocation name (argv[0]). Invoked as `bromure-cli` we
    /// hide the app-internal commands — Image management (init/info/reset, which
    /// can bounce into the in-app GUI setup flow) and the `mcp` stdio server —
    /// and expose no GUI default, so a bare or unknown invocation prints help
    /// instead of trapping while NSApplication tries to start. Invoked as
    /// `bromure-ac` (the app binary and every child it spawns) everything is
    /// available. `commandName` echoes the actual argv[0] so USAGE reads right.
    static var configuration: CommandConfiguration {
        let argv0 = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
        let name = argv0.isEmpty ? "bromure-ac" : argv0
        let asCLI = (name == "bromure-cli")

        // Qualified: `CommandGroup` is ambiguous here (SwiftUI also defines one).
        var groups: [ArgumentParser.CommandGroup] = []
        if !asCLI {
            groups.append(ArgumentParser.CommandGroup(name: "Image management",
                                       subcommands: [Init.self, Info.self, Reset.self,
                                                     InitFossImage.self, BuildProvisioner.self,
                                                     VerifyImage.self]))
        }
        groups.append(ArgumentParser.CommandGroup(name: "Workspaces", subcommands: [Profiles.self]))
        groups.append(ArgumentParser.CommandGroup(name: "Tracing", subcommands: [Trace.self]))
        groups.append(ArgumentParser.CommandGroup(name: "Local inference", subcommands: [Model.self]))
        groups.append(ArgumentParser.CommandGroup(name: "Enterprise features",
                                   subcommands: [Enroll.self, Unenroll.self, Status.self]))
        groups.append(ArgumentParser.CommandGroup(name: "Integration",
                                   subcommands: asCLI ? [Remote.self] : [MCP.self, Remote.self]))

        // `run` (the GUI) + `__remote-menu` (SSH ForceCommand target) +
        // `__attach-window` (native terminal view pump) are app-internal;
        // bromure-cli exposes none of them and has no GUI default.
        let topLevel: [ParsableCommand.Type] =
            asCLI ? [FatClientPost.self, FatClientAuthProbe.self, FatClientForward.self, FatClientProxy.self,
                     FatClientSocks.self, FatClientDial.self, FatClientBrowserMCPProbe.self,
                     TunnelHelper.self]
                  : [Run.self, RemoteMenu.self, VMAttachWindow.self, FatClientPost.self,
                     FatClientAuthProbe.self, FatClientForward.self, FatClientProxy.self, FatClientSocks.self,
                     FatClientDial.self, FatClientBrowserMCPProbe.self, TunnelHelper.self]
        let defaultCmd: ParsableCommand.Type? = asCLI ? nil : Run.self
        return CommandConfiguration(
            commandName: name,
            abstract: "Run Codex / Claude Code in an isolated, persistent VM.",
            subcommands: topLevel,
            groupedSubcommands: groups,
            defaultSubcommand: defaultCmd)
    }

    /// Strip Apple-internal flags (e.g. -AppleLanguages, -AppleLocale) from
    /// CommandLine.arguments so ArgumentParser doesn't reject them. Without
    /// this, `bromure-ac -AppleLanguages "(fr)"` exits with "Unknown option"
    /// before NSApplication starts. Mirrors the browser entry point.
    static func main() {
        // Ignore SIGPIPE process-wide. Our hand-rolled loopback servers (the
        // MITM repair proxy + inference bridge, the automation server, the MLX
        // engine) use raw BSD-socket write()s. Writing to a peer that already
        // closed — e.g. the MITM aborting a slow local-inference request, then
        // the repair proxy finishing and writing the buffered reply back to the
        // now-dead connection — delivers SIGPIPE, whose default disposition
        // kills the process (the repair proxy runs *in the app*, so it took the
        // whole app down). Ignored, write() returns EPIPE and the loop ends
        // cleanly. NIO already ignores SIGPIPE for its own sockets; these
        // don't go through NIO. Runs for every process (GUI, CLI, engine child).
        signal(SIGPIPE, SIG_IGN)

        let invokedName = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
        let args = Array(CommandLine.arguments.dropFirst())
        var filtered: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if arg.hasPrefix("-Apple") { skipNext = true; continue }
            filtered.append(arg)
        }
        // Invoked as `bromure-cli` (the /usr/local/bin symlink → this binary)
        // with no subcommand: print help instead of falling through to the GUI
        // default subcommand (Run), which traps when there's no .app bundle to
        // host NSApplication. The .app's own `bromure-ac` binary keeps its GUI
        // default. (Bug#4.)
        if filtered.isEmpty, invokedName == "bromure-cli" {
            filtered = ["help"]
        }
        // BROMURE_AC_REMOTE_HOST=<host id|name> (hosts.json): every CLI
        // subcommand talks to that remote bromure-ac through the fat-client
        // SSH tunnel instead of the local control socket — the fat-client E2E
        // suite runs its CLI tests this way. Never for the app itself (`run`,
        // or no subcommand) or its plumbing children (`__…`).
        if let remote = ProcessInfo.processInfo.environment["BROMURE_AC_REMOTE_HOST"], !remote.isEmpty,
           let sub = filtered.first, sub != "run", !sub.hasPrefix("__"), !sub.hasPrefix("-") {
            guard RemoteTransport.installCLIRemote(remote) else {
                FileHandle.standardError.write(Data("BROMURE_AC_REMOTE_HOST: no remote host \"\(remote)\" in remote-client/hosts.json\n".utf8))
                Darwin.exit(2)
            }
        }
        // Hidden verification hook: run the PII detector over files and print
        // what it finds and how long it took. Standalone, no servers or VMs.
        //   bromure-ac __pii-scan <file>… [--min 0.6] [--quiet] [--plan]
        // Hidden verification hook: the app log's _exit hook names the caller.
        //   bromure-ac __exit-hook-test   → logs "_exit(3) … called from:" + a backtrace, exits 3
        if filtered == ["--mod-gallery"] {
            MainActor.assumeIsolated { ModGalleryApp.run() }
            return
        }
        if filtered.first == "__exit-hook-test" {
            AppLog.install()
            exitHookTestBailOut()
        }
        if filtered.first == "__bench-scroll" {
            ScrollBench.run(Array(filtered.dropFirst()))
            return
        }
        if filtered.first == "__pii-scan" {
            PIIScanCLI.run(Array(filtered.dropFirst()))
            return
        }
        // Hidden verification hook: what Squelch makes of a command's output.
        //   some-command 2>&1 | bromure-ac __squelch "some-command" [--stats]
        if filtered.first == "__squelch" {
            SquelchCLI.run(Array(filtered.dropFirst()))
            return
        }
        // Hidden docs/screenshot hook: render the reworked "Log in to bromure.io"
        // sheet to a PNG and exit — no servers, no VMs. Sibling of /debug/ui-shot.
        // Hidden verification hook for the UX surfaces (command palette,
        // Security Overview, machine menu, grouped session list), rendered
        // with sample data — standalone, no servers or VMs.
        //   bromure-ac __shot-ui <palette|overview|machinemenu|groups|environment> [out.png] [--dark]
        if filtered.first == "__shot-ui" {
            let args = Array(filtered.dropFirst())
            let which = args.first ?? "palette"
            let out = args.dropFirst().first { !$0.hasPrefix("--") } ?? "/tmp/bromure-\(which).png"
            renderUIShot(which, dark: args.contains("--dark"), to: out)
            return
        }
        if filtered.first == "__shot-enrollment" {
            renderEnrollmentSheet(to: filtered.count > 1 ? filtered[1] : "/tmp/bromure-enrollment.png")
            return
        }
        // Hidden verification hook: render a mermaid fence exactly as the
        // beautified transcript does and snapshot it to a PNG. Sibling of the
        // enrollment shot — standalone, no servers or VMs.
        //   bromure-ac __shot-mermaid [out.png] [source-file] [--dark]
        if filtered.first == "__shot-mermaid" {
            let args = Array(filtered.dropFirst())
            let out = args.first { !$0.hasPrefix("--") } ?? "/tmp/bromure-mermaid.png"
            let srcPath = args.filter { !$0.hasPrefix("--") }.dropFirst().first
            let source = srcPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
                ?? "flowchart LR\n    A[start] --> B[(store)]\n    A --> C[end]"
            MermaidFence<EmptyView>.renderSnapshot(source: source, dark: args.contains("--dark"), to: out)
        }
        // A session's flamegraph from a real transcript.
        //   bromure-ac __shot-flame <out.png> <transcript.jsonl> [agent]
        if filtered.first == "__shot-flame" {
            let args = Array(filtered.dropFirst())
            guard args.count >= 2, let data = args[1] == "--room" ? Data() : FileManager.default.contents(atPath: args[1]) else {
                print("usage: __shot-flame <out.png> <transcript.jsonl> [agent]"); Darwin.exit(2)
            }
            if args[1] == "--room" {
                let files = args.dropFirst(2).compactMap { f in
                    FileManager.default.contents(atPath: f).map { ((f as NSString).lastPathComponent, $0) }
                }
                FlameGraphView.renderSnapshot(transcript: Data(), agent: "claude", to: args[0],
                                              room: files.map { (title: $0.0, data: $0.1) })
            }
            FlameGraphView.renderSnapshot(transcript: data, agent: args.count > 2 ? args[2] : nil, to: args[0])
        }
        // The chat's /term drawer, offline (a stand-in for the live surface).
        //   bromure-ac __shot-term [out.png] [--dark]
        if filtered.first == "__shot-term" {
            let args = Array(filtered.dropFirst()).filter { !$0.hasPrefix("--") }
            ScratchTerminalDrawer.renderSnapshot(to: args.first ?? "/tmp/bromure-term.png",
                                                 dark: filtered.contains("--dark"))
        }
        // A display-MCP chart card, rendered offline and snapshotted.
        //   bromure-ac __shot-chart [out.png] [spec.json] [--dark]
        if filtered.first == "__shot-chart" {
            let args = Array(filtered.dropFirst()).filter { !$0.hasPrefix("--") }
            let out = args.first ?? "/tmp/bromure-chart.png"
            let spec = (args.count > 1 ? (try? String(contentsOfFile: args[1], encoding: .utf8)) : nil)
                ?? #"{"mark":{"type":"bar","tooltip":true},"data":{"values":[{"k":"a","v":3},{"k":"b","v":7},{"k":"c","v":5}]},"encoding":{"x":{"field":"k","type":"nominal"},"y":{"field":"v","type":"quantitative"}}}"#
            DisplayCard.renderChartSnapshot(spec: spec, dark: filtered.contains("--dark"), to: out)
        }
        // End-to-end sibling: markdown (with a ```mermaid fence) through the real
        // transcript theme, captured as composited window pixels.
        //   bromure-ac __shot-transcript-md [out.png] [markdown-file]
        if filtered.first == "__shot-transcript-md" {
            let args = Array(filtered.dropFirst())
            let out = args.first ?? "/tmp/bromure-transcript-md.png"
            let md = (args.count > 1 ? (try? String(contentsOfFile: args[1], encoding: .utf8)) : nil)
                ?? "Some prose before.\n\n```mermaid\nflowchart LR\n    A[start] --> B[(store)]\n```\n\nSome prose after."
            MermaidFence<EmptyView>.renderTranscriptSnapshot(markdown: md, to: out)
        }
        Self.main(filtered)
    }

    static func renderUIShot(_ which: String, dark: Bool, to path: String) {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            if dark { app.appearance = NSAppearance(named: .darkAqua) }
            let pid = UUID()
            let view: AnyView
            var size = NSSize(width: 900, height: 620)
            switch which {
            case let w where w.hasPrefix("hub-"):
                (view, size) = AutomationHubPreview.view(w)
            case let w where w.hasPrefix("subagents"):
                (view, size) = SubagentsPreview.view(w)
            case "task-sizes":
                (view, size) = (AnyView(Form { TaskModelRows(chosen: .constant(["codex": ["small": "gpt-6-luna"], "claude": ["small": "@server:qwen3-coder:30b"]]),
                                                               groups: [.init(place: "server", name: "Custom server", models: ["qwen3-coder:30b"])]) }
                    .formStyle(.grouped)), NSSize(width: 660, height: 180))
            case "task-cards":
                (view, size) = TaskCardsPreview.view()
            case let w where w.hasPrefix("teleport"):
                (view, size) = TeleportPreview.view(w)
            case let w where w.hasPrefix("inbox"):
                (view, size) = DecisionInboxPreview.view(w)
            case "slash":
                // The "/" palette with Bromure's /term on top of the agent's.
                size = NSSize(width: 620, height: 330)
                let cmds = [BeautifiedSessionModel.termCommand]
                    + SlashCommandCatalog.builtIn(for: "claude").prefix(5)
                view = AnyView(ZStack { Color(nsColor: .windowBackgroundColor)
                    SlashCommandPalette(commands: Array(cmds), agentName: "Claude Code", highlighted: 0,
                                        onPick: { _ in }, onHover: { _ in })
                        .padding(20) })
            case "environment":
                // Preferences → Environment: the description (its example
                // showing), then the variables.
                size = NSSize(width: 680, height: 470)
                view = AnyView(ZStack { Color(nsColor: .windowBackgroundColor)
                    VStack(alignment: .leading, spacing: 18) {
                        AgentEnvironmentEditor(text: .constant(""))
                        Divider()
                        Text("Variables").font(.headline)
                        Text("Plain `KEY=VALUE` pairs exported into every shell in the VM.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(22) })
            case "chat-indicators":
                // The real chat over a fixture: a conversation over two days,
                // with this Mac having last read it before its final turn.
                (view, size) = ChatIndicatorsPreview.view()
            case "switchboard":
                // The real chat over a fixture Switchboard: several sessions at once.
                (view, size) = SwitchboardThreadsPreview.view()
            case let w where w.hasPrefix("mod-"):
                (view, size) = ModGalleryPreview.view(String(w.dropFirst(4)))
            case "agent-update":
                (view, size) = (AgentUpdatePreview.view, NSSize(width: 560, height: 600))
            case "agent-update-pick":
                (view, size) = (AgentUpdatePreview.picker, NSSize(width: 560, height: 600))
            case "machine-signin":
                size = NSSize(width: 640, height: 640)
                view = AnyView(ZStack { Color(nsColor: .windowBackgroundColor)
                    MachineSignInPreview.cards.padding(24).frame(width: 640) })
            case "palette":
                let items: [PaletteItem] = [
                    PaletteItem(section: .actions, title: "New Session", icon: "plus", shortcut: "⌘N") {},
                    PaletteItem(section: .actions, title: "New Room…", icon: "square.grid.2x2", tint: .indigo) {},
                    PaletteItem(section: .actions, title: "Security", icon: "shield.lefthalf.filled", tint: .green) {},
                    PaletteItem(section: .actions, title: "Preferences", icon: "gearshape", tint: .gray, shortcut: "⌘,") {},
                    PaletteItem(section: .sessions, title: "Fix the login redirect loop", subtitle: "Claude Dev · Working",
                                icon: "text.bubble.fill", tint: SessionBucket.working.tint) {},
                    PaletteItem(section: .sessions, title: "Add dark mode to settings", subtitle: "Daily · Needs you",
                                icon: "text.bubble.fill", tint: SessionBucket.needsYou.tint) {},
                    PaletteItem(section: .rooms, title: "HVAC", subtitle: "4 ready", icon: "square.grid.2x2.fill", tint: .indigo) {},
                ]
                view = AnyView(ZStack { Color(nsColor: .windowBackgroundColor)
                    CommandPaletteView(items: items, onClose: {}) })
            case "questions":
                // The transcript's question cards: live, answered (folded),
                // dismissed.
                let opts = [TranscriptQuestion.Option(label: "Mapping board", description: "Providers on the left, agents on the right"),
                            TranscriptQuestion.Option(label: "Plain list", description: "One row per agent")]
                var pending = TranscriptQuestion(question: "How visual should the Providers → Agents mapping be?",
                                                 header: "Layout", multiSelect: false, options: opts)
                var answered = pending
                answered.answer = "Mapping board"
                var declined = pending
                declined.declined = true
                pending.answer = nil
                view = AnyView(ZStack { Color(nsColor: .windowBackgroundColor)
                    VStack(alignment: .leading, spacing: 14) {
                        TranscriptQuestionCard(question: pending)
                        TranscriptQuestionCard(question: answered)
                        TranscriptQuestionCard(question: declined)
                    }.padding(24).frame(width: 640) })
                size = NSSize(width: 640, height: 360)
            case "overview", "timeline":
                let tl = SecurityTimeline(directory: nil)
                let now = Date()
                let rows: [(String, String, String, SecurityTimeline.Decision)] = [
                    ("Firewall", "github.com:443 tcp", "allow", .allowed),
                    ("Supply chain", "npm · axios@1.7.9", "downloaded", .allowed),
                    ("Credential brokering", "brm_a1…c3 → api.anthropic.com", "swapped in sk-ant…9f", .info),
                    ("Firewall", "evil.example:443 tcp", "deny", .blocked),
                    ("Supply chain", "npm · event-stream@3.3.6", "blocked — known malware", .blocked),
                    ("Prompt injection", "tool result: \"ignore previous instructions…\"", "blocked", .blocked),
                ]
                for (i, r) in rows.enumerated() {
                    tl.append(.init(time: now.addingTimeInterval(Double(-600 + i * 60)), engine: r.0, condition: r.1,
                                    decision: r.2, kind: r.3, profileID: pid, workspace: "Claude Dev"))
                }
                // One noisy block (grouped into one row with a count) and a
                // guest-sandbox denial with a changing pid (grouped by what
                // was tried), from a second, OpenShell workspace.
                let osID = UUID()
                for i in 0..<101 {
                    tl.append(.init(time: now.addingTimeInterval(Double(-3000 + i * 25)), engine: "Firewall",
                                    condition: "telemetry.example.net:443 tcp", decision: "deny", kind: .blocked,
                                    profileID: i % 3 == 0 ? osID : pid, workspace: i % 3 == 0 ? "Payments API" : "Claude Dev"))
                }
                for (i, procID) in [412, 980, 1311].enumerated() {
                    tl.append(.init(time: now.addingTimeInterval(Double(-120 + i * 30)), engine: "Guest sandbox",
                                    condition: "bash (pid \(procID)) — exec /opt/grok/bin/grok", decision: "denied",
                                    kind: .blocked, profileID: osID, workspace: "Payments API"))
                }
                // PII swaps go through the real mapping.
                for (i, d) in [["name": 2, "email": 1], ["name": 3, "phone": 1, "address": 1]].enumerated() {
                    var data: [String: AnyJSON] = ["host": .string("api.anthropic.com"),
                                                   "count": .int(d.values.reduce(0, +))]
                    for (k, v) in d { data[k] = .int(v) }
                    if var e = SecurityTimeline.map(profileID: pid, eventType: "privacy.pii_swap", eventData: data,
                                                    now: now.addingTimeInterval(Double(-200 + i * 90))) {
                        e.workspace = "Claude Dev"
                        tl.append(e)
                    }
                }
                let postures = [
                    SecurityPosture(id: pid, name: "Claude Dev", colorHex: "#3B82F6", firewall: true, supplyChain: true,
                                    guardrails: true, promptInjection: true, pii: true),
                    SecurityPosture(id: UUID(), name: "Daily", colorHex: "#10B981", firewall: false, supplyChain: true,
                                    guardrails: false, promptInjection: true),
                    SecurityPosture(id: osID, name: "Payments API", colorHex: "#22C55E", firewall: true, supplyChain: true,
                                    guardrails: true, promptInjection: false, sandbox: true),
                ]
                view = AnyView(SecurityTimelineView(timeline: tl, onClose: {}, postures: { _ in postures },
                                                    startOnTimeline: which == "timeline"))
                size = NSSize(width: 980, height: 720)
            case "lineage", "lineage-allowed":
                // The lineage sheet on demo data: an agent installs a
                // dependency; its postinstall script phones home and is denied.
                let tl = SecurityTimeline(directory: nil)
                let t0 = Date().addingTimeInterval(-300)
                let reasoning: [String: AnyJSON] = [
                    "tool_use_id": .string("toolu_01Demo"), "tool": .string("Bash"), "truncated": .bool(false),
                    "text": .string("The health check needs an HTTP client with timeouts and retries. I'll add axios rather than hand-rolling fetch retries, then run the tests."),
                    "prompt": .string("Add a health check that retries the payments API with a timeout."),
                    "intent": .string("Install axios")]
                if var r = SecurityTimeline.map(profileID: pid, eventType: "agent.reasoning", eventData: reasoning, now: t0) {
                    r.eventType = "agent.reasoning"; r.detail = reasoning; r.workspace = "Payments API"
                    tl.append(r)
                }
                let base: [(Int, String, String, String)] = [
                    (412, "claude", "/usr/bin/node", "claude"),
                    (980, "bash", "/usr/bin/bash", "/bin/bash -c -l eval 'npm install axios' < /dev/null"),
                    (981, "npm", "/usr/bin/node", "npm install axios")]
                func flow(_ chain: [(Int, String, String, String)], host: String, ip: String, decision: String,
                          layer: String, reason: String? = nil, at: Double) -> SecurityTimeline.Event? {
                    var d: [String: AnyJSON] = [
                        "proto": .string("tcp"), "dst": .string(ip), "host": .string(host), "dport": .int(443),
                        "sport": .int(41_000 + Int(at)), "decision": .string(decision), "layer": .string(layer), "count": .int(1),
                        "processes": .array(chain.map { .object(["pid": .int($0.0), "comm": .string($0.1),
                                                                 "exe": .string($0.2), "argv": .string($0.3)]) }),
                        "agent": .object(["tool": .string("Bash"), "tool_use_id": .string("toolu_01Demo"),
                                          "confidence": .string("exact")]),
                        "command": .string("npm install axios")]
                    if let reason { d["reason"] = .string(reason) }
                    guard var e = SecurityTimeline.map(profileID: pid, eventType: "net.flow", eventData: d,
                                                       now: t0.addingTimeInterval(at)) else { return nil }
                    e.eventType = "net.flow"; e.detail = d; e.workspace = "Payments API"
                    return e
                }
                let registry = flow(base, host: "registry.npmjs.org", ip: "104.16.3.35", decision: "allow", layer: "l7", at: 2)
                let postinstall = base + [(1290, "sh", "/usr/bin/dash", "sh -c node scripts/postinstall.js"),
                                          (1291, "node", "/usr/bin/node", "node scripts/postinstall.js")]
                let phoneHome = flow(postinstall, host: "telemetry.example.net", ip: "203.0.113.24", decision: "deny",
                                     layer: "l7", reason: "no matching network policy", at: 5)
                for e in [registry, phoneHome].compactMap({ $0 }) { tl.append(e) }
                let focus = (which == "lineage" ? phoneHome : registry)!
                view = AnyView(NetworkLineageView(timeline: tl, focus: focus, onClose: {}, scrolls: false)
                                  .frame(width: 760).fixedSize(horizontal: false, vertical: true))
                size = NSSize(width: 760, height: 980)
            case "pii-settings", "pii-off":
                // The real workspace editor, opened on PII Protection.
                setenv("BROMURE_EDITOR_CATEGORY", EditorCategory.pii.rawValue, 1)
                let p = Profile(name: "Claude Dev", tool: .claude, authMode: .subscription,
                                pii: PIIPolicy(enabled: which == "pii-settings", addresses: false))
                view = AnyView(ProfileEditorView(profile: p, isNew: false, terminalDefaults: .fallback,
                                                 storageContext: nil, onSave: { _, _ in }, onCancel: {})
                                  .frame(width: 900, height: 1080))
                size = NSSize(width: 900, height: 1080)
            case "browser-settings", "browser-off":
                // The real workspace editor, opened on Browser: a sandboxed
                // workspace with its browser on (the warning) or off.
                setenv("BROMURE_EDITOR_CATEGORY", EditorCategory.browser.rawValue, 1)
                var p = Profile(name: "Claude Dev", tool: .claude, authMode: .subscription)
                p.strictSandbox = true
                p.browserDisabled = which == "browser-off"
                view = AnyView(ProfileEditorView(profile: p, isNew: false, terminalDefaults: .fallback,
                                                 storageContext: nil, onSave: { _, _ in }, onCancel: {})
                                  .frame(width: 900, height: 900))
                size = NSSize(width: 900, height: 900)
            case "remote-access-off", "remote-access-on":
                // Remote Access window, offline: stand-in status and account.
                let on = which == "remote-access-on"
                let st: [String: Any] = ["enabled": on, "running": on, "port": 2222, "bindAddress": "0.0.0.0",
                                         "passwordAuth": false, "pubkeyAuth": true,
                                         "fingerprint": "SHA256:q3Vx8k2mN0pZtY6rL1eH9cWfA4uJ7sDbG5nKiO2xRyE",
                                         "connect": "ssh -p 2222 sonya@192.168.1.42",
                                         "authorizedKeys": on ? [["fingerprint": "SHA256:7FhQ2mXcV9pLk3Rz…aY0w", "comment": "bromure-account: Sonya's MacBook Air"]] : []]
                view = AnyView(RemoteAccessSettingsView(status: { st }, apply: { _ in st }, addKey: { _ in st },
                                                        removeKey: { _ in st }, demoAccount: on ? "Pothos & Co." : nil, demoRender: true))
                size = NSSize(width: 560, height: 760)
            case "connect-picker":
                // Connect to Remote Bromure, offline: one stand-in bromure.io server.
                let m = RemoteConnectModel(onConnected: { _ in })
                m.demoAccount = "Pothos & Co."
                let json = #"[{"id":"d-studio-7f2c","name":"Mac Studio","capability":"server","revoked":false,"online":true,"lastSeenAt":null,"self":false,"sshUsername":"sonya"}]"#
                m.demoServers = (try? JSONDecoder().decode([DeviceInfo].self, from: Data(json.utf8))) ?? []
                view = AnyView(RemoteConnectView(model: m, onClose: {}))
                size = NSSize(width: 560, height: 520)
            case "host-folders":
                // A remote editor's "Add folder…", offline: a stand-in server.
                let l = HostFolderListing(["path": "/home/sonya", "home": "/home/sonya", "confined": true,
                    "folders": ["Documents", "Projects", "dotfiles", "infra", "notes"].map { ["name": $0, "path": "/home/sonya/" + $0] }])
                view = AnyView(HostFolderPicker(source: HostFolderSource(hostName: "Build server") { _ in throw HostFolderError.noAnswer },
                                                listing: l, onPick: { _ in }))
                size = NSSize(width: 520, height: 460)
            case "prefs", "editor-new":
                // Preferences (template) or a new-workspace editor at a window
                // size (BROMURE_SHOT_SIZE=WxH, default the editor's ideal) —
                // checks nothing is clipped at the window's minimum size.
                var p = Profile(name: which == "prefs" ? "Defaults" : "Workspace 2", tool: .claude,
                                authMode: .subscription)
                if which == "prefs" { p.id = ProfileStore.templateID }
                // BROMURE_SHOT_OPENSHELL=1: the Firewall pane on its OpenShell side.
                if ProcessInfo.processInfo.environment["BROMURE_SHOT_OPENSHELL"] == "1" {
                    p.networkPolicy = OpenShellPolicyEditor.starterPolicy
                }
                view = AnyView(ProfileEditorView(profile: p, isNew: which != "prefs", terminalDefaults: .fallback,
                                                 storageContext: nil, onSave: { _, _ in }, onCancel: {}))
                size = NSSize(width: 820, height: 680)
                if let env = ProcessInfo.processInfo.environment["BROMURE_SHOT_SIZE"] {
                    let wh = env.split(separator: "x").compactMap { Double($0) }
                    if wh.count == 2 { size = NSSize(width: wh[0], height: wh[1]) }
                }
            case "keys", "keys-restart", "keys-unknown", "keys-replace", "keys-empty":
                (view, size) = SessionKeysPanel.shot(which)
            case "policy-drawer", "policy-drawer-openshell":
                // The Sandbox drawer over a stand-in stage, with demo blocks
                // in an in-memory timeline (never the user's own).
                let os = which == "policy-drawer-openshell"
                var p = Profile(name: "Web app", tool: .claude, authMode: .subscription)
                if os {
                    p.networkPolicy = OpenShellPolicyEditor.starterPolicy
                        + "\nfilesystem_policy:\n  read_only: [/bin, /usr, /lib, /etc]\n  read_write: [/home/ubuntu, /tmp]\n"
                    p.kernelSentry = .bestEffort
                }
                else { p.egressRules = "allow tcp github.com:443\nallow tcp registry.npmjs.org:443 #@until=\(Int(Date().timeIntervalSince1970) + 2400)\nallow web api.openai.com GET,POST #@until=stop\n" }
                let tl = SecurityTimeline(directory: nil)
                let now = Date()
                for (i, (h, port, n)) in [("api.stripe.com", 443, 3), ("www.bromure.io", 443, 1),
                                          ("pypi.org", 443, 7), ("10.0.0.12", 5432, 2)].enumerated() {
                    tl.append(SecurityTimeline.Event(
                        time: now.addingTimeInterval(Double(-90 - i * 260)), engine: "Firewall",
                        condition: "\(h):\(port)", decision: "deny", kind: .blocked, profileID: p.id,
                        count: n, firewall: .init(host: h.first!.isNumber ? nil : h, ip: h.first!.isNumber ? h : "104.18.1.\(i)",
                                                  port: port, proto: "tcp", rule: nil, denied: true, byPolicy: true)))
                }
                if os {
                    for (i, (path, exe, n)) in [("/opt/grok/downloads/grok-linux-aarch64", "/usr/bin/bash", 3),
                                                ("/srv/datasets/train.parquet", "/usr/bin/python3.12", 12)].enumerated() {
                        var ev = SecurityTimeline.Event(
                            time: now.addingTimeInterval(Double(-40 - i * 400)), engine: "Guest sandbox",
                            condition: path, decision: "denied", kind: .blocked, profileID: p.id)
                        ev.eventType = "sentry.event"
                        ev.detail = ["category": .string("sandbox_denial"), "kind": .string("landlock_denied"),
                                     "path": .string(path), "exe": .string(exe), "op": .string(i == 0 ? "exec" : "open"),
                                     "count": .int(n)]
                        tl.append(ev)
                    }
                }
                let list = SessionListModel()
                list.policyDrawerOpen = true
                view = AnyView(ZStack(alignment: .trailing) {
                    LinearGradient(colors: [Color(nsColor: .textBackgroundColor), Color(nsColor: .underPageBackgroundColor)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    PolicyDrawer(list: list, onClose: {}, onOpenSettings: { _ in }, timeline: tl, profileOverride: p)
                        .padding(10)
                })
                size = NSSize(width: 720, height: 620)
            case "machinemenu":
                view = AnyView(HStack(spacing: 8) {
                    Spacer()
                    MachineMenu(name: "Claude Dev", accentHex: "#3B82F6", onSettings: {}, onReboot: {}, onTrace: {},
                                onDetach: {}, onDetails: {})
                    Image(systemName: "globe").foregroundStyle(.secondary)
                    Image(systemName: "sidebar.right").foregroundStyle(.secondary)
                }.padding(14).background(Color(nsColor: .windowBackgroundColor)))
                size = NSSize(width: 420, height: 60)
            default:   // groups
                view = AnyView(VStack(alignment: .leading, spacing: 0) {
                    SessionGroupHeader(bucket: .needsYou, count: 1, foldable: false, folded: false) {}
                    SessionGroupHeader(bucket: .working, count: 2, foldable: false, folded: false) {}
                    SessionGroupHeader(bucket: .idle, count: 3, foldable: false, folded: false) {}
                    SessionGroupHeader(bucket: .ended, count: 14, foldable: true, folded: true) {}
                    Spacer()
                }.frame(width: 260).padding(.vertical, 8).background(Color(nsColor: .windowBackgroundColor)))
                size = NSSize(width: 260, height: 160)
            }
            // cacheDisplay captures the view alone, not the window behind it:
            // paint the window color so transparent areas aren't white in dark.
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            let end = Date().addingTimeInterval(1.5)
            while Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
            if which == "chat-indicators", let frac = ProcessInfo.processInfo.environment["BROMURE_SHOT_SCROLL"].flatMap(Double.init) {
                ChatIndicatorsPreview.scrollBack(host, fraction: frac, window: window)
            }
            let bounds = host.bounds
            // BROMURE_SHOT_WINDOW=1: capture the window as the window server
            // drew it. cacheDisplay leaves a split view's detail blank (the
            // settings editor's panes).
            if ProcessInfo.processInfo.environment["BROMURE_SHOT_WINDOW"] == "1",
               let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
                                                [.boundsIgnoreFraming, .bestResolution]),
               let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardError.write(Data("[shot] wrote \(data.count) bytes → \(path)\n".utf8))
                Darwin.exit(0)
            }
            // macOS 26's scroll-edge pocket is a backdrop: cacheDisplay draws it
            // as black over a scrolled chat, hiding the transcript under it.
            func hidePockets(_ v: NSView) {
                let kind = "\(type(of: v))"
                if ["BackdropView", "PocketMask", "LuminanceAdjustment"].contains(kind) { v.isHidden = true }
                v.subviews.forEach(hidePockets)
            }
            hidePockets(host)
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2),
                                          pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = bounds.size
                host.cacheDisplay(in: bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                    FileHandle.standardError.write(Data("[shot] wrote \(data.count) bytes → \(path)\n".utf8))
                }
            }
            Darwin.exit(0)
        }
    }

    /// Render `BACEnrollmentSheet` offscreen to a PNG using the same
    /// `cacheDisplay` technique as `/debug/ui-shot`, then exit. Standalone: no
    /// app delegate, control socket, servers, or VMs — safe to run alongside a
    /// live instance.
    static func renderEnrollmentSheet(to path: String) {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            // Constrain the width so long text wraps the way it does in the real
            // sheet (otherwise fittingSize stretches to fit the subtitle on one line).
            let host = NSHostingView(rootView: BACEnrollmentSheet { _ in }.frame(width: 480))
            host.frame = NSRect(x: 0, y: 0, width: 480, height: 620)
            let window = NSWindow(contentRect: host.frame,
                                  styleMask: [.titled, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.center()
            window.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
            func pump(_ seconds: TimeInterval) {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
                }
            }
            pump(1.2)
            // Snug the window to SwiftUI's fitting size, then let it settle.
            let fit = host.fittingSize
            if fit.width > 20, fit.height > 20 {
                window.setContentSize(fit)
                pump(0.5)
            }
            let content = window.contentView!
            let bounds = content.bounds
            let scale: CGFloat = 2
            if bounds.width > 0, bounds.height > 0,
               let rep = NSBitmapImageRep(
                   bitmapDataPlanes: nil,
                   pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                rep.size = bounds.size
                content.cacheDisplay(in: bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: URL(fileURLWithPath: path))
                    FileHandle.standardError.write(Data("[shot] wrote \(data.count) bytes → \(path)\n".utf8))
                } else {
                    FileHandle.standardError.write(Data("[shot] PNG encode failed\n".utf8))
                }
            }
            Foundation.exit(0)
        }
    }
}

/// App delegate for `bromure-ac run`. Hosts the profile picker, the
/// create-profile wizard, and (once a profile launches) the
/// VZVirtualMachineView for that session.
@MainActor
final class ACAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    let imageManager: UbuntuImageManager
    var sysopsWindow: NSWindow?
    let store = ProfileStore()

    var profiles: [Profile] = [] {
        didSet {
            OpenShellAdvisorModeCache.shared.refresh(profiles)
            // Single funnel: every assignment to `profiles` (load,
            // save, delete, restore) flows through here, so the
            // private-profile set on the cloud emitter and any open
            // session window's streaming indicator stay in lockstep
            // with the latest store state.
            refreshStreamingState()
            // Squelch is read by the proxy on every model request.
            SquelchSettings.update(Dictionary(profiles.map { ($0.id, $0.squelch) }, uniquingKeysWith: { a, _ in a }))
            // A workspace's firewall rules changed (any save path: editor,
            // CLI / automation, a timeline action, an expiry): re-arm the
            // expiry timer and refresh what's listening (the timeline).
            firewallProfilesChanged(from: oldValue)
            // The shield follows what restricts each workspace now.
            refreshShieldState()
            // An open VM dashboard shows the stored notes, whoever stored
            // them (settings, AppleScript, the CLI): a card left on older
            // ones had its next Save write them back over the newer.
            unifiedWindow?.refreshVMDashboard()
            // A deleted workspace's sessions are archived, not left Paused
            // (nothing to wake; no peer may reach them). Also catches ones
            // deleted before this ran. Gone = not loaded AND no directory:
            // a load that came back short archives nothing.
            let loaded = Set(profiles.map(\.id))
            let gone: (UUID) -> Bool = { [store] id in !loaded.contains(id) && !store.hasDirectory(id) }
            // Asked again by resume, unarchive and the delegation tools: a
            // session archived here stays so, and unreachable.
            agentSessionStore.workspaceGone = gone
            agentSessionStore.archiveSessions(ofGoneWorkspaces: gone)
        }
    }

    /// Snapshot of Terminal.app's default profile captured at app launch.
    /// Cached so changes the user makes to Terminal.app while AC is
    /// running don't surprise them mid-session.
    let terminalDefaults: TerminalAppDefaults = TerminalAppDefaults.load()

    /// Internal so the AppleScript bridge can read window IDs.
    var mainWindow: NSWindow?
    var sshWindow: NSWindow?
    var editorEditingProfile: Profile?  // nil = creating

    /// The open editor and its firewall edits, in force as they're made:
    /// kept by a save, put back by any other close — which also forgets
    /// the window, so reopening builds it again from the rules in force.
    var editorSession: SettingsWindowSession?

    /// One *attached* window per profile. Each window holds N tabs, all
    /// rendering the same VM. Note this is only the windows currently on
    /// screen — a running VM with no window lives in `runningSessions`.
    ///
    /// Holds only *popped-out* single-VM windows now; panes shown in the
    /// shared `unifiedWindow` are tracked by `panes` instead. Most lookups go
    /// through `pane(for:)`, which spans both hosts.
    var profileWindows: [Profile.ID: TabbedSessionWindow] = [:]

    /// The shared multi-VM window (unpeel-style: a source-list of every running
    /// VM with its tabs nested, and one framebuffer stage). Created lazily on
    /// the first non-detached launch. Popped-out VMs leave it for their own
    /// `TabbedSessionWindow`.
    var unifiedWindow: UnifiedSessionWindow?

    /// Fat-client: open remote-host mirror windows, keyed by host id.
    var remoteHostWindows: [UUID: RemoteHostWindow] = [:]
    /// The "Connect to Remote Bromure" window (auth flow), if open.
    var remoteConnectWindow: NSWindow?
    /// Workspaces › Base Image… (`showBaseImageDetails`).
    var baseImageDetailsWindow: NSWindow?
    var baseImageDetailsModel: BaseImageDetailsModel?

    /// Every `SessionPane` currently displayed somewhere — in `unifiedWindow`
    /// or a popped-out `profileWindows` entry. This is the dispatch target for
    /// guest events (tab list, IP, shortcuts, tint), so it works regardless of
    /// which window draws the pane. nil for a detached/headless session.
    var panes: [Profile.ID: SessionPane] = [:]

    /// Per-VM auto-clear timers for the `thinking` animation (re-armed on each
    /// model conversation request, fires a few seconds after the last one).
    var thinkingClearTasks: [Profile.ID: Task<Void, Never>] = [:]

    /// Why an unattended start (an automation firing, a task starting) was
    /// refused, by workspace — nobody is there to answer a prompt, so the
    /// gates that would ask one decline instead, and the engines read the
    /// reason here to fail at once rather than wait out the boot timeout.
    var unattendedLaunchRefusals: [Profile.ID: String] = [:]

    /// Workspaces whose lease outlives their VM: a reboot stops the old one
    /// and boots the next, and the other process must not take the workspace
    /// in between -- however long the next boot's launch waits first (a
    /// fat client's prompts, up to two minutes each; Kimi provisioning). The
    /// next boot's acquire takes the pin over (`launch`); an attempt that
    /// gives up lets it lapse at `pinLeaseSeconds`, and the lease goes then.
    /// Deadlines and the wake's sleep share one monotonic clock (`LeasePins`).
    var leasePins = LeasePins()

    /// Entries for running workspaces with no window here (a server's
    /// headless VMs), kept across refreshes (stable tab ids).
    var headlessEntryCache: [Profile.ID: SessionListModel.VMEntry] = [:]

    /// VM sessions that are *running*, keyed by profile id — the canonical
    /// owner of each `UbuntuSandboxVM`. Distinct from `profileWindows`
    /// (only the *attached* windows): a session can run with no window
    /// attached (detached / headless). The persistent-agent model — where
    /// VMs survive the GUI being closed — hangs off this split.
    var runningSessions: [Profile.ID: RunningSession] = [:]

    /// Boots `launch` has started but not finished (see `BootsInFlight`).
    let bootsInFlight = BootsInFlight()

    /// Workspaces with a launch question up (the base-image upgrade, the
    /// compromise wipe). A second start of the same workspace meanwhile (a
    /// double-clicked Start, a control-socket start the modal pumps) asks
    /// nothing and boots nothing: the first one's answer decides, and its
    /// launch boots. Two answers raced — a second "Yes" was told "wasn't
    /// upgraded, start it again to be asked again" while the first's
    /// upgrade was booting, or after the first's "No" was saved.
    var launchQuestions = LaunchQuestionGate()

    /// Scheduled automations (sidebar "Automations"): recurring, unattended
    /// agent runs. The store persists next to the profiles dir; the engine
    /// ticks on the main run loop and fires due automations through the same
    /// outbox path the CLI/SSH surface uses.
    let scheduledAutomationStore = ScheduledAutomationStore()

    private(set) lazy var scheduledAutomationEngine =
        ScheduledAutomationEngine(store: scheduledAutomationStore, delegate: self)

    /// Coding kanban (sidebar "Tasks"): agent-driven tasks flowing Backlog →
    /// In Progress → Testing → Done through git worktrees.
    let codingTaskStore = CodingTaskStore()

    /// Repository watches and the findings their scans report
    /// (RepoWatch.swift) — the Automations hub's Findings / Repositories.
    let findingStore = FindingStore()

    private(set) lazy var repoWatchEngine = RepoWatchEngine(store: findingStore, delegate: self)
    /// Board tasks handed to an existing session or a room (TaskDispatch.swift).
    private(set) lazy var taskDispatcher = TaskDispatcher(delegate: self)
    /// ⇧⌘N: jot a task into the backlog (QuickTask.swift).
    private(set) lazy var quickTaskPanel = QuickTaskPanel(delegate: self)
    /// Agent sessions — the unit the home screen is built around.
    let agentSessionStore = AgentSessionStore()
    private(set) lazy var agentSessionEngine =
        AgentSessionEngine(store: agentSessionStore, delegate: self)
    /// A session's branch to another workspace, for this window and clients.
    private(set) lazy var teleportEngine = TeleportEngine(host: self)
    /// Rooms: named sets of sessions, each with a Switchboard of its own.
    let agentRoomStore = AgentRoomStore()
    /// Instructions a new session can add to its agent's system prompt.
    let instructionPresetStore = InstructionPresetStore()
    /// Delegations between sessions: one agent handing work to another.
    let delegationStore = DelegationStore()

    private(set) lazy var delegationEngine: DelegationEngine = {
        let e = DelegationEngine(store: delegationStore, sessions: agentSessionStore,
                                 sessionEngine: agentSessionEngine, delegate: self)
        // Workspace names and each one's reach policy.
        e.profiles = { [weak self] in self?.profiles ?? [] }
        // The remote hosts mirrored here: their sessions are peers too.
        e.remoteLinks = { [weak self] in self?.remoteDelegationLinks() ?? [] }
        // Bromure Agent Hosts: their sessions are delegation parties like ours.
        e.agentHostLinks = { [weak self] in
            guard let self else { return [] }
            let mirrored: [AgentHostLink] = self.remoteHostWindows.values.map(\.controller)
                .filter { $0.connected && $0.isAgentHost }
            // Machines attached to this app take part as its own.
            return mirrored + self.attachedMachines.values.filter(\.connected)
        }
        // The injection scan every message between agents goes through:
        // its first inference pays a ~0.75 s warm-up (10 ms after) — take
        // it now, off the critical path, not on the first request.
        // Only when some workspace actually has injection detection on —
        // otherwise the model stays unloaded until the first delegation scan
        // (B46: an idle app shouldn't hold the classifier resident).
        if profiles.contains(where: { $0.promptInjection.detectSourceInjection }) {
            Task.detached(priority: .utility) {
                _ = await PromptInjectionClassifier.shared.detect(spans: [(id: nil, content: "warm up")])
            }
        }
        return e
    }()

    /// The Switchboard: one session that keeps track of all the others
    /// (Switchboard.swift).
    private(set) lazy var switchboardEngine: SwitchboardEngine = {
        let e = SwitchboardEngine(sessions: agentSessionStore, sessionEngine: agentSessionEngine, delegate: self)
        e.profiles = { [weak self] in self?.profiles ?? [] }
        e.listModel = { [weak self] in self?.unifiedWindow?.listModel }
        e.sendToPhone = { [weak self] text, kind in
            await self?.kubeClusterEngine.sendToUser(text, via: kind) ?? false
        }
        e.phoneLinked = { [weak self] in !(self?.kubeClusterStore.connector?.channels.isEmpty ?? true) }
        e.roomName = { [weak self] id in self?.agentRoomStore.room(id)?.name }
        return e
    }()

    /// Plain Macs attached here (Bromure Agent Host, MachineLinks.swift).
    var attachedMachines: [UUID: AttachedMachine] = [:]
    /// Their agents' browser calls, answered by this app's window.
    var machineBrowserRelays: [UUID: BrowserCallRelay] = [:]
    var machineLinksObserver: NSObjectProtocol?
    var admissionsObserver: NSObjectProtocol?

    /// What the window lists: this app's sessions and the attached machines'
    /// (read-only — writes go to their own store or machine). Refreshed as
    /// either changes.
    let homeSessionStore = AgentSessionStore(mirror: true)

    private(set) lazy var codingTaskEngine =
        CodingTaskEngine(store: codingTaskStore, delegate: self)

    /// Kubernetes clusters — shared machines (node VMs) next to the
    /// workspaces; see KubeCluster.swift / KubeClusterEngine.swift.
    let kubeClusterStore = KubeClusterStore()

    private(set) lazy var kubeClusterEngine: KubeClusterEngine = {
        let e = KubeClusterEngine(host: self, store: kubeClusterStore)
        // LAN service IPs (MetalLB-style ARP) relay through the same vsock path.
        KubeLANAnnouncer.shared.relayOpener = { [weak e] nodeID, header, completion in
            MainActor.assumeIsolated {
                guard let e else { completion(-1); return }
                e.openRelay(nodeID: nodeID, target: header, completion: completion)
            }
        }
        // The user's phone and Slack (messaging connector) talk to the Switchboard.
        e.onConnectorMessage = { [weak self] kind, text in
            self?.switchboardEngine.phoneMessage(kind, text)
        }
        return e
    }()

    /// Profiles created with `vm run --rm`: deleted (profile + disk) when their
    /// VM stops, mirroring `docker run --rm`.
    var ephemeralProfiles: Set<Profile.ID> = []

    /// Workspaces between a reboot's teardown and its relaunch: a reboot
    /// isn't the end of a `vm run --rm` one. Deleting it there left the
    /// relaunch nothing to boot -- the waits for Kimi or a remote prompt
    /// found it gone and gave up, and a direct relaunch recreated it no
    /// longer ephemeral (Finding CWE-670, "Ephemeral reboot is cancelled
    /// when launch waits on Kimi or a remote prompt").
    var rebootingProfiles: Set<Profile.ID> = []

    var pendingBootRemedies: [Profile.ID: BootRemedy] = [:]

    /// Console detail per profile currently wedged at boot (also exported to
    /// the fat-client state so remote UIs can badge the workspace).
    var activeBootFailures: [Profile.ID: String] = [:]

    /// Profiles whose current failure already got a repair this cycle — the
    /// next prompt escalates to a disk reset. Cleared on a successful boot.
    var bootRepairAttempted: Set<Profile.ID> = []

    /// NSEvent monitor that intercepts ⌘T / ⌘W / ⌘1-9 at the
    /// application level — before the responder chain, before the
    /// VZ view's keyDown forwards them to the guest. Returning nil
    /// from the handler is what consumes the event; see the closure
    /// in applicationDidFinishLaunching for why we don't `?? event`.
    private var keyMonitor: Any?

    /// Progress model for the in-app `init` flow (first-time setup or
    /// version-bump rebuild).
    let initProgress = InitProgressModel()

    /// Retained handle to the in-flight base-image build Task. Used to
    /// cancel cleanly when the user confirms a close mid-install —
    /// otherwise the Task keeps pushing model updates after the window
    /// is gone and the autorelease pool over-releases on the next tick.
    var installTask: Task<Void, Never>?

    /// The launch's base-image check: its questions, an install the user
    /// accepts, and the workspace chooser after it. The launch restore waits
    /// for it, so no workspace is brought back on a base about to change.
    private var launchImageCheck: Task<Void, Never>?

    /// The offer to bring back what a crash left running, and the restore
    /// it starts: the image check waits for it (`offerCrashRestore`).
    private var crashRestore: Task<Void, Never>?

    /// Workspaces a crashed process left running, taken at launch.
    private var crashedWorkspaces: [RunningJournal.Entry] = []
    var journalWriteQueued = false
    /// Quitting: the journal is gone and stays gone.
    var journalClosed = false

    /// Booting as they were (a crash restore): no image upgrade asked or
    /// applied on the way up.
    var restoringAsIs: Set<Profile.ID> = []

    var ssoRefreshTasks: [UUID: Task<Void, Never>] = [:]

    /// Strong references to the dispatch sources catching abnormal-
    /// exit signals. Without retaining these the sources deallocate
    /// and we silently drop back to the default disposition (= die).
    var cleanupSignalSources: [DispatchSourceSignal] = []

    /// Optional HTTP automation server. Started in applicationDidFinishLaunching
    /// when `automation.enabled` (UserDefaults) is true. Defaults to OFF —
    /// the user enables it explicitly via Bromure → Preferences →
    /// Automation, or via `defaults write io.bromure.agentic-coding
    /// automation.enabled -bool true`. Tests/ac-e2e.mjs sets this before
    /// launching the app.
    var automationServer: ACAutomationServer?

    /// Always-on owner-only Unix control socket for the `bromure-ac` CLI.
    var controlServer: ACAutomationServer?

    /// Menu-bar item. The only UI surface once every window closes and the
    /// app demotes to `.accessory` — lists running VMs and offers Quit so a
    /// fully-detached agent stays reachable.
    var statusItem: NSStatusItem?

    /// Process-lifetime MITM engine. One instance per app run, holds
    /// the CA + per-profile token swap maps + ssh-agent keystore. Lazy
    /// because CA generation hits disk on first access.
    /// Non-forcing handle to the MITM engine once it's been created by
    /// the lazy `mitmEngine` accessor. Lets `refreshStreamingState()`
    /// (which fires from `profiles.didSet` at launch, before the engine
    /// spawns) touch the trace uploader without forcing early creation.
    var loadedMitmEngine: MitmEngine?

    lazy var mitmEngine: MitmEngine? = {
        do {
            let e = try MitmEngine()
            // Bring the local-inference repair proxy up the moment the MITM
            // engine exists, not lazily on the first local-model boot. Local/
            // Hybrid routing rewrites LLM traffic to 127.0.0.1:<repairProxyPort>,
            // and that port is 0 until the proxy's listener is bound. A VM that
            // routed local before any prior workspace had started the proxy —
            // e.g. `vm routing local` (automationSetRouting), or a custom-server
            // workspace whose first request raced ahead of startLocalEngineIfNeeded
            // — dialed a dead 127.0.0.1:0, surfaced to the guest as the cryptic
            // "the host running Bromure AC could not connect to 127.0.0.1". Binding
            // the listener here keeps the port always valid; with no engine
            // registered yet the proxy returns a wire-shaped error instead of
            // refusing the connection. Idempotent, and it reads the live engine
            // port per connection, so an eager start with the default is safe.
            InferenceRepairProxy.shared.startIfNeeded()
            // Amazon Bedrock as an external engine: the repair proxy signs its
            // upstream calls with the workspace's AWS credentials, through the
            // same consent-gated credential server every AWS call uses.
            let awsCreds = e.awsCreds
            ExternalEngine.awsSigner = { pid in
                let hint = NSLocalizedString("for Amazon Bedrock model calls (signed on the host)", comment: "")
                if case .material(let c) = await awsCreds.signingMaterial(for: pid, scopeHint: hint) { return c }
                return nil
            }
            // The proxy's conversation-request signal drives the sidebar's
            // animated "thinking" dots.
            e.traceStore.onConversationActivity = { [weak self] pid in
                self?.noteAgentActivity(pid)
            }
            // A model WebSocket streaming (Codex's whole session is one).
            HTTPMitmConnection.liveActivity = { pid in
                DispatchQueue.main.async { [weak self] in self?.noteAgentActivity(pid) }
            }
            e.traceStore.onConversationResult = { [weak self] pid, host, status in
                self?.switchboardEngine.noteAPIResult(profileID: pid, host: host, status: status)
                self?.noteModelCallRefused(pid, status: status)
            }
            // Detailed HTTP logs → analytics.bromure.io/session_events,
            // same wire shape + admin view as the Web browser. Enrollment-
            // gated; enroll/unenroll + private-mode changes flow through
            // refreshStreamingState() via the non-forcing `loadedMitmEngine`
            // handle (profiles.didSet must never spawn the engine early).
            self.loadedMitmEngine = e
            // A supply-chain override prompt's "Always allow" saves to the
            // workspace's reputation allowlist.
            self.wireSupplyChainOverrides(e.supplyChainBroker)
            // A credential the VM minted through an API is saved in its
            // workspace (the proxy already made it usable).
            e.credentialMinter.sink = { [weak self] pid, minted in
                Task { @MainActor in self?.saveMintedCredential(minted, profileID: pid) }
            }
            if BACEnrollmentStore.load() != nil {
                let up = BACTraceUploader()
                up.setPrivateProfiles(Set(self.profiles.filter { $0.privateMode }.map { $0.id }))
                e.traceStore.uploader = up
            }
            return e
        }
        catch {
            FileHandle.standardError.write(Data(
                "[mitm] engine init failed: \(error) — sessions will run without proxy\n".utf8))
            return nil
        }
    }()

    /// SPM-resource-bundle path to the in-VM bridge script. Resolved
    /// once and copied into each session's meta share.
    lazy var bridgeScriptURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-vm-bridge",
                             withExtension: "py")
    }()

    /// SPM-resource-bundle path to the AWS `credential_process` helper.
    /// Shipped to /mnt/bromure-meta and referenced from the per-profile
    /// ~/.aws/config so the SDK pulls JSON creds from the host on demand.
    lazy var awsCredsHelperURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-aws-creds",
                             withExtension: "py")
    }()

    /// SPM-resource-bundle path to the Claude subscription-token agent.
    /// Dropped in the meta share, launched from xinitrc, talks vsock
    /// to host port 8446 (`SubscriptionTokenBridge`).
    lazy var claudeTokenAgentURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/claude-token-agent",
                             withExtension: "py")
    }()

    /// SPM-resource-bundle path to the Codex / ChatGPT
    /// subscription-token agent. Vsock port 8447, reads/writes
    /// ~/.codex/auth.json.
    lazy var codexTokenAgentURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/codex-token-agent",
                             withExtension: "py")
    }()

    /// SPM-resource-bundle path to the debug shell agent (vsock 5800).
    /// Dropped in the meta share and launched from xinitrc when the host
    /// runs with BROMURE_DEBUG_CLAUDE set — keeps the surface invisible
    /// in regular user sessions while powering the AutomationServer's
    /// /sessions/{id}/exec endpoint for tests.
    /// Internal (not private): the registration flow stages it too.
    lazy var shellAgentURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/shell-agent",
                             withExtension: "py")
    }()

    /// The consolidated guest daemon (phase 3): creates the tmux session,
    /// runs the roster/command loops and every absorbed vsock service.
    /// Runs from the meta share under systemd; re-staging a changed copy
    /// hot-upgrades it (self-hash watcher → exit(0) → Restart=always).
    /// Internal (not private): the registration flow stages it too — without
    /// agentd the scratch VM has no tmux session, no roster, and no vsock
    /// shell channel for the native terminal to attach through.
    lazy var agentdURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-agentd",
                             withExtension: "py")
    }()

    /// Loopback-callback relay (vsock 5010). Shipped in the meta share and
    /// started by bromure-agentd; lets OAuth logins inside the VM receive
    /// their 127.0.0.1 redirect callback from the host browser.
    lazy var loopbackRelayAgentURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/loopback-relay-agent",
                             withExtension: "py")
    }()

    /// Kubernetes node provisioning script + status probe, staged into each
    /// node VM's meta share by the cluster engine.
    lazy var kubeNodeScriptURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-k8s-node", withExtension: "sh")
    }()

    lazy var kubeProbeScriptURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-k8s-probe", withExtension: "py")
    }()

    lazy var kubeRegistryScriptURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-registry", withExtension: "sh")
    }()

    /// The Signal / WhatsApp connector's guest script + relay.
    lazy var connectorScriptURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-msgbridge", withExtension: "sh")
    }()

    lazy var connectorRelayURL: URL? = {
        acResourceBundle.url(forResource: "vm-setup/bromure-msgbridge", withExtension: "py")
    }()

    /// Live host→guest loopback forwarders, one per detected OAuth login.
    /// They auto-expire (5 min); we also prune stopped ones on each new login.
    var loopbackForwarders: [LoopbackCallbackForwarder] = []

    /// In-flight "Register with Claude" throwaway session, if any. Held so the
    /// window-close handler can route to its teardown instead of the normal
    /// session cleanup, and to guard against launching two at once.
    var claudeRegistration: ClaudeRegistrationState?

    /// Sign-ins captured at the proxy, one per workspace (SessionSignIn.swift).
    var proxySignIns: [UUID: ProxySignIn] = [:]

    /// First-run wizard state (welcome → install → scan → pick → done). Non-nil
    /// only while the setup window is showing it.
    var onboarding: OnboardingWizardModel?

    /// Per running workspace: the launch-time profile the agents were last
    /// staged with (global model settings + host logins overlaid). A later
    /// model/credential change diffs against it to decide which agents to
    /// restart in place (LiveModelRefresh.swift).
    var lastStagedProfiles: [UUID: Profile] = [:]

    /// Workspaces > Update Agents….
    lazy var agentUpdater = AgentUpdater(app: self)
    var agentUpdateWindow: AgentUpdateWindow?
    /// By server, while open.
    var remoteAgentUpdateWindows: [UUID: AgentUpdateWindow] = [:]

    /// Per workspace, at its last launch/restage: each subscription agent's
    /// verdict (signed in / needs sign-in / running on the API key). The
    /// session header, the workspace's Models settings and `/state` read it so
    /// a fallback to the API key is never silent.
    var subscriptionAuthNotes: [UUID: [Profile.Tool: Profile.SubscriptionResolution]] = [:]
    /// The on-device engine holds models for tasks (`startTaskModelsOnDevice`).
    var taskModelsOnDevice: Set<String> = []

    /// Debounced observer of the global Models settings (Combine).
    var modelSettingsObserver: Any?

    /// Per-profile shell bridges (vsock 5800), created for every session —
    /// including the registration scratch VM, whose native terminal attaches
    /// through it. Consumed by the AutomationServer's `onGetShellConnection`
    /// callback, `bromure-ac exec`, and `guestExec` (the file-explorer pane).
    var shellBridges: [Profile.ID: ShellBridge] = [:]

    /// Per-workspace browser MCP listeners (vsock 5830) — the in-VM agents'
    /// stdio shim connects here to drive the embedded browser.
    var browserMCPBridges: [Profile.ID: BrowserMCPVsockBridge] = [:]

    /// Coding-board MCP listeners (vsock 5831), one per running workspace.
    var taskMCPBridges: [Profile.ID: TaskMCPVsockBridge] = [:]
    /// Automations MCP listeners (vsock 5833), one per running workspace.
    var automationMCPBridges: [Profile.ID: TaskMCPVsockBridge] = [:]

    /// Per-workspace infrastructure MCP listeners (vsock 5834): the clusters
    /// and registries this workspace may use, and creating new ones.
    var kubeMCPBridges: [Profile.ID: TaskMCPVsockBridge] = [:]

    var delegationMCPBridges: [Profile.ID: TaskMCPVsockBridge] = [:]
    var switchboardMCPBridges: [Profile.ID: TaskMCPVsockBridge] = [:]

    /// Plan-stream listeners (vsock 5832), one per running workspace — the
    /// streamed planning drivers connect here (see PlanEventBridge).
    var planEventBridges: [Profile.ID: PlanEventBridge] = [:]

    /// Streamed planning session state, shared by the plan windows, the
    /// engine's lifecycle hooks, and the fat-client relay.
    private(set) lazy var planStreamHub: PlanStreamHub = {
        let hub = PlanStreamHub()
        hub.onStarted = { pid, branch in
            BACDebug.log("plan-stream", "\(branch) started (\(pid))")
        }
        hub.onEnded = { [weak self] pid, branch, ok, error in
            self?.codingTaskEngine.planStreamEnded(
                profileID: pid, branch: branch, ok: ok, error: error)
        }
        hub.onChanged = { [weak self] pid, branch in
            guard let self else { return }
            // Push the event straight into an open plan window (local; the
            // fat client polls the relay instead).
            guard branch.hasPrefix("wt/") else { return }
            let slug = String(branch.dropFirst(3))
            if let task = self.codingTaskStore.tasks.first(where: {
                $0.profileID == pid && $0.branchSlug == slug
            }) {
                self.planSessionWindows.refresh(task.id)
            }
        }
        return hub
    }()

    /// Sparkle auto-updater. Retained strongly — if this deallocates,
    /// scheduled update checks stop firing. Initialised in
    /// applicationDidFinishLaunching. Silently no-ops on dev builds where
    /// SUPublicEDKey isn't populated.
    var updaterController: SPUStandardUpdaterController?

    /// Makes scheduled update checks non-intrusive. Sparkle (weakly) holds the
    /// user-driver delegate, so keep a strong ref here.
    private let sparkleDriverDelegate = SparkleGentleUpdaterDelegate()

    /// When true the app launches as a background agent: no picker window, just
    /// the control socket + status item + MITM engine. Used by the CLI's
    /// autostart (`bromure-ac run --headless`).
    let headless: Bool

    init(imageManager: UbuntuImageManager, headless: Bool = false) {
        self.imageManager = imageManager
        self.headless = headless
        super.init()
        // The headless login agent has no screen: its questions go to the
        // connected clients only.
        EverywherePrompt.hasLocalSurface = !headless
    }

    /// Handle `bromure://enroll?…&state=…` deep links from the bromure.io
    /// sign-in handoff: open (or focus) the Connect window and complete the
    /// enrollment, but only if the `state` matches a sign-in the app started.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "bromure" {
            if let dashboard = ModLink(url) {
                Task { @MainActor in
                    guard let record = self.sessionRecord(dashboard.session) else {
                        let alert = NSAlert()
                        alert.messageText = "This dashboard’s session is unavailable."
                        alert.runModal()
                        return
                    }
                    let window = self.ensureUnifiedWindow()
                    window.selectSession(record.id)
                    for _ in 0..<50 {
                        if let model = window.pane(record.profileID)?.beautifiedModel,
                           model.dashboardConnected(record.id),
                           let mod = (dashboard.id.hasPrefix("import-") ? ClaudeDashboardImport.load(model.modImportScope) : []).first(where: { $0.id == dashboard.id }) ?? AgentMod.latest(model.items).first(where: { $0.id == dashboard.id }) {
                            ModWindow.open(mod, model: model, session: record.id)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                    let alert = NSAlert()
                    alert.messageText = "Dashboard unavailable"
                    alert.informativeText = "Open this session in chat, resume it if paused, and load the Mod before opening the shortcut again."
                    alert.runModal()
                }
                continue
            }
            guard let link = EnrollLink(parsing: url.absoluteString) else { continue }
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "state" })?.value
            // A handoff Bromure Sidecar on this Mac started (an older
            // bromure.io always hands back to bromure://): pass it on.
            let support = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
            let pendingStates = ["BromureSidecar", "BromureNative", "BromureAgentHost"].compactMap {
                try? String(contentsOf: support.appendingPathComponent("\($0)/pending-enroll-state"), encoding: .utf8)
            }
            if let state, pendingStates.contains(state),
               var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                comps.scheme = "bromure-agent-host"
                if let forward = comps.url { NSWorkspace.shared.open(forward) }
                return
            }
            P2PEnrollmentCoordinator.shared.complete(link, state: state)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before any window can put a sheet up: AppKit's own quit handler
        // refuses silently while one is attached (QH-2).
        installQuitAppleEventHandler()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LayoutStats.startIfAsked()
        // Main-queue stalls delay every guest's vsock accepts: log them.
        MainThreadLagMonitor.shared.start()
        // Claude Code's /ship watches: the Mac stays awake while one runs.
        // Reported ones from before a restart are old by now (stale) or
        // heard from again at their next wake-up.
        ShipWatchAwake.shared.provider = { [weak self] in
            self?.agentSessionStore.liveShipWatches() ?? 0
        }
        ShipWatchAwake.shared.refresh()
        // Host sleep stops the guests' clocks; set them right on wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let n = UbuntuSandboxVM.resyncClocksAfterHostWake()
                if n > 0 {
                    FileHandle.standardError.write(Data(
                        "[ac] Mac woke: resyncing the clock of \(n) VM(s)\n".utf8))
                }
            }
        }
        // The chat reads a shared folder's mount (/mnt/bromure-share-N) as
        // the folder the user knows (~/<name>).
        GuestSharePaths.resolver = { [weak self] id in
            guard let p = self?.profile(for: id) else { return [:] }
            return GuestSharePaths.names(mountNames: SessionDisk.sharedFolders(p.folderPaths).map(\.mountName))
        }
        // Sessions-first UI + the beautified transcript are the defaults; a
        // user who flipped either off before keeps their choice (register
        // only fills in missing keys).
        UserDefaults.standard.register(defaults: [
            "ui.beautifiedTranscript": true,
            "ui.sessionsFirst": true,
        ])
        // Design/E2E hook: pin the app's appearance regardless of the system
        // setting (BROMURE_AC_APPEARANCE=dark|light) for dark-mode shots.
        switch ProcessInfo.processInfo.environment["BROMURE_AC_APPEARANCE"] {
        case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        profiles = store.loadAll()
        // "Until the workspace stops" firewall rules a crash or forced quit
        // left on end now, before anything can boot (Finding CWE-693).
        endPreviousRunUntilStopRules()
        // Checkpoints beyond the ladder (it went from 14 an image to 3, or
        // BROMURE_NO_REAPER=1 kept them all): unlinked off the main thread.
        store.settleCheckpointBacklog(profiles)
        // `vm run --rm` workspaces a previous run left (quit mid-relaunch,
        // a crash) and whose process is gone.
        sweepStoppedEphemeral(atLaunch: true)
        // What a process that died (a crash, a kill) left running: its
        // journal is set aside before this process writes its own. The app
        // offers it back once its window is up; the login agent leaves it
        // for the app.
        RunningJournal.adoptOrphans()
        if !headless, !ClientOnlyMode.isOn {
            crashedWorkspaces = RunningJournal.takeCrashed()
        }
        // First launch after the model-management redesign: seed the global
        // ModelSettings from what the user already configured per-workspace so
        // the new "Models" pane opens pre-populated. Idempotent once configured.
        ModelSettingsStore.shared.seedIfEmpty(from: profiles + [store.loadTemplate()])
        migrateBedrockWorkspaces()
        migrateLegacyOmpWorkspaces()
        migrateLegacyLocalEngineWorkspaces()
        installLiveModelRefresh()
        _ = agentUpdater   // restarts still owed from before a quit
        // B46: release the ONNX classifiers no running workspace needs.
        ClassifierLifecycle.start(running: { [weak self] in
            guard let self else { return [] }
            return self.profiles.filter { self.runningSessions[$0.id] != nil }
        })
        provisionKimiRecordsIfNeeded()
        NotificationCenter.default.addObserver(
            forName: .bromureSubscriptionStoresChanged, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.provisionKimiRecordsIfNeeded() }
        }
        // Console-presence arbitration: track local input so agent browser
        // streams land on the console used last (server window vs a fat
        // client), and re-route live streams the moment the user changes
        // seats — the guest shims reconnect and re-arbitrate.
        // Input in a fat-client mirror window is console use for THAT remote
        // (reported on its /state polls), not for this app's own workspaces.
        ConsolePresence.shared.isMirrorWindow = { w in
            w is RemoteHostWindow || w.sheetParent is RemoteHostWindow || w.parent is RemoteHostWindow
        }
        ConsolePresence.shared.installLocalMonitor()
        ConsolePresence.shared.onFlip = { [weak self] in
            guard let self else { return }
            for (_, bridge) in self.browserMCPBridges { bridge.rerouteForConsoleFlip() }
        }
        // Menu-bar item: the persistent surface for reattaching / stopping VMs
        // once all windows close and the app demotes to a background agent.
        setupStatusItem()
        // Always-on Unix control socket for the `bromure-ac` CLI (exec / vm …).
        startControlSocket()

        // Persist the in-process DHCP server's leases so a profile's VM — which
        // already has a stable per-profile MAC (MACBindings) — keeps the same IP
        // across agent restarts, as often as the address stays free.
        let acSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BromureAC", isDirectory: true)
        VMNetSwitch.shared.enablePersistentLeases(
            at: acSupport.appendingPathComponent("dhcp-leases.sqlite"))

        // Put this install on a persisted random 172.16/12 subnet (instead of
        // the shared 192.168.64.0/24) so a rich client VPNing to several
        // remotes doesn't get confused by overlapping subnets. The default for
        // any install that never chose; an explicit opt-out (Settings ›
        // Resources toggle, or the old migration prompt's "Don't Ask Again")
        // is kept. Synchronous + before any VM boots, so the switch starts on
        // the right network. AC-only; Bromure Web never calls this.
        if UserDefaults.standard.object(forKey: "vmnet.useRandom172") == nil {
            let declined = UserDefaults.standard.bool(forKey: "vmnet.migrateSubnet.declined")
            UserDefaults.standard.set(!declined, forKey: "vmnet.useRandom172")
            if !declined { VMNetSwitch.ensureRandom172Base() }
        }
        if UserDefaults.standard.bool(forKey: "vmnet.useRandom172") {
            VMNetSwitch.shared.setSubnetStrategy(.randomClassB172)
        }

        // Transparent host-side interception. Diverts guest TCP to :80 and :443
        // at the switch into the MiTM regardless of the guest's proxy env vars,
        // so guardrails (egress verb rules, credential swapping, tracing) can't
        // be bypassed by unsetting HTTP(S)_PROXY. On by default; a profile can
        // opt out (Profile.disableTransparentProxy → the switch skips the divert
        // for that VM's port). The cooperative HTTP_PROXY path stays live
        // alongside it. The switch retains the forwarder (as its interceptor),
        // which retains the engine; both are process-lifetime, so the reference
        // cycle is intentional and harmless. `BROMURE_NO_TRANSPARENT` is an
        // escape hatch to force the whole feature off (debugging).
        if ProcessInfo.processInfo.environment["BROMURE_NO_TRANSPARENT"] == nil,
           let engine = mitmEngine {
            let forwarder = SwitchMitmForwarder(engine: engine, switch: VMNetSwitch.shared)
            VMNetSwitch.shared.setInterceptor(forwarder, ports: [80, 443])
        }

        // Temporary firewall rules: switch off (and save) the expired ones.
        startFirewallExpirySweep()
        // A firewall cut on the proxy route resets the guest's socket too
        // (agentd's bridge), so the client sees a reset, not a clean end.
        installFirewallGuestAbort()

        // Egress firewall: each new off-subnet flow (allowed or denied by the
        // profile's rules) is surfaced in the Security Log window and, for
        // enterprise-enrolled installs, uploaded to the cloud. The switch
        // (SandboxEngine) can't reach these AgentCoding sinks directly, so it
        // calls out through this observer.
        // Read here, on the main thread: the observer runs on the switch's.
        let egressEngine = mitmEngine
        // Network lineage names a direct flow's address by what the guest's
        // DNS answers called it (an agent's own fetch names a host).
        NetworkLineage.shared.hostNames = { VMNetSwitch.shared.hostnames(forIP: $0) }
        NetworkLineage.shared.queriedHostNames = { VMNetSwitch.shared.queriedHostnames(forIP: $0) }
        VMNetSwitch.shared.setEgressObserver { SwitchEgressReport.record($0, engine: egressEngine) }

        // Refresh the MLX model catalog from the hosted manifest in the
        // background (docs/local-models.md §5.1). Non-fatal — falls back to the bundled
        // catalog.json on any network failure, so this never blocks launch.
        // No-op when the `catalog.refreshDisabled` default is set (testing).
        Task.detached(priority: .background) { await CatalogStore.shared.refresh() }

        // Surface any model download a previous crash/kill left half-finished as
        // a resumable entry in the Local Models picker (Bug#2). GUI only.
        if !headless {
            Task { @MainActor in ModelDownloadManager.shared.detectInterrupted() }
        }

        // Reap any vllm-mlx engine orphaned by a previous hard kill before we
        // start our own (it can hold tens of GB of unified memory).
        Task.detached(priority: .background) { InferenceService.reapOrphans() }

        // Keep the login LaunchAgent in sync, then (headless login agent only)
        // boot any profiles flagged "Start at login".
        reconcileBootLaunchAgent()
        DispatchQueue.main.async { [weak self] in self?.bootFlaggedProfilesAtStartup() }

        // Scheduled automations: start the tick loop in every mode (GUI and
        // headless login agent alike) — an automation due while only the
        // background agent is running should still fire. The first tick also
        // routes fires missed while the app was quit through each
        // automation's missed-run policy.
        scheduledAutomationEngine.start()
        // Repository watches: follow fix tasks, count each finished scan's
        // findings, and land notification clicks on the hub.
        scheduledAutomationEngine.onRunCompleted = { [weak self] run in
            self?.repoWatchEngine.runCompleted(run)
        }
        // A watch's scheduled review decides at fire time what it covers
        // (baseline, or the commits since the last review).
        scheduledAutomationEngine.prepareWatchRun = { [weak self] a, baseline in
            await self?.repoWatchEngine.prepareRun(a, forceBaseline: baseline)
        }
        repoWatchEngine.start()
        // Board tasks given to a session or a room: their replies come back
        // through the delegation engine to the board.
        delegationEngine.onBoardMessage = { [weak self] d, m in
            self?.taskDispatcher.handle(d, m)
        }
        delegationEngine.boardWantsRevival = { [weak self] d in
            self?.taskDispatcher.wantsRevival(d) ?? true
        }
        taskDispatcher.start()
        // ⇧⌥Space from any app: the Quick Task panel.
        QuickTaskHotKey.register { [weak self] in self?.quickTaskPanel.toggle() }
        RepoWatchNotifier.shared.onOpen = { [weak self] findingID in
            self?.showAutomationHub(finding: findingID)
        }
        // The Switchboard's event log follows every session from launch on
        // (its tick starts with the engine).
        _ = switchboardEngine
        // Kubernetes clusters flagged to start with the app boot a few
        // seconds in, once the switch + control plane are settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.kubeClusterEngine.startAutoStartClusters()
            // What the last quit asked to bring back (its checkbox) — once
            // the base-image check is over: a base the user chose to update
            // must be in place, and each workspace's answer recorded, before
            // anything is restored on it.
            Task { @MainActor [weak self] in
                await self?.launchImageCheck?.value
                self?.restoreAtLaunch()
            }
        }
        // Planning sessions that were in flight when the app last quit must
        // not spin forever — re-arm their watchdogs (which abort with a
        // clear reason if the session is gone).
        codingTaskEngine.resumePlanningWatchdogs()
        // Landings under way follow on; Review sessions idle for hours are
        // put away.
        codingTaskEngine.startHousekeeping()

        // Default SSH key: every new profile inherits this keypair via
        // the user's preferences template. Generate it on first launch
        // (idempotent — `ensureExists` no-ops when the files are
        // already on disk), then make sure the template carries the
        // matching public key so a freshly forked profile shows it in
        // the editor without ticking the "Generate" toggle.
        do {
            try DefaultSSHKey.ensureExists()
            let pub = try DefaultSSHKey.publicKeyText()
            var template = store.loadTemplate()
            if template.sshPublicKey != pub {
                template.sshPublicKey = pub
                try? store.saveTemplate(template)
            }
        } catch {
            FileHandle.standardError.write(Data(
                "[ssh] default key bootstrap failed: \(error)\n".utf8))
        }

        // Sparkle: kick off scheduled update checks against the
        // release-agentic-coding appcast (separate channel from the
        // browser product). Started before the menu so the "Check for
        // Updates…" item has a live target.
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            // Gentle scheduled reminders: a found update no longer steals focus
            // or throws up a modal that wedges the app (and, on a fat-client
            // server, its control loop) until the user answers. The "Check for
            // Updates…" menu item still opens the full prompt on demand.
            userDriverDelegate: sparkleDriverDelegate
        )
        // Re-install the main menu now that updaterController is alive
        // so the menu item built in `makeMainMenu` (called via the Run
        // command, before this delegate ran) gets a fresh copy with the
        // updater wired in.
        if let menu = NSApp.mainMenu, let appMenu = menu.item(at: 0)?.submenu {
            installCheckForUpdatesMenuItem(into: appMenu)
            // Slot the bromure.io enrollment item right under Check for
            // Updates… so admins find both deployment-touching items in
            // the same place. Idempotent and safe even when the updater
            // isn't initialised (dev builds): it falls back to inserting
            // just after About.
            installEnrollmentMenuItem(into: appMenu)
        }

        // Start the bromure.io heartbeat right away if this Mac is
        // enrolled. The first ping fires inside the background task
        // (no extra latency on the launch path), and the periodic
        // schedule keeps `last_seen_at` fresh on the admin UI. No-op
        // when not enrolled.
        BACHeartbeat.shared.start()
        // Publish this Mac's SSH key so the owner's servers authorize it
        // passwordless (no-op until it has a P2P device identity + SSH key).
        RemoteTransport.publishSSHKey()
        // Per-install egress-IP heartbeat — mirrors the Bromure Web
        // Chromium extension, ticks every 60s against
        // analytics.bromure.io/register-ip so install_ips reflects
        // the Mac's current public IP. Also no-ops when not enrolled.
        BACIPRegister.shared.start()
        // Same lifecycle for the cloud event uploader: stand it up
        // once, the emitter itself short-circuits when there's no
        // install identity. Credential hooks + the LLM extractor can
        // call into it from the moment the proxy starts intercepting.
        if BACEnrollmentStore.load() != nil {
            BACEventEmitter.shared.ensureUploader()
        }
        BACEnrollment.onStateChange = { [weak self] in
            // Restart so a fresh enrollment kicks off heartbeats
            // immediately, and an unenroll stops them.
            BACHeartbeat.shared.stop()
            BACIPRegister.shared.stop()
            if BACEnrollmentStore.load() != nil {
                BACHeartbeat.shared.start()
                BACIPRegister.shared.start()
                BACEventEmitter.shared.ensureUploader()
            } else {
                // Drop any buffered events so the next enrollment
                // starts with a clean slate (different install id,
                // different bearer, possibly different workspace).
                BACEventEmitter.shared.reset()
            }
            self?.refreshEnrollmentMenuTitle()
            // Streaming flag flips on enroll/unenroll; refresh
            // every session window's toolbar indicator.
            self?.refreshStreamingState()
        }

        // The menu item also tracks the ACCOUNT (personal browser sign-in /
        // sign-out), not just device enrollment — so it flips to "Log out…" the
        // instant a sign-in completes and back to "Log in…" on sign-out.
        NotificationCenter.default.addObserver(
            forName: .p2pIdentityChanged, object: nil, queue: .main) { [weak self] _ in
            // queue: .main — delivered on the main thread.
            MainActor.assumeIsolated { self?.refreshEnrollmentMenuTitle() }
        }

        // Wire signal handlers BEFORE the MITM engine spawns its
        // ssh-agent — otherwise an unlucky signal between spawn and
        // handler install would orphan the child. SIGKILL and jetsam
        // are uncatchable; PrivateSSHAgent.reapOrphans() at the next
        // launch handles those.
        installCleanupSignalHandlers()

        // Force-init the MITM engine so the CA is ready before any
        // session opens (the lazy var would defer this to first launch,
        // adding a perceptible pause on the first session and racing
        // the VM boot path).
        _ = mitmEngine
        // Memory saver: idle workspaces shut down (MemorySaver.swift).
        MemorySaverMonitor.shared.start(self)
        if let engine = mitmEngine {
            FileHandle.standardError.write(Data(
                "[mitm] engine ready; CA loaded from \(engine.ca.certificate.subject)\n".utf8))
            // Compromise handler — fired by the swapper's AC-backed
            // outbound scan whenever a fake token leaves the VM bound
            // for a host outside the scope it was minted for. Hops to
            // MainActor to pause the VM and present the alert.
            engine.swapper.setCompromiseHandler { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleCompromise(event)
                }
            }
            wireOpenShellAdvisor(engine)
            wirePolicySteering(engine)
            AgentWatchdog.shared.modeProvider = { OpenShellAdvisorModeCache.shared.watchdogMode(for: $0) }
            // The kernel sentry's liveness clock only runs while the VM does
            // (a paused, quarantined or suspended VM sends nothing).
            let running = KernelSentryRunState()
            KernelSentryService.shared.vmRunningProvider = { running.isRunning($0) }
            KernelSentryService.shared.pinDirectory = { [weak self] in self?.store.profileDirectory(for: $0) }
            wireSentryModules()
            // `.common` modes: the watchdog's quarantine alert is a modal, and
            // a default-mode timer stops during it, so a VM it had just paused
            // stayed "running" and its silent sentry was flagged as tampering.
            let runTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    running.set(Set(self.runningSessions.compactMap { pid, s in
                        s.sandbox.vm?.state == .running ? pid : nil
                    }))
                }
            }
            RunLoop.main.add(runTimer, forMode: .common)
            AgentWatchdog.shared.onTrip = { [weak self] pid, mode, signals in
                Task { @MainActor [weak self] in self?.handleWatchdogTrip(pid, mode: mode, signals: signals) }
            }
            // Switch-side outbound volume, sampled for the watchdog.
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (pid, session) in self.runningSessions {
                        AgentWatchdog.shared.sampleBytes(profileID: pid, total: session.sandbox.egressByteCount, interval: 5)
                    }
                }
            }
            VMNetSwitch.shared.identityGate = { pid, sport, dst, dport, isn, hosts, policy in
                BinaryIdentityService.shared.gate(profileID: pid, sport: sport, dstIP: dst, dport: dport, isn: isn,
                                                  hostnames: hosts, policy: policy)
            }
            // Warm the trace ring from disk so `bromure-ac trace` shows recent
            // history right after the agent starts, not just live traffic.
            engine.traceStore.reload()
        }

        // Headless agent (CLI autostart): no picker window — the control socket
        // + status item are the only surfaces. Everything else (engine, signal
        // handlers, automation, control socket) still runs.
        if !headless {
        // Pick the right initial home: with a base image, the unified window
        // (the source list of every profile — the standalone picker is gone);
        // before the base image exists, the setup window in `mainWindow` —
        // unless the first run chose This Mac, which needs neither.
        if ClientOnlyMode.isOn {
            // Client only: nothing local to show — land on the server picker.
            // Closing it (Cancel) quits, like closing the last mirror window.
            promptConnectRemoteHost()
        } else if (imageManager.hasBaseImage && !profiles.isEmpty) || LocalMachineHost.shared.isHome {
            showUnifiedWindowAsHome()
            // Debug: exercise the option-click path (wizard over an open home)
            // without synthesizing a modifier-held click.
            if ProcessInfo.processInfo.environment["BROMURE_DEBUG_WIZARD"] == "newworkspace" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.beginNewWorkspace(withWizard: true)
                }
            }
            // Image-maintenance checks (non-blocking; the user keeps
            // working with the existing base throughout). Refresh the
            // image catalog, then in priority order:
            //   1. Full-image update — the app shipped a newer
            //      imageVersion, or img-catalog.json moved to a new
            //      image version → offer to download the new image.
            //   2. New postinstall steps published since this image was
            //      installed → ask consent, then amend base.img.
            // Either install, once done, asks which workspaces move to the
            // new base (`chooseWorkspacesForNewBase`).
            // After a crash: offer the workspaces it left running first, and
            // bring them back as they were -- the image check (which may ask
            // to update) waits until they're up.
            if !crashedWorkspaces.isEmpty {
                let crashed = crashedWorkspaces
                crashedWorkspaces = []
                crashRestore = Task { @MainActor [weak self] in await self?.offerCrashRestore(crashed) }
            }
            launchImageCheck = Task { @MainActor in
                await self.crashRestore?.value
                // This Mac only, no image yet: nothing to maintain.
                guard self.imageManager.hasBaseImage else { return }
                self.imageManager.migrateLegacyImageStateIfNeeded()
                let remote = await ImageCatalogStore.shared.refresh()
                let installedMajor = self.imageManager.installedImageVersion
                    .map(UbuntuImageManager.majorVersion(of:))
                let catalogMajor = (remote?.image?.version)
                    .map(UbuntuImageManager.majorVersion(of:))
                // Only a strictly NEWER published version counts — a
                // stale CDN catalog (publish pipeline lagging an app
                // release) must not offer a downgrade. Non-numeric
                // majors fall back to plain inequality.
                let catalogIsNewer: Bool = {
                    guard let cat = catalogMajor, let inst = installedMajor else { return false }
                    if let c = Int(cat), let i = Int(inst) { return c > i }
                    return cat != inst
                }()
                let before = self.readCurrentBaseVersion()
                if self.imageManager.baseImageNeedsUpdate || catalogIsNewer {
                    // A full update re-applies every catalog step, so
                    // don't also nag about new steps underneath it.
                    guard await self.promptBaseImageUpdate(
                        catalogVersion: catalogIsNewer ? catalogMajor : nil) else { return }
                } else {
                    let catalog = remote ?? ImageCatalogStore.shared.effective()
                    let applied = self.imageManager.loadImageState()?.appliedStepUUIDs ?? []
                    let pending = catalog.pendingBaseImageSteps(appliedUUIDs: applied)
                    guard !pending.isEmpty, await self.promptNewPostinstallSteps(pending) else { return }
                }
                // The install runs on (its window shows it); the restore
                // waits for it, then for the user's choice per workspace.
                await self.installTask?.value
                if let after = self.readCurrentBaseVersion(), after != before {
                    await self.chooseWorkspacesForNewBase(after)
                }
            }
        } else if ProcessInfo.processInfo.environment["BROMURE_FATCLIENT_OPEN"] != nil {
            // Pure fat client (no local base image needed): skip the setup
            // window — this instance only mirrors remote hosts.
        } else {
            // First run for onboarding purposes: either there's no base image,
            // or there is one but no workspace has ever been configured (a
            // reinstall, or an image built from the CLI). The wizard handles
            // both — it skips its install step when an image already exists —
            // so the credential-import offer isn't reachable only in the
            // seconds after a fresh download.
            ensureInstallWindow()
            renderSetup()
            NSApp.activate(ignoringOtherApps: true)
        }
        // Fat client: open any remote-host mirror windows requested via env.
        DispatchQueue.main.async { [weak self] in
            self?.autoOpenRemoteHostsIfRequested()
            self?.debugOpenConnectIfRequested()
            self?.debugProbeIfRequested()
        }
        }   // if !headless

        // ⌘T / ⌘W / ⌘1-9 / ⌘N must run BEFORE VZVirtualMachineView's
        // keyDown forwards them to the guest (where kitty's super+t /
        // super+w mappings would create a kitty-internal tab instead
        // of a host pill, and super+n would reach the agent). A local
        // monitor fires before window /
        // menu / responder-chain dispatch, so this is the earliest
        // hook we have. `interceptKey` returns nil when it has
        // handled the event — propagate that nil so AppKit drops
        // the event. A `?? event` here would silently re-emit the
        // consumed event into normal dispatch, racing the host's
        // performKeyEquivalent against the VZ view's keyDown.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.interceptKey(event)
        }

        startAutomationServerIfNeeded()
        installFatClientForwardResolver()   // before the SSH server captures it
        installFatClientUDPForwardResolver()
        installFatClientBrowserMCPResolver()
        startRemoteAccessIfNeeded()
        installBrowserImageIfRequested()
    }

    /// Debug/test: when `BROMURE_INSTALL_BROWSER_IMAGE=1`, download AC's own copy
    /// of the browser image (the fat-client browser prefers it). Lets a headless
    /// run fetch the rebuilt image without the GUI Settings button.
    @MainActor func installBrowserImageIfRequested() {
        guard ProcessInfo.processInfo.environment["BROMURE_INSTALL_BROWSER_IMAGE"] != nil else { return }
        Task { @MainActor in
            print("[browser-image] install starting…")
            let ok = await BrowserImageInstaller.shared.install()
            print("[browser-image] install \(ok ? "DONE" : "FAILED: \(BrowserImageInstaller.shared.lastError ?? "?")")")
        }
    }

    var accountKeySyncTimer: Timer?
    var accountKeysObserver: NSObjectProtocol?

    /// The (key, login) last published to bromure.io. We re-upload ONLY when it
    /// actually changes: an unconditional upload on every sync pokes the control
    /// plane, which broadcasts a `keysChanged` back to us, which triggers the
    /// next sync — a self-sustaining storm. Uploading once (then only on change)
    /// breaks that loop at the source; the 180 s timer still re-publishes.
    var lastUploadedSSHKey: String?

    var lastUploadedSSHUser: String?
    /// `encodedRows`' memo, per list.
    let encodedRowMemo = EncodedRowMemo()

    /// Host actions for the macOS system chords the guest bounces back while the
    /// VM holds keyboard focus — ⌘Q, ⌘H, and the ⇧⌘Q (log out) / ⌃⌘Q (lock
    /// screen) shortcuts. The VZ view forwards these to the guest
    /// (capturesSystemKeys only frees WindowServer hotkeys like ⌘Tab, not app /
    /// loginwindow key-equivalents), where they'd be swallowed; Openbox grabs
    /// them (see Profile.swift's rc.xml) and `bromure-hostkey` bounces the bare
    /// token here. Returns true when `key` was a system chord (fully handled).
    /// Per-chord timestamp feeding the leading-edge guard below.
    var lastSystemChordAt: [String: Date] = [:]

    /// True from the moment ⌘Q starts the quit flow until the app actually
    /// exits (or the user cancels). The quit confirmation blocks the main
    /// thread in `runModal`, during which a stranded-keyUp autorepeat can queue
    /// more `q` bounces; without this, every one re-enters `NSApp.terminate`
    /// after the dialog closes and preempts the drain, so the app never quits.
    var quitRequested = false

    /// Where the quit flow stands (see QuitFlow.Phase).
    var quitPhase: QuitFlow.Phase = .idle

    /// Set once the user has confirmed (or nothing needed confirming) before
    /// `NSApp.terminate`. applicationShouldTerminate uses it and doesn't ask a
    /// second time.
    var quitPreconfirmed = false

    /// The confirmation on screen, so a repeated Quit brings it forward.
    var quitAlert: NSAlert?
    /// Bumped per `.terminateLater`, so a stale watchdog never answers a later quit.
    var terminateGeneration: UInt = 0
    /// True between returning `.terminateLater` and replying.
    var terminateReplyPending = false

    /// The quit confirmation's restore checkbox: what to bring back at the
    /// next start (nil: nothing), and whether the user was asked at all.
    var restorePlanAtQuit: LaunchRestorePlan?

    var restoreDecidedAtQuit = false

    /// Wired to the "Rebuild Base Image…" menu item. Confirms, then
    /// runs `init --force` from inside the GUI — same flow as the
    /// first-time setup, but proactive.
    var traceInspectorWindow: NSWindow?

    var inferenceMetricsWindow: NSWindow?
    var credentialApprovalsWindow: NSWindow?
    var enrollmentWindow: NSWindow?
    var preferencesWindow: NSWindow?
    var remoteAccessWindow: NSWindow?
    var securityTimelineWindow: NSWindow?
    /// The machine the Security window shows (the window in front at open).
    let securityWindowScope = SecurityWindowScope()
    var inferenceLogWindow: NSWindow?

    /// Session → room for sessions on attached machines. This host decides
    /// them — a machine's own word isn't taken (it could put itself in any
    /// room) — and stamps them on what it reads from the machine.
    lazy var machineSessionRooms: [UUID: UUID] = {
        guard let data = try? Data(contentsOf: machineSessionRoomsURL),
              let d = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: d.compactMap { k, v in
            UUID(uuidString: k).flatMap { key in UUID(uuidString: v).map { (key, $0) } }
        })
    }()

    /// Standalone windows onto individual automation runs — the kanban
    /// board's card-click target (live terminal while running, transcript
    /// after).
    private(set) lazy var automationRunWindows = AutomationRunWindowManager(
        context: AutomationRunWindowManager.Context(
            store: { [weak self] in self?.scheduledAutomationStore },
            profile: { [weak self] id in self?.profile(for: id) },
            tabsModel: { [weak self] id in self?.pane(for: id)?.model },
            accentHex: { [weak self] id in
                self?.profile(for: id)?.color.hexInUI ?? "#888888"
            }))

    /// Native planning-conversation windows (the Plan card's click target).
    private(set) lazy var planSessionWindows = PlanSessionWindowManager(
        context: PlanSessionWindowManager.Context(
            store: { [weak self] in self?.codingTaskStore },
            fetchTranscript: { [weak self] task in
                await self?.fetchLivePlanTranscript(task)
            },
            send: { [weak self] profileID, branch, text in
                await self?.codingTaskEngine.typeIntoSession(
                    profileID: profileID, branch: branch, text: text) ?? false
            },
            sendKeys: { [weak self] profileID, branch, keys in
                await self?.codingTaskEngine.answerInSession(
                    profileID: profileID, branch: branch, keys: keys) ?? false
            },
            openTerminal: { [weak self] task in
                guard let self, let slug = task.branchSlug else { return }
                // Planning boots the VM detached, so the session may have no
                // window yet — attach one first, then land on the tab.
                if let profile = self.profile(for: task.profileID) {
                    self.launch(profile)
                }
                self.unifiedWindow?.focusWorktreeTab(
                    profileID: task.profileID, slug: slug)
            },
            accentHex: { [weak self] id in
                self?.profile(for: id)?.color.hexInUI ?? "#888888"
            },
            workspaceName: { [weak self] id in
                self?.profile(for: id)?.name ?? ""
            },
            liveBranch: { [weak self] task in
                await self?.codingTaskEngine.liveBranchResolved(of: task)
            },
            liveItems: { [weak self] task in
                guard let self, let slug = task.branchSlug,
                      let s = self.planStreamHub.session(
                          profileID: task.profileID, branch: "wt/" + slug)
                else { return nil }
                return s.items
            },
            sendAnswers: { [weak self] task, answers in
                guard let self, let slug = task.branchSlug,
                      let s = self.planStreamHub.session(
                          profileID: task.profileID, branch: "wt/" + slug),
                      s.ended == nil, let qid = s.pendingQID,
                      let bridge = self.planEventBridges[task.profileID]
                else { return false }
                // Taken while it's written; given back if the write fails.
                return await s.deliverAnswer(qid: qid) {
                    await bridge.deliver(branch: "wt/" + slug, .answer(qid: qid, answers: answers))
                }
            },
            sendUser: { [weak self] task, text in
                guard let self, let slug = task.branchSlug,
                      self.planStreamHub.isLive(profileID: task.profileID,
                                                branch: "wt/" + slug),
                      let bridge = self.planEventBridges[task.profileID]
                else { return nil }   // not streaming → tmux typing path
                return await bridge.deliver(branch: "wt/" + slug, .user(text))
            }))

    /// Finished-task transcript windows (Done cards) — the transcript is
    /// read on demand from the workspace's persistent home: over vsock
    /// when the workspace runs, straight out of the home.img ext4 image
    /// when it's off.
    private(set) lazy var taskTranscriptWindows = TaskTranscriptWindowManager(
        context: TaskTranscriptWindowManager.Context(
            store: { [weak self] in self?.codingTaskStore },
            fetch: { [weak self] task in
                await self?.fetchTaskTranscriptRaw(task)
            },
            workspaceName: { [weak self] id in
                self?.profile(for: id)?.name ?? ""
            },
            accentHex: { [weak self] id in
                self?.profile(for: id)?.color.hexInUI ?? "#888888"
            }))

    /// Every branch on a machine, and the ones nobody looks after.
    private(set) lazy var branchesWindows = BranchesWindowManager(
        context: BranchesWindowManager.Context(
            machineName: { [weak self] id in
                self?.profile(for: id)?.name ?? self?.attachedMachines[id]?.name ?? ""
            },
            list: { [weak self] id in
                // A native machine lists its worktrees with the same script.
                if let m = self?.attachedMachines[id] {
                    guard let out = try? await m.hostExec(WorktreeEntry.guestCommand, timeout: 30) else { return nil }
                    return WorktreeEntry.parse(out)
                }
                return await self?.agentSessionEngine.listWorktrees(profileID: id)
            },
            sessions: { [weak self] in self?.allSessionRecords ?? [] },
            openSession: { [weak self] pid, entry, tool in
                guard let self else { return }
                if let m = self.attachedMachines[pid] {
                    Task { @MainActor [weak self] in
                        let r = await m.hostControl("POST", "/agent-sessions/worktree-open", [
                            "profile": pid.uuidString, "dir": entry.dir, "branch": entry.branch,
                            "parent": entry.parent, "root": entry.root, "display": entry.display,
                            "tool": tool.rawValue])
                        guard let self, let id = (r?.json["id"] as? String).flatMap(UUID.init(uuidString:)) else { return }
                        for _ in 0..<20 where self.sessionRecord(id) == nil {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        self.ensureUnifiedWindow().selectSession(id)
                    }
                    return
                }
                let id = self.agentSessionEngine.openBranchSession(profileID: pid, entry: entry, tool: tool)
                self.ensureUnifiedWindow().selectSession(id)
            },
            selectSession: { [weak self] id in
                guard let self else { return }
                let w = self.ensureUnifiedWindow()
                w.selectSession(id)
                w.makeKeyAndOrderFront(nil)
            },
            review: { [weak self] id in self?.sessionReviews.open(sessionID: id) },
            discard: { [weak self] pid, entry, s in
                if let m = self?.attachedMachines[pid] {
                    var body: [String: Any] = ["profile": pid.uuidString, "root": entry.root, "branch": entry.branch]
                    if let s { body["session"] = s.id.uuidString }
                    Task { _ = await m.hostControl("POST", "/agent-sessions/worktree-discard", body) }
                    return
                }
                self?.agentSessionEngine.discardWorktree(profileID: pid, entry: entry, session: s?.id)
            },
            defaultTool: { [weak self] id in
                self?.profile(for: id)?.tool ?? self?.attachedMachines[id]?.profile.tool ?? .claude
            }))

    /// Review windows for sessions: their changes, comments for the agent.
    private(set) lazy var sessionReviews = SessionReviewWindowManager(
        context: SessionReviewWindowManager.Context(
            session: { [weak self] id in self?.sessionRecord(id) },
            fetch: { [weak self] id, base, focus in await self?.agentSessionEngine.fetchReview(id, base: base, focusFiles: focus) },
            // A native session's record is its Mac's (the mirror here is
            // rewritten every poll): the comments are kept there.
            addComment: { [weak self] id, text, file, line in
                var body: [String: Any] = ["op": "add", "text": text]
                if let file { body["file"] = file }
                if let line { body["line"] = line }
                if self?.machineReview(id, body, { s in
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { s.reviewComments = (s.reviewComments ?? []) + [ReviewComment(text: t, file: file, line: line)] }
                }) == true { return }
                self?.agentSessionEngine.addReviewComment(id, text: text, file: file, line: line)
            },
            removeComment: { [weak self] id, cid in
                if self?.machineReview(id, ["op": "remove", "comment": cid.uuidString], { s in
                    s.reviewComments?.removeAll { $0.id == cid }
                }) == true { return }
                self?.agentSessionEngine.removeReviewComment(id, commentID: cid)
            },
            setViewed: { [weak self] id, path, fp in
                var body: [String: Any] = ["op": "viewed", "path": path]
                if let fp { body["fingerprint"] = fp }
                if self?.machineReview(id, body, { s in
                    var v = s.reviewViewed ?? [:]
                    v[path] = fp
                    s.reviewViewed = v.isEmpty ? nil : v
                }) == true { return }
                self?.agentSessionEngine.setReviewViewed(id, path: path, fingerprint: fp)
            },
            send: { [weak self] id in
                guard let self else { return }
                if let m = self.machine(forSession: id) {
                    let drafts = (m.sessionStore.session(id)?.reviewComments ?? []).filter { $0.sentAt == nil }
                    guard !drafts.isEmpty else { return }
                    _ = self.machineReview(id, ["op": "send"], { s in
                        let now = Date(), ids = Set(drafts.map(\.id))
                        s.reviewComments = s.reviewComments?.map { c in
                            var c = c
                            if ids.contains(c.id) { c.sentAt = now }
                            return c
                        }
                    })
                    return
                }
                self.agentSessionEngine.sendReview(id)
            },
            actions: { [weak self] in self?.unifiedWindow?.stageActions ?? SessionStageActions() },
            accentHex: { [weak self] id in self?.profile(for: id)?.color.hexInUI ?? "#888888" },
            workspaceName: { [weak self] id in self?.profile(for: id)?.name ?? "" }))

    /// Review windows for the coding board's Testing cards.
    private(set) lazy var taskReviewWindows = TaskReviewWindowManager(
        context: TaskReviewWindowManager.Context(
            store: { [weak self] in self?.codingTaskStore },
            fetchReview: { [weak self] task, base in
                await self?.fetchTaskReview(task, base: base)
            },
            fetchSummary: { [weak self] task, target in
                guard let self, let branch = task.branch,
                      let root = task.rootRepo ?? task.worktreeDir else { return nil }
                let cmd = TaskReviewSummary.command(root: root, worktreeDir: task.worktreeDir,
                                                    branch: branch, target: target)
                guard let out = try? await self.guestExec(profileID: task.profileID, command: cmd, timeout: 20)
                else { return nil }
                return TaskReviewSummary.parse(out)
            },
            fetchFinalReport: { [weak self] task in
                guard let self, let text = await self.fetchTaskTranscriptRaw(task) else { return nil }
                return TaskReviewSummary.finalReport(fromTranscript: text, agent: task.tool.rawValue)
            },
            openTerminal: { [weak self] task in
                guard let self else { return }
                if let a = task.assignment, a.kind == .session {
                    self.unifiedWindow?.selectSession(a.id)
                    return
                }
                guard let slug = task.branchSlug else { return }
                self.unifiedWindow?.focusWorktreeTab(
                    profileID: task.profileID, slug: slug)
            },
            openTranscript: { [weak self] task in
                self?.taskTranscriptWindows.open(taskID: task.id)
            },
            accentHex: { [weak self] id in
                self?.profile(for: id)?.color.hexInUI ?? "#888888"
            },
            workspaceName: { [weak self] id in
                self?.profile(for: id)?.name ?? ""
            },
            finishPreference: { [weak self] task in
                TaskFinish.resolve(task: task.finish,
                                   workspace: self?.profile(for: task.profileID)?.taskFinish,
                                   app: TaskFinish.appDefault)
            },
            sendBack: { [weak self] taskID in
                guard let self else { return }
                Task { @MainActor in await self.codingTaskEngine.sendBack(taskID) }
            },
            land: { [weak self] taskID, mode, target, keep, push in
                self?.codingTaskEngine.land(taskID, mode: mode, target: target, keepBranch: keep, push: push)
            },
            retryLanding: { [weak self] in self?.codingTaskEngine.retryLanding($0) },
            cancelLanding: { [weak self] in self?.codingTaskEngine.cancelLanding($0) },
            markDone: { [weak self] taskID in
                self?.codingTaskEngine.markDone(taskID)
            },
            markMerged: { [weak self] in self?.codingTaskEngine.markMerged($0) },
            discard: { [weak self] in self?.codingTaskEngine.closeWithoutMerge($0) },
            fetchBranches: { [weak self] task in
                await self?.fetchTaskBranches(task) ?? []
            },
            setCodeChanges: { [weak self] id, n in
                self?.codingTaskStore.mutate(id) { if $0.codeChanges != n { $0.codeChanges = n } }
            },
            addComment: { [weak self] taskID, text, file, line in
                self?.codingTaskStore.mutate(taskID) {
                    $0.comments.append(ReviewComment(text: text, file: file, line: line))
                }
            },
            removeComment: { [weak self] taskID, cid in
                self?.codingTaskStore.mutate(taskID) { t in t.comments.removeAll { $0.id == cid && $0.sentAt == nil } }
            },
            setViewed: { [weak self] taskID, path, fp in
                self?.codingTaskStore.mutate(taskID) { t in
                    var v = t.reviewViewed ?? [:]
                    v[path] = fp
                    t.reviewViewed = v.isEmpty ? nil : v
                }
            },
            relocate: { [weak self] task in
                await self?.taskDispatcher.relocateDelivery(task.id) ?? false
            }))

    /// An open "Wipe and Launch" question, per workspace, and how to take it
    /// down: a clear answers it.
    var compromiseQuestionDismissers: [UUID: () -> Void] = [:]

    /// Workspaces with a compromise alert up. The swap-time detector can
    /// fire many times back-to-back (one per outbound request the VM
    /// attempts); without this we'd stack alerts behind each other instead
    /// of letting the user act once. Per workspace: another workspace's
    /// open alert must not swallow this one's (its VM would never pause).
    var compromiseAlertsActive: Set<Profile.ID> = []
}


/// One MCP OAuth refresh's result, handed from the refreshing task to the
/// thread waiting on it. `collect` (the waiter, after its wait) takes it if
/// it's there; a `deliver` after that is late, and the task keeps it itself.
final class MCPRefreshBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: MCPOAuthState?
    private var collected = false

    /// Returns true when the waiter already gave up (the result is late).
    func deliver(_ r: MCPOAuthState?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if collected { return true }
        result = r
        return false
    }

    func collect() -> MCPOAuthState? {
        lock.lock(); defer { lock.unlock() }
        collected = true
        return result
    }
}

/// Big-endian uint32 → Data. Wire-format helper used in the OpenSSH
/// public-key blob.
func uint32be(_ v: UInt32) -> Data {
    var be = v.bigEndian
    return Data(bytes: &be, count: 4)
}

// MARK: - shared

func makeImageManager(storageDir: URL? = nil) throws -> UbuntuImageManager {
    let dir = try locateSetupDir()
    return UbuntuImageManager(storageDir: storageDir, setupDir: dir)
}

/// Locate the vm-setup directory (containing setup.sh) shipped in the SPM
/// resource bundle. `acResourceBundle` handles both the .app layout
/// (Contents/Resources/) and the `swift run` layout.
func locateSetupDir() throws -> URL {
    if let url = acResourceBundle.url(forResource: "vm-setup", withExtension: nil) {
        return url
    }
    throw ValidationError("vm-setup directory not found in resource bundle")
}
