import ACLinux
import ArgumentParser
import Foundation

/// `connector`: the messaging connector, which lets its user talk to the
/// Switchboard from Signal, WhatsApp or Slack (macOS: its Messaging
/// Connector window; a server has none).
// @port-skip linux-only: macOS's connector window as a CLI
struct Connector: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Chat with the Switchboard from Signal, WhatsApp or Slack (beta).",
        discussion: """
            The connector is a small VM of its own on this server; your messaging keys and tokens live on it \
            and nowhere else. Whoever you connect can talk to the Switchboard, which can act on your sessions: \
            Bromure only ever answers you. Start with `connector create`, then `connector signal`, `whatsapp` or `slack`.
            """,
        subcommands: [Status.self, Create.self, Start.self, Stop.self, Autostart.self, Signal.self, WhatsApp.self,
                      Slack.self, Test.self, Disconnect.self, Rm.self],
        defaultSubcommand: Status.self)

    // @port-skip linux-only: CLI plumbing
    static func post(_ action: String, _ fields: [String: JSONValue] = [:]) throws -> JSONValue {
        let r = try client().request("POST", "/connector", body: .object(fields.merging(["action": .string(action)]) { _, b in b }))
        try check(r, "connector")
        return r.json
    }

    // @port-skip linux-only: CLI plumbing
    static func status() throws -> JSONValue {
        let r = try client().request("GET", "/connector")
        try check(r, "connector")
        return r.json
    }

    /// Before asking or waiting for anything: the connector is up.
    // @port-skip linux-only: CLI plumbing (macOS: its window's Connect button is off until then)
    static func requireRunning() throws {
        let st = try status()
        guard st["phase"]?.stringValue == "running" else {
            throw CLIError("the connector isn't running: `bromure-ac connector \(st["exists"] == .bool(true) ? "start" : "create")`")
        }
    }

    // @port-skip linux-only: CLI plumbing
    static func ask(_ prompt: String, secret: Bool = false) throws -> String {
        print(prompt, terminator: " ")
        fflush(nil)
        let line = Account.readSecretLine(echo: !secret) ?? ""
        if secret { print() }
        guard !line.isEmpty else { throw CLIError("nothing typed") }
        return line
    }

    // @port-skip linux-only: CLI plumbing
    static func number(_ s: String, _ option: String) throws -> String {
        guard let n = ACLinux.Daemon.e164(s) else {
            throw ValidationError("\(option) takes a phone number in international format (+15551234567)")
        }
        return n
    }

    /// Follow a start to its end, a line per step.
    // @port-skip linux-only: CLI plumbing
    static func follow() async throws {
        var last = ""
        while true {
            let st = try status()
            let phase = st["phase"]?.stringValue ?? "", step = st["step"]?.stringValue ?? ""
            if phase == "running" { print("The connector is running."); return }
            if phase == "error" || phase == "stopped" || st["exists"] != .bool(true) {
                let why = st["message"]?.stringValue ?? ""
                throw CLIError("the connector didn't start" + (why.isEmpty ? "" : ": \(why)"))
            }
            if !step.isEmpty, step != last { print(step + "…"); last = step }
            fflush(nil)     // shown before the wait, down a pipe too
            try await Task.sleep(for: .seconds(2))
        }
    }

    /// Ask `action` every 3 s until the link went through on the phone.
    // @port-skip linux-only: CLI plumbing (macOS: the setup sheets' startLink loops)
    static func awaitLink(_ action: String, _ fields: [String: JSONValue] = [:], tries: Int) async throws {
        for _ in 0..<tries {
            fflush(nil)     // shown before the wait, down a pipe too
            try await Task.sleep(for: .seconds(3))
            if try post(action, fields)["connected"] == .bool(true) { return }
        }
        throw CLIError("the link wasn't completed: run the command again for a new code")
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the connector and what's connected.")
        @Flag(help: "JSON output.") var json = false
        @Flag(help: "Its log too.") var log = false
        // @port-skip linux-only: CLI
        func run() async throws {
            let st = try Connector.status()
            if json { print(st.jsonText); return }
            guard st["exists"] == .bool(true) else { print("no connector (bromure-ac connector create)"); return }
            let detail = [st["step"]?.stringValue, st["message"]?.stringValue].compactMap { $0 }.filter { !$0.isEmpty }
            print("connector: \(st["phase"]?.stringValue ?? "?")" + (detail.isEmpty ? "" : " (\(detail.joined(separator: "; ")))")
                  + (st["autoStart"] == .bool(true) ? "" : ", not started with the daemon"))
            var channels: [String: JSONValue] = [:]
            if case .array(let list)? = st["channels"] { for c in list { channels[c["kind"]?.stringValue ?? ""] = c } }
            for (kind, name, own) in [("signal", "Signal", "Note to Self"), ("whatsapp", "WhatsApp", "Message yourself"), ("slack", "Slack", "")] {
                guard let c = channels[kind] else { print("  \(name): not connected"); continue }
                let account = c["account"]?.stringValue ?? "", workspace = c["workspace"]?.stringValue ?? ""
                if kind == "slack" {
                    print("  \(name): " + (c["connected"] == .bool(true) ? "direct messages with the Bromure app" : "set up, not paired (bromure-ac connector slack --pair)")
                          + (workspace.isEmpty ? "" : " in \(workspace)"))
                } else {
                    print("  \(name): " + (c["mode"]?.stringValue == "linked" ? "you chat in “\(own)”" : "Bromure is a contact, \(account)"))
                }
            }
            if log, case .array(let lines)? = st["log"] { for l in lines { print(l.stringValue ?? "") } }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Make the connector's VM and start it.")
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("create")
            try await Connector.follow()
            print("Connect a service: bromure-ac connector signal | whatsapp | slack")
        }
    }

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start the connector.")
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("start")
            try await Connector.follow()
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop the connector (what's connected is kept).")
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("stop")
            print("Stopped.")
        }
    }

    struct Autostart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Whether the connector starts with the daemon.")
        @Flag(inversion: .prefixedNo, help: "Start it with the daemon.") var enable = true
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("autostart", ["on": .bool(enable)])
            print(enable ? "The connector starts with the daemon." : "The connector no longer starts with the daemon.")
        }
    }

    struct Signal: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Connect Signal: your own “Note to Self” chat, or a number of Bromure's own (--number and --me).",
            discussion: "In “Note to Self” replies don't notify you. With a spare number that can receive one text or call, Bromure is a contact whose replies do.")
        @Option(help: "Bromure's number: the spare one.") var number: String?
        @Option(help: "Your own number, the only one Bromure answers.") var me: String?
        @Flag(help: "Get the code by a voice call (Signal wants a text tried first).") var voice = false
        @Option(help: "The signalcaptcha://… link, when Signal asks for one.") var captcha: String?
        // @port-skip linux-only: CLI
        func validate() throws {
            guard (number == nil) == (me == nil) else { throw ValidationError("--number and --me go together") }
            if number == nil, voice || captcha != nil { throw ValidationError("--voice and --captcha go with --number") }
        }
        // @port-skip linux-only: CLI (macOS: SignalSetupView's steps)
        func run() async throws {
            if let number, let me {
                let bot = try Connector.number(number, "--number"), user = try Connector.number(me, "--me")
                var fields: [String: JSONValue] = ["action": "signal-register", "number": .string(bot), "voice": .bool(voice)]
                if let captcha { fields["captcha"] = .string(captcha) }
                let r = try client().request("POST", "/connector", body: .object(fields))
                if r.json["captchaRequired"] == .bool(true) {
                    throw CLIError("""
                        Signal wants proof you're a person. Open https://signalcaptchas.org/registration/generate.html, solve it, \
                        right-click “Open Signal” and copy the link, then run this again with --captcha '<the link>'.
                        """)
                }
                try check(r, "connector signal")
                print(voice ? "Signal is calling \(bot): the code is read out." : "Signal sent a code to \(bot) by text. None after a minute? Run this again with --voice.")
                let code = try Connector.ask("Code:")
                _ = try Connector.post("signal-verify", ["number": .string(bot), "code": .string(code), "user": .string(user)])
                print("Signal is connected: write to \(bot) from \(user).")
                return
            }
            try Connector.requireRunning()
            print("Starting Signal (the first time takes a few minutes)…")
            let uri = try Connector.post("signal-link")["uri"]?.stringValue ?? ""
            // Without a terminal there is nothing to scan: the link, for a QR maker.
            if isatty(STDOUT_FILENO) == 1, let qr = TerminalQR.lines(uri) { print(qr.joined(separator: "\n")) } else { print(uri) }
            print("On your phone: Signal › Settings › Linked devices › Link new device, then scan this code.")
            try await Connector.awaitLink("signal-finish", tries: 100)
            print("Signal is connected: write to Bromure in “Note to Self”.")
        }
    }

    struct WhatsApp: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "whatsapp",
            abstract: "Connect WhatsApp: your own “Message yourself” chat, or an account of Bromure's own (--me).",
            discussion: "WhatsApp doesn't officially support this kind of link, and may disconnect it.")
        @Argument(help: "The number of the WhatsApp account to link.") var phone: String
        @Option(help: "That account is Bromure's own: your number, the only one it answers.") var me: String?
        // @port-skip linux-only: CLI (macOS: WhatsAppSetupView's steps, by pairing code)
        func run() async throws {
            let account = try Connector.number(phone, "the account")
            let user = try me.map { try Connector.number($0, "--me") }
            try Connector.requireRunning()
            print("Starting WhatsApp (the first time takes a few minutes)…")
            let code = try Connector.post("whatsapp-pair", ["phone": .string(account)])["code"]?.stringValue ?? ""
            print("\n    \(code)\n")
            print("On the phone with \(account): WhatsApp › Settings › Linked devices › Link a device › Link with phone number instead, and type this code.")
            try await Connector.awaitLink("whatsapp-finish", user.map { ["user": .string($0)] } ?? [:], tries: 200)
            print(user.map { "WhatsApp is connected: write to \(account) from \($0)." }
                  ?? "WhatsApp is connected: write to Bromure in “Message yourself”.")
        }
    }

    struct Slack: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Connect Slack, through an app you create in your workspace (direct messages only).")
        @Flag(help: "Only pair your Slack account: the app is set up already.") var pair = false
        // @port-skip linux-only: CLI (macOS: SlackSetupView's steps)
        func run() async throws {
            if !pair {
                try Connector.requireRunning()
                print("""
                    1. Open this page, pick your workspace and click Create:

                    \(await slackCreateAppLink())

                    2. Install App › Install to Workspace, and allow (an admin may have to approve it).
                    3. Paste the app's two tokens here; they go to the connector and aren't kept elsewhere.

                    """)
                let bot = try Connector.ask("OAuth & Permissions › Bot User OAuth Token (xoxb-…):", secret: true)
                let app = try Connector.ask("Basic Information › App-Level Tokens, with connections:write (xapp-…):", secret: true)
                let r = try Connector.post("slack-setup", ["bot": .string(bot), "app": .string(app)])
                let workspace = r["workspace"]?.stringValue ?? ""
                print("The app is set up" + (workspace.isEmpty ? "." : " in \(workspace)."))
            }
            let code = try Connector.post("slack-pair")["code"]?.stringValue ?? ""
            print("In Slack, send this code to the Bromure app in a direct message (good for 10 minutes): \(code)")
            print("Whoever sends it becomes the only person Bromure answers on Slack: send it yourself, and don't share it.")
            let deadline = Date().addingTimeInterval(600)
            fflush(nil)
            while Date() < deadline {
                try await Task.sleep(for: .seconds(2))
                let st = try Connector.status()
                if st["slackPairing"]?.stringValue == "aborted" {
                    throw CLIError("""
                        pairing was stopped: several wrong codes were sent to the app. If that wasn't you, someone else in your \
                        workspace is trying. `bromure-ac connector slack --pair` gives a new code.
                        """)
                }
                if case .array(let list)? = st["channels"],
                   list.contains(where: { $0["kind"]?.stringValue == "slack" && $0["connected"] == .bool(true) }) {
                    print("Slack is connected: it answers your account only.")
                    return
                }
            }
            throw CLIError("the code expired: `bromure-ac connector slack --pair` gives a new one")
        }
    }

    struct Test: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Send yourself a test message.")
        @Argument(help: "signal, whatsapp or slack.") var channel: String
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("send", ["channel": .string(channel),
                                            "text": "Hi, I'm your Bromure Switchboard. Ask me what's going on."])
            print("Sent: check your phone.")
        }
    }

    struct Disconnect: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Disconnect a service: Bromure won't hear from you on it until you connect it again.")
        @Argument(help: "signal, whatsapp or slack.") var channel: String
        // @port-skip linux-only: CLI
        func run() async throws {
            _ = try Connector.post("disconnect", ["channel": .string(channel)])
            switch channel {
            case "signal": print("Disconnected. If it was linked to your account, remove the device in Signal › Linked devices too.")
            case "slack": print("Disconnected. The app stays in your workspace until you remove it there.")
            default: print("Disconnected.")
            }
        }
    }

    struct Rm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete the connector, and the accounts linked on it.")
        @Flag(name: .long, help: "Skip the confirmation prompt.") var force = false
        // @port-skip linux-only: CLI (macOS: ConnectorWindowController.confirmDelete)
        func run() async throws {
            guard try Connector.status()["exists"] == .bool(true) else { print("no connector"); return }
            if !force {
                print("Delete the connector and its linked accounts? [y/N]:", terminator: " ")
                fflush(nil)
                let a = readLine()?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                guard a == "y" || a == "yes" else { throw ValidationError("aborted") }
            }
            _ = try Connector.post("delete")
            print("Deleted.")
        }
    }
}
