import ACLinux
import ArgumentParser
import CACLinuxShims
import Foundation
import SandboxEngine

// bromure-ac on Linux: the headless daemon and the CLI that talks to it over
// $XDG_RUNTIME_DIR/bromure-ac/control.sock (macOS: the app + its control.sock).

// @port-skip linux-only: Linux CLI root (macOS: BromureAC's ParsableCommand)
@main
struct BromureAC: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bromure-ac", abstract: "Bromure Agentic Coding, headless Linux host.",
        subcommands: [Daemon.self, VM.self, Workspaces.self, Trace.self, Image.self, Remote.self, Account.self, Cloud.self,
                      Gateway.self, LANHelperCommand.self, Admin.self, SSHKey.self, StopPost.self, RemoteMenuEntry.command, Mcp.self,
                      ModelCommand.self, Connector.self])

    // partial: SIGPIPE is ignored in Daemon.run; no hidden __pii-scan/__squelch/__shot-* hooks; no BROMURE_AC_REMOTE_HOST (the CLI through a fat-client tunnel: the Mac is the client)
    // @port BromureAC.static main() h=ec8d38fcfa574e18 @419a8ef59
    // partial: Linux's own command tree (daemon/vm/workspaces/trace/image/remote/account/cloud/admin…); no argv0 bromure-cli split; none of the fat-client client commands (__fatclient-proxy among them)
    // @port BromureAC.static var configuration h=d29a9944d3904059 @419a8ef59
    static func main() async {
        // Hidden verification hooks, before parsing (macOS's main too).
        if HiddenHooks.run(Array(CommandLine.arguments.dropFirst())) { return }
        CLICommandsEntry.workspacesGroup = Workspaces.self
        await dispatch(Array(CommandLine.arguments.dropFirst()))
    }

    /// AsyncParsableCommand.main, but a ValidationError a command throws
    /// while it runs (the shared commands report a daemon's refusal that
    /// way) is a failure, not a usage mistake: `Error: …` and exit 1, no
    /// usage text. Parsing and validate() keep ArgumentParser's handling.
    // @port-skip linux-only: CLI plumbing
    static func dispatch(_ arguments: [String]) async {
        var command: ParsableCommand
        do {
            command = try parseAsRoot(arguments)
        } catch {
            exit(withError: error)
        }
        do {
            if var async = command as? AsyncParsableCommand {
                try await async.run()
            } else {
                try command.run()
            }
        } catch let e as ValidationError {
            FileHandle.standardError.write(Data("Error: \(e.message)\n".utf8))
            Foundation.exit(1)
        } catch {
            exit(withError: error)
        }
    }
}

/// macOS's `workspaces` group (Profiles): the ported commands
/// (CLICommandsEntry) with this CLI's own run/kill/exec. `vm` stays this
/// CLI's VM group (macOS aliases `workspaces` as `vm`).
// @port-skip linux-only: macOS's Profiles group lists the structs directly
struct Workspaces: AsyncParsableCommand {
    static let configuration: CommandConfiguration = {
        let w = CLICommandsEntry.workspaces
        return CommandConfiguration(
            commandName: "workspaces",
            abstract: "Manage workspaces — list (live + off), boot, exec, and lifecycle.",
            subcommands: [w.list, w.create, w.edit, VM.Run.self, VM.Kill.self, w.reboot, VM.Exec.self, w.attach,
                          w.describe, w.remove, w.sshKeygen, w.ports, w.fsck, w.fusion],
            defaultSubcommand: w.ports)
    }()
}

/// macOS's `trace` group.
// @port-skip linux-only: macOS's Trace group lists the structs directly
struct Trace: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trace",
        abstract: "Inspect the MITM session traces (requests, token swaps, leaks).",
        subcommands: CLICommandsEntry.trace)
}

// @port-skip linux-only: the daemon entry point (macOS runs as an app)
struct Daemon: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run the daemon. On a multi-user server each user's runs as bromure-ac@<user>, started when they first use bromure-ac.")

    // partial: the systemd user service (not an NSApplication): the control socket (inherited from systemd) and SIGTERM/SIGINT/SIGHUP through DispatchSource to Daemon.shutdown (a SIGHUP ignored at the start, by nohup, stays ignored)
    // @port Run.run() h=9e6fb971a835c20c @d3ebbda2
    // @port ACAppDelegate.startControlSocket() h=20105dbaabcdf0eb @a6207770d
    // @port ACAppDelegate.installCleanupSignalHandlers() h=e9237a20c80659ef @1eac6cb2
    func run() async throws {
        // Before anything spawns threads that inherit the mask.
        _ = acl_unblock_term_signals()
        if let refusal = MultiUserAdmin.rootDaemonRefusal(euid: geteuid(), multiUser: FileManager.default.fileExists(atPath: MultiUserAdmin.socketDir),
                                              underSystemd: ProcessInfo.processInfo.environment["INVOCATION_ID"] != nil) {
            throw CLIError(refusal)
        }
        let config = DaemonConfig.fromEnvironment()
        // Multi-user: systemd's socket unit made the control socket (owner,
        // group and mode its own) and passes it as "control".
        let inherited = FDStore.take()["control"]?.first
        // A peer that closes mid-relay must end that relay, not the daemon:
        // every write to a socket whose peer is gone would SIGPIPE (macOS
        // sets SO_NOSIGPIPE per socket; Linux has no such option).
        signal(SIGPIPE, SIG_IGN)
        // One daemon per user: taken before it adopts a VM or binds a socket
        // (Finding CWE-362: a second one replaced the first's control socket).
        guard try SocketOwnership.claimDaemon(runtimeDir: config.runtimeDir, controlSocket: config.controlSocketPath,
                                              inherited: inherited != nil) else {
            throw CLIError("another bromure-ac daemon is already running for this user (\(config.runtimeDir))")
        }
        let daemon = try await ACLinux.Daemon.start(config)
        let server = try await ControlServer.start(path: config.controlSocketPath, inherited: inherited,
                                                   peers: config.controlPeers) { req in await daemon.handle(req) }
        FileHandle.standardError.write(Data("bromure-ac daemon: \(config.controlSocketPath)\n".utf8))
        _ = acl_sd_notify("READY=1\nSTATUS=serving \(config.controlSocketPath)")
        // SIGTERM (systemctl stop) / SIGINT / SIGHUP (the terminal it was
        // started from closed): stop the VMs and passt, then exit.
        // (A parent that spawned us with signals blocked still gets SIGKILL;
        // passt follows us then via the socketpair; the VMs wait for a next
        // daemon under systemd, or are ended by stop-post.)
        let stop = AsyncStream<Int32> { cont in
            for sig in [SIGTERM, SIGINT, SIGHUP] {
                let was = unsafeBitCast(signal(sig, SIG_IGN), to: Int.self)
                // `nohup bromure-ac daemon &`: meant to outlive its terminal.
                if sig == SIGHUP, was == unsafeBitCast(SIG_IGN, to: Int.self) { continue }
                let src = DispatchSource.makeSignalSource(signal: sig)
                src.setEventHandler { cont.yield(sig) }
                src.resume()
                Signals.keep(src)
            }
        }
        var it = stop.makeAsyncIterator()
        _ = await it.next()
        _ = acl_sd_notify("STOPPING=1")
        await server.close()
        await daemon.shutdown()
    }
}

/// The unit's ExecStopPost= (see ACLinux.StopPost).
// @port-skip linux-only: systemd stop-post entry
struct StopPost: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stop-post", abstract: "systemd ExecStopPost= helper.",
                                                    shouldDisplay: false)
    // @port-skip linux-only: systemd stop-post entry
    func run() async throws {
        FileHandle.standardError.write(Data((await ACLinux.StopPost.run() + "\n").utf8))
    }
}

// @port-skip linux-only: keeps signal sources alive
enum Signals {
    nonisolated(unsafe) static var sources: [any DispatchSourceSignal] = []
    // @port-skip linux-only: keeps signal sources alive
    static func keep(_ s: any DispatchSourceSignal) { sources.append(s) }
}

// @port-skip linux-only: Linux CLI group (macOS: `workspaces`, alias `vm`)
struct VM: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage VMs.", subcommands: [Run.self, Ls.self, Exec.self, Kill.self, Suspend.self, Resume.self,
                                                 Start.self, Rm.self, Routing.self])

    /// `vm routing cloud|local <vm>`: a running VM's LLM backend routing.
    struct Routing: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "routing", abstract: "Set LLM backend routing for a running VM: cloud | local.")
        @Argument(help: "cloud | local") var mode: String
        @Argument(help: "VM id or workspace name.") var vm: String
        // @port VMRouting.run() h=7bac4efeb5f39ece @5907a950
        func run() async throws {
            let m = mode.lowercased()
            guard ["cloud", "local"].contains(m) else { throw ValidationError("Mode must be 'cloud' or 'local'.") }
            let r = try client().request("POST", "/vms/\(ControlClient.encodeSegment(vm))/routing", body: ["mode": .string(m)])
            guard r.status == 200, r.json["ok"] == .bool(true) else {
                throw ValidationError(r.json["error"]?.stringValue ?? "Couldn't set routing for \(vm).")
            }
            print("Routing set to \(m) for \(vm).")
        }
    }
}

/// `model use <model> <vm>`: a running VM's active local model (an external
/// engine's on Linux: no built-in MLX engine, so no catalog/pull/rm).
// @port-skip linux-only: the Linux CLI's model group (macOS's Model, its MLX verbs out of scope)
struct ModelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "model", abstract: "Set the active local model of a running VM's workspace.", subcommands: [Use.self])

    struct Use: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "use", abstract: "Set the active local model for a running VM's workspace.")
        @Argument(help: "Model id.") var model: String
        @Argument(help: "VM id or workspace name.") var vm: String
        // @port ModelUse.run() h=e125dfa732c6a153 @5907a950
        func run() async throws {
            let r = try client().request("POST", "/vms/\(ControlClient.encodeSegment(vm))/model", body: ["modelID": .string(model)])
            guard r.status == 200, r.json["ok"] == .bool(true) else {
                throw ValidationError(r.json["error"]?.stringValue ?? "Couldn't set model for \(vm).")
            }
            print("Active model set to \(r.json["model"]?.stringValue ?? model) for \(vm).")
        }
    }
}

/// `bromure-ac mcp`: the MCP server (stdio) over this user's daemon
/// (MCPServer.swift, shared).
// @port-skip linux-only: the Linux CLI's front for the shared MCP command
struct Mcp: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp", abstract: "Run the AC MCP server for AI tool integration (stdio).")
    @Flag(name: .long, help: "Include debug tools (VM shell access, app state).") var debug = false
    @Option(name: .customLong("api-url"), help: "The daemon's API: unix:<socket> (default: this user's control socket) or http://host:port.")
    var apiURL: String?
    // @port-skip linux-only: see Mcp
    func run() throws {
        try LinuxMCP.run((debug ? ["--debug"] : []) + (apiURL.map { ["--api-url", $0] } ?? []))
    }
}

// @port-skip linux-only: CLI plumbing
func client() throws -> ControlClient {
    let config = DaemonConfig.fromEnvironment()
    let path = config.clientSocketPath
    let c = ControlClient(socketPath: path)
    if c.isAgentRunning() { return c }
    // Why not, in the words of where it was looked for.
    let user = getpwuid(getuid()).map { String(cString: $0.pointee.pw_name) } ?? "\(getuid())"
    if config.controlSocketOverride == nil, path != config.controlSocketPath {
        throw CLIError("your daemon (bromure-ac@\(user)) didn't answer on \(path): `systemctl status bromure-ac@\(user)` shows why.")
    }
    if config.controlSocketOverride == nil, FileManager.default.fileExists(atPath: MultiUserAdmin.socketDir) {
        throw CLIError("you aren't a Bromure user on this server (there's no \(DaemonConfig.multiUserSocketPath() ?? MultiUserAdmin.socketDir)): "
            + "an administrator adds you with `sudo bromure-ac admin add --existing \(user)`.")
    }
    throw CLIError("no bromure-ac daemon running at \(path) (start it: systemctl --user start bromure-ac, or bromure-ac daemon).")
}

/// A command that couldn't do its work (not a usage mistake): printed as
/// `Error: …`, exit 1, without the usage text a ValidationError brings.
// @port-skip linux-only: CLI plumbing
struct CLIError: Error, CustomStringConvertible {
    let description: String
    // @port-skip linux-only: CLI plumbing
    init(_ message: String) { description = message }
}

// @port-skip linux-only: CLI plumbing
func check(_ r: ControlClient.Response, _ what: String) throws {
    guard (200..<300).contains(r.status) else { throw ValidationError(r.json["error"]?.stringValue ?? "\(what) failed (\(r.status)).") }
}

extension VM {
    // @port-skip linux-only: the command's options (macOS: VMRun's, plus the Linux VM knobs --machine, --cpus, --home-gb)
    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start a workspace's VM — or create a throwaway one (docker-style) with --name/--tool (detached).")

        @Argument(help: "Workspace to start — id or name (see `vm ls`). Omit only to create a throwaway VM with --name/--tool.")
        var workspace: String?
        @Option(name: [.customShort("v"), .long],
                help: "Mount a host folder into the VM at ~/<basename>. Repeatable (max 8). e.g. -v ~/project")
        var volume: [String] = []
        @Option(help: "Name for an on-the-fly workspace (default: cli-XXXX).") var name: String?
        @Option(help: "Tool for an on-the-fly workspace: claude | codex | grok | kimi | omp.") var tool: String?
        @Option(help: "Auth mode for an on-the-fly workspace: token | subscription | bedrock | local.") var auth: String?
        @Option(name: .customLong("api-key"),
                help: "API key (for --auth token); '-' reads it from stdin. Default: $BROMURE_AC_API_KEY. On the command line, other users of this server can see it.")
        var apiKey: String?
        @Flag(help: "Delete the workspace + disk when the VM stops (ephemeral).") var rm = false
        @Option(help: "firecracker (the only backend; linux/firecracker/build.sh).") var machine = "firecracker"
        @Option(name: .customLong("memory-gb"), help: "RAM in GiB.") var memoryGB: Double?
        @Option(help: "vCPUs.") var cpus = 2
        @Option(name: .customLong("home-gb"), help: "Home image size in GiB (8-1024; default: the daemon's).") var homeGB: Int?
        @Flag(name: [.customShort("d"), .long],
              help: "Detached: boot and return without attaching your terminal (docker-style).")
        var detach = false

        // partial: detached (-d, or no terminal on stdin AND stdout: `ID=$(… vm run …)`) prints the bare id for scripts; --memory-gb may be fractional; no wait to set (the client reads until the daemon answers)
        // @port VMRun.run() h=5407c506ee34a9eb @54d5ba72a
        func run() async throws {
            var body: [String: JSONValue] = ["machine": .string(machine), "cpus": .number(Double(cpus)),
                                             "detach": true, "rm": .bool(rm)]
            if let workspace {
                body["profile"] = .string(workspace)                  // start an existing workspace
            } else if name != nil || tool != nil || auth != nil {    // create a throwaway on-the-fly
                if let name { body["name"] = .string(name) }
                if let tool = try validatedCLIChoice(tool, Profile.Tool.self, option: "--tool") { body["tool"] = .string(tool) }
                if let auth = try validatedCLIChoice(auth, Profile.AuthMode.self, option: "--auth") { body["auth"] = .string(auth) }
                let key = VMRunAPIKey.resolve(flag: apiKey, environment: ProcessInfo.processInfo.environment) {
                    String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)
                }
                if key.onCommandLine { FileHandle.standardError.write(Data((VMRunAPIKey.argvWarning + "\n").utf8)) }
                if let k = key.key { body["apiKey"] = .string(k) }
            } else {
                throw ValidationError("Specify a workspace to start (e.g. `vm run iptest2` — see `vm ls`), "
                                      + "or pass --name/--tool to create a throwaway one.")
            }
            if let memoryGB { body["memoryGB"] = .number(memoryGB) }
            if let homeGB { body["homeGB"] = .number(Double(homeGB)) }
            if !volume.isEmpty { body["mounts"] = .array(volume.map { .string(absoluteHostPath($0)) }) }
            let r = try client().request("POST", "/vms", body: .object(body))
            try check(r, "run")
            let id = r.json["id"]?.stringValue ?? ""
            // -d, or no terminal to hand over (piped/scripted) → boot-and-return.
            if detach || isatty(STDIN_FILENO) == 0 || isatty(STDOUT_FILENO) == 0 {
                print(id)
                return
            }
            // Default (docker-style): hand the terminal to the VM's tmux session,
            // once the guest agent has it up (on a fresh boot it isn't yet).
            let name = r.json["name"]?.stringValue ?? "?"
            FileHandle.standardError.write(Data(
                "Started VM \(name) (\(id.prefix(12))). Attaching… (Ctrl-b d to detach, leaves it running)\n".utf8))
            let c = try client()
            Self.waitForTmux(client: c, vm: id)
            try InteractiveExec.run(client: c, vm: id, command: "tmux attach -t bromure")
        }

        /// Poll the guest until its `bromure` tmux session exists (or give up):
        /// `tmux attach` to a missing session exits at once.
        // @port VMRun.static waitForTmux(client: ControlClient, vm: String) h=205c83e91401386d @dd6d27ed
        static func waitForTmux(client: ControlClient, vm: String) {
            for _ in 0..<100 {   // up to ~20s
                let resp = try? client.request(
                    "POST", "/vms/\(ControlClient.encodeSegment(vm))/exec",
                    body: ["command": "tmux has-session -t bromure", "timeout": 5])
                if resp?.status == 200, (resp?.json["exitCode"]?.numberValue ?? 1) == 0 { return }
                usleep(200_000)
            }
        }

    }

    // @port-skip linux-only: lists /vms (macOS's `ls` lists workspaces + VMs; no workspaces on Linux yet)
    struct Ls: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List VMs.")
        @Flag(help: "JSON output.") var json = false

        // @port-skip linux-only: lists /vms
        func run() async throws {
            let r = try client().request("GET", "/vms")
            try check(r, "ls")
            if json {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try enc.encode(r.json), as: UTF8.self))
                return
            }
            print("ID        NAME                 STATE      MACHINE  IP")
            if case .array(let vms) = r.json["vms"] ?? .null {
                for v in vms {
                    func s(_ k: String) -> String { v[k]?.stringValue ?? "-" }
                    print(s("shortId").padding(toLength: 10, withPad: " ", startingAt: 0)
                          + s("name").padding(toLength: 21, withPad: " ", startingAt: 0)
                          + s("state").padding(toLength: 11, withPad: " ", startingAt: 0)
                          + s("machine").padding(toLength: 9, withPad: " ", startingAt: 0) + s("ip"))
                }
            }
        }
    }

    // @port-skip linux-only: the type; run() carries the @port
    struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a command in a VM, after `--`. Use -it for an interactive shell.",
            discussion: """
            Examples:
              vm exec my-vm -- ls -la
              vm exec my-vm -it -- bash
            """)
        @Flag(name: [.customShort("i"), .long], help: "Interactive: keep stdin open.") var interactive = false
        @Flag(name: [.customShort("t"), .long], help: "Allocate a pseudo-tty.") var tty = false
        @Option(help: "Timeout in seconds (non-interactive only). Default 600.") var timeout = 600
        @Argument(help: "VM id or name.") var vm: String
        @Argument(parsing: .postTerminator, help: "Command and arguments. Omit (with -it) for an interactive shell.")
        var command: [String] = []

        /// Non-interactive: stdout/stderr echoed, exit status propagated.
        /// -i and/or -t: a pty session in the guest (InteractiveExec).
        // @port Exec.run() h=78c76b556399f4ba @94eb37f3
        func run() async throws {
            let c = try client()
            if interactive || tty {
                try InteractiveExec.run(client: c, vm: vm, command: command.joined(separator: " "))
                return
            }
            guard !command.isEmpty else { throw ValidationError("No command given (use -it for an interactive shell).") }
            let body: JSONValue = .object(["command": .string(command.joined(separator: " ")),
                                           "argv": .array(command.map { .string($0) }),
                                           "timeout": .number(Double(timeout))])
            let r = try c.request("POST", "/vms/\(ControlClient.encodeSegment(vm))/exec", body: body)
            try check(r, "exec")
            FileHandle.standardOutput.write(Data((r.json["stdout"]?.stringValue ?? "").utf8))
            FileHandle.standardError.write(Data((r.json["stderr"]?.stringValue ?? "").utf8))
            let code = Int32(r.json["exitCode"]?.numberValue ?? 0)
            if code != 0 { throw ExitCode(code) }
        }
    }

    // @port-skip linux-only: the type; run() carries the @port
    struct Kill: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop a VM (shut down, suspend with --suspend, or --force).")
        @Argument(help: "VM id or name.") var vm: String
        @Flag(help: "Suspend (save RAM to disk) instead of powering off.") var suspend = false
        @Flag(help: "Kill Firecracker at once instead of a guest shutdown (Linux).") var force = false

        // @port VMKill.run() h=f36d4145132d9df1 @94eb37f3
        func run() async throws {
            let action = suspend ? "suspend" : (force ? "kill" : "shutdown")
            let r = try client().request("DELETE", "/vms/\(ControlClient.encodeSegment(vm))",
                                         body: ["action": .string(action)])
            try check(r, "kill")
            print("\(suspend ? "Suspended" : "Stopped") \(vm).")
        }
    }

    // @port-skip linux-only: shorthand for `kill --suspend`
    struct Suspend: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Suspend a VM (save its RAM to disk; not available yet with Firecracker).")
        @Argument(help: "VM id or name.") var vm: String
        // @port-skip linux-only: shorthand for `kill --suspend`
        func run() async throws {
            let r = try client().request("DELETE", "/vms/\(ControlClient.encodeSegment(vm))", body: ["action": "suspend"])
            try check(r, "suspend")
            print("Suspended \(vm).")
        }
    }

    // @port-skip linux-only: explicit resume (macOS restores when the workspace starts again)
    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resume a suspended VM.")
        @Argument(help: "VM id or name.") var vm: String
        @Flag(name: .customLong("use-saved-state"),
              help: "Resume from saved state the daemon kept because it couldn't tell whether its shared folders are still the same ones.")
        var useSavedState = false
        // @port-skip linux-only: explicit resume
        func run() async throws {
            let r = try client().request("POST", "/vms/\(ControlClient.encodeSegment(vm))/resume",
                                         body: .object(useSavedState ? ["useSavedState": .bool(true)] : [:]))
            try check(r, "resume")
            print("Resumed \(vm).")
        }
    }

    // @port-skip linux-only: start a stopped VM (macOS starts the workspace)
    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start a stopped VM again (its disk and home are kept).")
        @Argument(help: "VM id or name.") var vm: String
        @Option(name: .customLong("home-gb"), help: "Grow the home image to this size in GiB first (it never shrinks).")
        var homeGB: Int?
        @Flag(name: .customLong("discard-saved-state"),
              help: "Boot fresh, dropping a suspended VM's saved state the daemon kept because it couldn't tell whether it still fits.")
        var discardSavedState = false
        @Flag(name: .customLong("use-saved-state"),
              help: "Resume from saved state the daemon kept because it couldn't tell whether its shared folders are still the same ones.")
        var useSavedState = false
        // @port-skip linux-only: start a stopped VM
        func run() async throws {
            var fields: [String: JSONValue] = homeGB.map { ["homeGB": .number(Double($0))] } ?? [:]
            if discardSavedState { fields["discardSavedState"] = .bool(true) }
            if useSavedState { fields["useSavedState"] = .bool(true) }
            let r = try client().request("POST", "/vms/\(ControlClient.encodeSegment(vm))/start", body: .object(fields))
            try check(r, "start")
            print("Started \(vm).")
        }
    }

    // @port-skip linux-only: remove a VM and its disks (macOS deletes the workspace)
    struct Rm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove a stopped or suspended VM with its disk, home and state.")
        @Argument(help: "VM id or name.") var vm: String
        // @port-skip linux-only: remove a VM
        func run() async throws {
            let r = try client().request("POST", "/vms/\(ControlClient.encodeSegment(vm))/remove")
            try check(r, "rm")
            print("Removed \(vm).")
        }
    }
}


// @port-skip linux-only: Linux CLI group for the guest image (macOS: the app's Rebuild Base Image)
struct Image: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Manage the guest image.", subcommands: [Install.self, Bake.self, Info.self, Verify.self, BakeBrowser.self])

    /// `image info`: macOS's `info`, the base image's version, sizes and path.
    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show information about the base image (version, size, path).")
        // @port Info.run() h=a184410d64f78a25 @d3ebbda2
        func run() async throws {
            func human(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            // The daemon's image (a multi-user server's is shared, not in
            // this shell's environment); with no daemon, this environment's.
            var info: JSONValue
            if let c = try? client(), let r = try? c.request("GET", "/image"), r.status == 200 {
                info = r.json
            } else {
                let dir = DaemonConfig.fromEnvironment().imageDir
                var st = stat()
                info = .object(["dir": .string(dir), "present": .bool(stat(dir + "/base.img", &st) == 0)])
                if info["present"] == .bool(true) {
                    info = .object(["dir": .string(dir), "present": true, "path": .string(dir + "/base.img"),
                                    "size": .number(Double(st.st_size)), "onDisk": .number(Double(st.st_blocks) * 512),
                                    "version": (try? String(contentsOfFile: dir + "/base.version", encoding: .utf8))
                                        .map { .string($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? .null])
                }
            }
            guard info["present"] == .bool(true) else {
                print(info["multiUser"] == .bool(true)
                      ? "No base image yet. An administrator installs it with `sudo bromure-image-install`."
                      : "No base image yet. Install it with `bromure-ac image install`.")
                return
            }
            func n(_ k: String) -> Int64 { if case .number(let v)? = info[k] { return Int64(v) }; return 0 }
            print("Base image")
            print("  version:  \(info["version"]?.stringValue ?? "unknown")")
            print("  size:     \(human(n("size"))) (virtual)")
            print("  on disk:  \(human(n("onDisk")))")
            print("  path:     \(info["path"]?.stringValue ?? "?")")
        }
    }

    /// `image install`: macOS's `init`. The prebuilt amd64 image when it's
    /// published (the amd64 channel's signed catalog), else a local bake.
    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install the amd64 guest image: download the prebuilt image (a local bake as fallback).")
        @OptionGroup var bake: Bake
        @Flag(name: .customLong("build-local"), help: "Skip the prebuilt-image download and bake locally (needs /dev/kvm and network).")
        var buildLocal = false
        @Flag(name: .customLong("download-only"),
              help: ArgumentHelp("Fail when the download fails instead of falling back to a local bake.", visibility: .hidden))
        var downloadOnly = false
        @Flag(name: .long,
              help: "Re-download the image and reinstall the agents even when the saved copy of the published image is current.")
        var fresh = false

        // partial: the fallback is the Firecracker bake
        // @port Init.run() h=191c594ea3f5e72b @1d74379cb
        func run() async throws {
            _ = acl_unblock_term_signals()
            let o = try await bake.options()
            let bar = ProgressBar(verbose: bake.verbose)
            if buildLocal { return try await Bake.bake(o, bar: bar) }
            let progress: @Sendable (String) -> Void = { bar.step("install", $0) }
            let store = ImageCatalogStore(distribution: .agentCodingAmd64(imageVersion: o.imageVersion),
                                          supportDir: URL(fileURLWithPath: o.outputDir))
            do {
                let r = try await ImageInstall.download(o, store: store, steps: !bake.noAgentCLIs, fresh: fresh, progress: progress,
                                                        output: { bar.output($0) })
                bar.finish(ok: true)
                print(Self.report(r, o))
            } catch where !downloadOnly && ImageInstall.isDownloadSideFailure(error) {
                // Only the download's own failures: the postinstall boot's
                // would fail the bake the same way.
                progress("Prebuilt-image download unavailable (\(error.localizedDescription)) — building locally instead.")
                bar.restart()
                try await Bake.bake(o, bar: bar)
            } catch {
                bar.finish(ok: false)
                throw error
            }
        }
    }

    /// `image verify`: macOS's `verify-image`, the publish pipeline's gate.
    // @port-skip linux-only: the CLI of ImageVerify (macOS: VerifyImage, a top-level verify-image)
    struct Verify: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Boot-check an image before publishing it: install it as a client would, then boot it to the login prompt (the disk itself isn't modified).")
        @Option(name: .long, help: "The image directory to check (base.img, base.version).")
        var dir: String
        @Option(name: .long, help: "Boot timeout in seconds.")
        var timeout: Int = 300
        @Option(name: .long, help: "Scratch directory (removed after). Default: beside the image.")
        var work: String?
        @Option(name: .customLong("vm-setup"), help: "vm-setup directory (setup.sh, postinstall.sh).")
        var vmSetup = "Sources/AgentCoding/Resources/vm-setup"
        @Option(name: .long, help: "Download cache (the Alpine installer).")
        var cache: String?
        @Flag(name: [.short, .long], help: "Echo the VMs' serial consoles.") var verbose = false

        // @port-skip linux-only: see Verify
        func run() async throws {
            _ = acl_unblock_term_signals()
            let dir = (self.dir as NSString).expandingTildeInPath
            guard let version = try? String(contentsOfFile: dir + "/base.version", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty else {
                throw ValidationError("no base.version in \(dir)")
            }
            let bar = ProgressBar(verbose: verbose)
            let env = ProcessInfo.processInfo.environment
            let cache = cache ?? (env["XDG_CACHE_HOME"] ?? NSHomeDirectory() + "/.cache") + "/bromure-ac/bake"
            do {
                try await ImageVerify.verify(disk: dir + "/base.img", version: version,
                                             workDir: work ?? (dir + ".verify"), vmSetupDir: vmSetup, cacheDir: cache,
                                             timeout: TimeInterval(timeout),
                                             progress: { bar.step("verify", $0) }, output: { bar.output($0) })
            } catch {
                bar.finish(ok: false)
                throw error
            }
            bar.finish(ok: true)
            print("Image boot verification passed: \(dir)/base.img")
        }
    }

    // @port-skip linux-only: interim image bake CLI
    struct Bake: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Bake the amd64 guest image under Firecracker/KVM from vm-setup (needs /dev/kvm and network).")
        @Option(help: "Output directory. Default: your image directory (the daemon's; with a shared read-only image, your own in its state directory).") var out: String?
        @Option(name: .customLong("vm-setup"), help: "vm-setup directory (setup.sh and the agents).")
        var vmSetup = "Sources/AgentCoding/Resources/vm-setup"
        @Option(name: .customLong("image-version"), help: "Stamp for base.version. Default: UbuntuImageManager.imageVersion from the repo.")
        var imageVersion: String?
        @Option(help: "Download cache.") var cache: String?
        @Option(help: "Installer vCPUs.") var cpus = 4
        @Option(help: "Installer NIC MTU.") var mtu = 1500
        @Option(name: .customLong("ubuntu-mirror"), help: "Ubuntu mirror. Default: setup.sh's for the arch.") var ubuntuMirror: String?
        @Flag(name: .customLong("no-agent-clis"), help: "Leave out the image catalog's postinstall steps (Claude Code, Codex, Grok…).")
        var noAgentCLIs = false
        @Option(name: .long,
                help: "A shell script to run as root inside the image after Bromure's setup (traced; log in the daemon's state dir, base-image-customize.log). Default: the one set in your defaults (~/.config/bromure-ac.plist: image.customizeScript.enabled/.path), if any.")
        var customizeScript: String?
        @Option(name: .customLong("alpine-releases"), help: "Alpine netboot releases URL (HTTPS). Default: dl-cdn's.")
        var alpineReleases: String?
        @Flag(name: [.short, .long], help: "Echo the installer's serial console (to see a long step move).") var verbose = false

        // @port-skip linux-only: the explicit local bake (macOS: init --build-local; `image install` is init)
        func run() async throws {
            _ = acl_unblock_term_signals()
            try await Self.bake(try await options(), bar: ProgressBar(verbose: verbose))
        }

        /// The bake's options from the flags: the catalog's steps (unless
        /// --no-agent-clis), the customize script.
        // @port-skip linux-only: see Bake
        func options() async throws -> InterimBake.Options {
            let env = ProcessInfo.processInfo.environment
            let home = env["HOME"] ?? NSHomeDirectory()
            let setup = (vmSetup as NSString).standardizingPath
            guard FileManager.default.fileExists(atPath: setup + "/setup.sh") else {
                throw ValidationError("no setup.sh in \(setup) (run from the repository root, or pass --vm-setup)")
            }
            var version = imageVersion
            if version == nil {
                // vm-setup lives in Sources/AgentCoding/Resources/; the stamp in Sources/AgentCoding/.
                let manager = ((setup as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
                    + "/UbuntuImageManager.swift"
                let src = (try? String(contentsOfFile: manager, encoding: .utf8)) ?? ""
                if let r = src.range(of: #"imageVersion = "[^"]+""#, options: .regularExpression) {
                    version = String(src[r].split(separator: "\"")[1])
                }
            }
            guard let version else { throw ValidationError("no --image-version and no UbuntuImageManager.swift next to vm-setup") }
            var o = InterimBake.Options(outputDir: out ?? DaemonConfig.fromEnvironment().userImageDir,
                                        cacheDir: cache ?? (env["XDG_CACHE_HOME"] ?? home + "/.cache") + "/bromure-ac/bake",
                                        vmSetupDir: setup, imageVersion: version)
            o.cpus = cpus
            o.mtu = mtu
            o.ubuntuMirror = ubuntuMirror
            // The steps from the freshest catalog we can get, as macOS's init
            // builds locally: the signed remote one, else the bundled
            // baseline. Its cache sits with the image (macOS: the storage dir).
            if !noAgentCLIs {
                try FileManager.default.createDirectory(atPath: o.outputDir, withIntermediateDirectories: true)
                let store = ImageCatalogStore(distribution: .agentCoding(imageVersion: version),
                                              supportDir: URL(fileURLWithPath: o.outputDir))
                _ = await store.refresh()
                o.postinstallSteps = store.effective().linuxBaseImageSteps()
            }
            if let path = customizeScript {
                guard let text = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8) else {
                    throw ValidationError("Can't read the customize script at \(path).")
                }
                o.customizeScript = text
            } else {
                let saved = BaseImageCustomize.load()
                o.customizeScript = saved.script
                if let problem = saved.problem { FileHandle.standardError.write(Data("[bake] \(problem)\n".utf8)) }
            }
            o.customizeLogPath = InterimBake.customizeLogPath
            if let alpineReleases { o.alpineReleasesBase = alpineReleases }
            return o
        }

        // partial: publisher side is `image bake --no-agent-clis` driven by scripts/publish-image-amd64.sh; no build-info.json/provisioner output from the binary
        // @port InitFossImage.run() h=80ae63309139aa57 @d3ebbda2
        static func bake(_ o: InterimBake.Options, bar: ProgressBar) async throws {
            let r: InterimBake.Result
            do {
                r = try await InterimBake.bake(o, progress: { bar.step("bake", $0) }, output: { bar.output($0) })
            } catch {
                bar.finish(ok: false)
                throw error
            }
            bar.finish(ok: true)
            report(r, o)
        }

        // @port-skip linux-only: see Bake
        static func report(_ r: InterimBake.Result, _ o: InterimBake.Options) { print(reportLine(r, o)) }

        // @port-skip linux-only: see Bake
        static func reportLine(_ r: InterimBake.Result, _ o: InterimBake.Options) -> String {
            "baked \(o.outputDir): kernel \(r.kernelRelease), setup.sh \(secs(r.setup)), total \(secs(r.total)); "
                + "base.img \(mib(r.imageBytes)) apparent, \(mib(r.imageAllocatedBytes)) allocated"
        }
        // @port-skip linux-only: see Bake
        static func mib(_ b: UInt64) -> String { String(format: "%.0f MiB", Double(b) / 1_048_576) }
        // @port-skip linux-only: see Bake
        static func secs(_ d: Duration) -> String { String(format: "%.0f s", Double(d.components.seconds)) }
    }
}

extension Image {
    /// The Bromure (web) browser's Windows image (amd64), baked here under
    /// Firecracker: Jenkinsfile.browser-image-amd64's bake. Hidden: a
    /// publisher's tool, not a server's.
    // @port-skip linux-only: the Windows browser image's bake on a Linux host (Windows: bromure-browser image build)
    struct BakeBrowser: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "bake-browser",
            abstract: "Bake Bromure (web)'s Windows guest image (amd64) under Firecracker/KVM from the browser's vm-setup.",
            shouldDisplay: false)
        @Option(help: "Output directory: base.vhdx, vmlinuz, initrd.img, kernel-release, image-version, bake.log.")
        var out: String
        @Option(name: .customLong("vm-setup"), help: "The browser's vm-setup directory.")
        var vmSetup = "Sources/SandboxEngine/Resources/vm-setup"
        @Option(name: .customLong("image-version"), help: "Stamp for image-version. Default: LinuxImageManager.imageVersion from the repo.")
        var imageVersion: String?
        @Option(help: "Download cache (the Alpine installer).") var cache: String?
        @Option(help: "Installer vCPUs.") var cpus = 6
        @Option(name: .customLong("memory-mib"), help: "Installer memory (MiB).") var memoryMiB = 6144
        @Option(name: .customLong("disk-gib"), help: "The image's disk (GiB).") var diskGiB = 12
        @Option(name: .customLong("build-mode"), help: "setup.sh's BUILD_MODE (foss: redistributable).") var buildMode = "foss"
        @Option(name: .customLong("ubuntu-mirror"), help: "Ubuntu mirror. Default: setup.sh's for amd64.") var ubuntuMirror: String?
        @Option(name: .customLong("alpine-releases"), help: "Alpine netboot releases URL (HTTPS). Default: dl-cdn's.")
        var alpineReleases: String?
        @Option(name: .customLong("qemu-img"), help: "qemu-img, for the VHDX.") var qemuImg = "/usr/bin/qemu-img"
        @Flag(name: .customLong("keep-raw"), help: "Also leave the raw disk as base.img (a boot check's).") var keepRaw = false
        @Flag(name: [.short, .long], help: "Echo the installer's serial console.") var verbose = false

        // @port-skip linux-only: see BakeBrowser
        func run() async throws {
            _ = acl_unblock_term_signals()
            let env = ProcessInfo.processInfo.environment
            let setup = (vmSetup as NSString).standardizingPath
            guard FileManager.default.fileExists(atPath: setup + "/setup.sh") else {
                throw ValidationError("no setup.sh in \(setup) (run from the repository root, or pass --vm-setup)")
            }
            var version = imageVersion
            if version == nil {
                // vm-setup lives in Sources/SandboxEngine/Resources/; the stamp in Sources/SandboxEngine/.
                let manager = ((setup as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
                    + "/LinuxImageManager.swift"
                let src = (try? String(contentsOfFile: manager, encoding: .utf8)) ?? ""
                if let r = src.range(of: #"static let imageVersion = "[^"]+""#, options: .regularExpression) {
                    version = String(src[r].split(separator: "\"")[1])
                }
            }
            guard let version else { throw ValidationError("no --image-version and no LinuxImageManager.swift next to vm-setup") }
            var o = BrowserImageFirecrackerBake.Options(
                outputDir: (out as NSString).standardizingPath, vmSetupDir: setup, imageVersion: version,
                cacheDir: cache ?? (env["XDG_CACHE_HOME"] ?? NSHomeDirectory() + "/.cache") + "/bromure-ac/bake")
            o.cpus = cpus
            o.memoryMiB = memoryMiB
            o.diskGiB = diskGiB
            o.buildMode = buildMode
            o.ubuntuMirror = ubuntuMirror
            o.alpineReleasesBase = alpineReleases
            o.qemuImg = qemuImg
            o.keepRaw = keepRaw
            let bar = ProgressBar(verbose: verbose)
            let r: InterimBake.Result
            do {
                r = try await BrowserImageFirecrackerBake.bake(o, progress: { bar.step("bake", $0) }, output: { bar.output($0) })
            } catch {
                bar.finish(ok: false)
                throw error
            }
            bar.finish(ok: true)
            let size = ((try? FileManager.default.attributesOfItem(atPath: o.outputDir + "/base.vhdx"))?[.size] as? NSNumber)?.uint64Value ?? 0
            print(String(format: "baked the browser image %@ in %@: kernel %@, setup.sh %.0f s, total %.0f s; base.vhdx %.0f MiB",
                         version, o.outputDir, r.kernelRelease, Double(r.setup.components.seconds),
                         Double(r.total.components.seconds), Double(size) / 1_048_576))
        }
    }
}

/// `bromure-ac remote`: the embedded SSH server fat clients (the macOS and
/// iOS apps) connect to.
// partial: no Preferences pane; status, enable/disable, keys, and Linux's one-time enrollment code
// @port-skip linux-only: macOS has the same verbs under `bromure-ac remote` driving UserDefaults
struct Account: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "This server's bromure.io account: your other devices' SSH keys, kept in authorized_keys.",
        subcommands: [Status.self, SignIn.self, SignOut.self, Sync.self],
        defaultSubcommand: Status.self)

    // @port-skip linux-only: CLI plumbing
    static func show(_ j: JSONValue) {
        guard j["signedIn"] == .bool(true) else {
            print("Not signed in. Sign in with `bromure-ac account sign-in`.")
            return
        }
        print("signed in: \(j["org"]?.stringValue ?? "bromure.io")   device: \(j["deviceId"]?.stringValue ?? "?")   api: \(j["apiBase"]?.stringValue ?? "?")")
        if let p = j["problem"]?.stringValue { print("problem: \(p)") }
        if let s = j["lastSync"] {
            let n = { (k: String) in s[k].flatMap { if case .number(let v) = $0 { return Int(v) } else { return nil } } ?? 0 }
            if let e = s["error"]?.stringValue {
                print("last sync: \(s["at"]?.stringValue ?? "?") failed: \(e) (keeping \(n("keys")) keys)")
            } else {
                print("last sync: \(s["at"]?.stringValue ?? "?"): \(n("keys")) keys (\(n("machineKeys")) for attached machines only)")
            }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show whether this server is signed in, and the last key sync.")
        @Flag(help: "JSON output.") var json = false
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("GET", "/account")
            try check(r, "status")
            if json { print(r.json.jsonText) } else { Account.show(r.json) }
        }
    }

    struct SignIn: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sign-in",
            abstract: "Sign this server in to your bromure.io account.",
            discussion: """
                On a terminal it shows a link: open it in any browser, signed in to bromure.io, and approve \
                this server; the sign-in then finishes by itself. With --code (or a code on stdin) it takes a \
                one-time code instead, from https://bromure.io/app/enroll?capability=server&os=linux \
                (Authorize & Show code; it works once, within 10 minutes). A bromure://enroll link works too. \
                A code is read without echo, so it stays out of your shell history.
                """)
        @Flag(help: "Paste a one-time code from bromure.io instead of approving a link.") var code = false
        @Option(help: ArgumentHelp("The bromure.io API base.", visibility: .hidden)) var api = DeviceGrantClient.defaultAPIBase

        // @port-skip linux-only: CLI
        func run() async throws {
            let c = try client()   // before anything is asked: a daemon to sign in
            let tty = isatty(STDIN_FILENO) == 1
            var link: String?
            if tty && !code {
                link = try await approveByLink()
            }
            if link == nil { link = try Self.readCode(tty: tty) }
            let r = try c.request("POST", "/account/sign-in", body: ["link": .string(link!)])
            try check(r, "sign-in")
            print("Signed in\(r.json["org"]?.stringValue.map { " to \($0)" } ?? ""). Your devices' keys sync now and every 3 minutes.")
        }

        /// The device grant: a link and a user code to approve on
        /// bromure.io, polled until it hands over the enrollment code
        /// (as a link the daemon redeems). nil when the service has no
        /// device grants yet: the caller asks for a code.
        // @port-skip linux-only: CLI
        func approveByLink() async throws -> String? {
            guard let grants = DeviceGrantClient(base: api) else { throw ValidationError("'\(api)' isn't an API base") }
            let host = ProcessInfo.processInfo.hostName
            let grant: DeviceGrant
            do {
                grant = try await grants.start(deviceName: host)
            } catch DeviceGrantError.unavailable {
                FileHandle.standardError.write(Data("(bromure.io can't approve a link yet: sign in with a code.)\n\n".utf8))
                return nil
            } catch let e as DeviceGrantError {
                throw CLIError(e.description)
            }
            let minutes = max(1, grant.expiresIn / 60)
            FileHandle.standardError.write(Data("""
                To sign this server (\(host)) in, open this link in a browser on any machine, sign in to bromure.io, and approve it:

                  \(grant.verificationURIComplete)

                (Or go to \(grant.verificationURI) and enter the code \(grant.userCode).)

                Waiting for approval (up to \(minutes) min; Ctrl-C to stop)…

                """.utf8))
            do {
                let code = try await grants.waitForApproval(grant)
                FileHandle.standardError.write(Data("Approved. Signing in…\n".utf8))
                return grants.enrollLink(code: code)
            } catch let e as DeviceGrantError {
                throw CLIError(e.description)
            }
        }

        /// A pasted code (or link), from the terminal without echo or from stdin.
        // @port-skip linux-only: CLI
        static func readCode(tty: Bool) throws -> String {
            if tty {
                FileHandle.standardError.write(Data("""
                    Get a one-time code: open this page in a browser (on any machine), sign in to bromure.io, \
                    and choose "Authorize & Show code":

                      \(AccountEnrollPage.url())

                    Code (it works once, within 10 minutes): 
                    """.utf8))
            }
            guard let link = Account.readSecretLine(echo: !tty), !link.isEmpty else { throw ValidationError("No code given.") }
            if tty { FileHandle.standardError.write(Data("\n".utf8)) }
            return link
        }
    }

    struct SignOut: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "sign-out",
            abstract: "Sign this server out of bromure.io (the keys it brought in stay).",
            discussion: """
                The server's device is revoked on bromure.io first, and forgotten here only once bromure.io \
                confirmed it: if that can't be done, the server stays signed in and this says why. When \
                bromure.io no longer accepts the server's credentials (they expired, or the device was \
                revoked there), a second sign-out forgets the account on this server only.
                """)
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("POST", "/account/sign-out")
            try check(r, "sign-out")
            if let note = r.json["note"]?.stringValue {
                print("\(note) The keys it brought in stay; remove one with `remote rm-key`.")
            } else {
                print("Signed out. The keys it brought in stay; remove one with `remote rm-key`.")
            }
        }
    }

    struct Sync: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Pull your devices' keys now.")
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("POST", "/account/sync")
            try check(r, "sync")
            Account.show(r.json)
        }
    }

    /// One line from stdin; on a terminal, without echo.
    // @port-skip linux-only: CLI plumbing
    static func readSecretLine(echo: Bool) -> String? {
        var orig = termios()
        let quiet = !echo && tcgetattr(STDIN_FILENO, &orig) == 0
        if quiet {
            var raw = orig
            raw.c_lflag &= ~tcflag_t(ECHO)
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        }
        defer { if quiet { tcsetattr(STDIN_FILENO, TCSANOW, &orig) } }
        return readLine(strippingNewline: true)?.trimmingCharacters(in: .whitespaces)
    }
}

/// `bromure-ac cloud`: this install's enrollment in a bromure.io workspace
/// (the events and traces it uploads, over its mTLS leaf).
// @port-skip linux-only: macOS has the same verbs as `bromure-ac enroll`, `unenroll`, `enrollment-status`
struct Cloud: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "This install's enrollment in a bromure.io workspace (uploads over mTLS).",
        subcommands: [Status.self, Enroll.self, Unenroll.self],
        defaultSubcommand: Status.self)

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the enrollment state.")
        @Flag(help: "JSON output.") var json = false
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("GET", "/cloud")
            try check(r, "status")
            if json { print(r.json.jsonText); return }
            if r.json["vault"]?.stringValue == "file-fallback" {
                FileHandle.standardError.write(Data("note: secrets are in the vault's file fallback (its key sits beside them; no systemd-creds sealing)\n".utf8))
            }
            guard r.json["enrolled"] == .bool(true) else { print("not enrolled"); return }
            let f = { (k: String) in r.json[k]?.stringValue ?? "?" }
            print("""
            Enrolled
              workspace:  \(f("workspace"))
              user:       \(f("user"))
              install id: \(f("installId"))
              device:     \(f("device"))
              server:     \(f("server"))
              enrolled:   \(f("enrolledAt"))
              bearer:     \(f("bearer"))
              leaf cert:  \(f("leafCert"))
            """)
        }
    }

    struct Enroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Enroll this install with a bromure.io workspace using an admin's 6-word code.",
            discussion: "The code is read from the terminal without echo (or from stdin), so it stays out of your shell history.")
        @Option(name: .long, help: "bromure.io API base URL. Defaults to BROMURE_MANAGED_URL or https://bromure.io/api.")
        var serverURL: String?
        @Option(name: .long, help: "Device name shown to admins. Defaults to the host name.")
        var deviceName: String?
        // @port-skip linux-only: CLI
        func run() async throws {
            let tty = isatty(STDIN_FILENO) == 1
            if tty { FileHandle.standardError.write(Data("Enrollment code (6 dashed words): ".utf8)) }
            guard let code = Account.readSecretLine(echo: !tty), !code.isEmpty else { throw ValidationError("No code given.") }
            if tty { FileHandle.standardError.write(Data("\n".utf8)) }
            var body: [String: JSONValue] = ["code": .string(code)]
            if let serverURL { body["serverURL"] = .string(serverURL) }
            if let deviceName { body["deviceName"] = .string(deviceName) }
            let r = try client().request("POST", "/cloud/enroll", body: .object(body))
            try check(r, "enroll")
            let f = { (k: String) in r.json[k]?.stringValue ?? "?" }
            print("""
            Enrolled \(f("user")) at \(f("workspace"))
            Install ID: \(f("installId"))
            Server:     \(f("server"))
            Device:     \(f("device"))
            Leaf cert:  \(f("leafCert"))
            """)
        }
    }

    struct Unenroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Sign this install out of its bromure.io workspace.")
        @Flag(name: .long, help: "Skip the confirmation prompt.") var force = false
        // @port-skip linux-only: CLI
        func run() async throws {
            let c = try client()
            let st = try c.request("GET", "/cloud")
            guard st.json["enrolled"] == .bool(true) else {
                FileHandle.standardError.write(Data("not enrolled — nothing to do\n".utf8)); return
            }
            if !force {
                print("Sign out of \(st.json["workspace"]?.stringValue ?? "?") (\(st.json["user"]?.stringValue ?? "?"))? [y/N]: ", terminator: "")
                let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                guard line == "y" || line == "yes" else { throw ValidationError("aborted") }
            }
            let r = try c.request("POST", "/cloud/unenroll")
            try check(r, "unenroll")
            print("signed out")
        }
    }
}

struct Remote: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Remote access for the Bromure apps (an SSH server, port 2222 by default).",
        subcommands: [Status.self, Enable.self, Disable.self, RemoteKeyEntry.command, Code.self, AddKey.self, RmKey.self],
        defaultSubcommand: Status.self)

    /// The status lines (macOS's printRemoteStatus, in the library).
    // @port-skip linux-only: JSONValue to the ported printRemoteStatus
    static func show(_ j: JSONValue) { printRemoteStatus(j.foundationObject as? [String: Any] ?? [:]) }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the server's state, host key and enrolled keys.")
        @Flag(help: "JSON output.") var json = false
        // partial: --json; the daemon is a service (no autostart)
        // @port RemoteStatus.run() h=dbb6eb1258fd0e04 @dd6d27ed
        func run() async throws {
            let r = try client().request("GET", "/remote")
            try check(r, "status")
            if json { print(r.json.jsonText) } else { Remote.show(r.json) }
        }
    }

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start the SSH server (and at every daemon start).")
        @Option(help: "TCP port (1024-65535).") var port: Int?
        @Option(help: "Address to listen on (default 0.0.0.0).") var bind: String?
        @Flag(help: "Refuse password (and enrollment-code) logins.") var noPassword = false
        @Flag(help: "Refuse public-key logins.") var noPubkey = false
        @Flag(help: "Also accept this account's password (PAM) for password logins; by default only one-time codes (`remote code`).")
        var allowAccountPassword = false
        // partial: --no-password/--no-pubkey and --allow-account-password (password logins take one-time codes unless that is set)
        // @port RemoteEnable.run() h=a7ea5443730baf61 @dd6d27ed
        func run() async throws {
            var body: [String: JSONValue] = ["enabled": true, "passwordAuth": .bool(!noPassword), "pubkeyAuth": .bool(!noPubkey),
                                             "allowAccountPassword": .bool(allowAccountPassword)]
            if let port { body["port"] = .number(Double(port)) }
            if let bind { body["bindAddress"] = .string(bind) }
            let r = try client().request("POST", "/remote", body: .object(body))
            try check(r, "enable")
            Remote.show(r.json)
        }
    }

    struct Disable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop the SSH server.")
        // partial: the daemon is a service (no "already off" when it isn't running: an error)
        // @port RemoteDisable.run() h=7b54a470c0ccd25e @dd6d27ed
        func run() async throws {
            let r = try client().request("POST", "/remote", body: ["enabled": false])
            try check(r, "disable")
            print("Remote access disabled.")
        }
    }

    struct Code: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "A one-time code to type as the password when adding this server in a Bromure app.")
        @Option(help: "Minutes it stays valid (1-60).") var minutes = 10
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("POST", "/remote/code", body: ["minutes": .number(Double(minutes))])
            try check(r, "code")
            print("Enrollment code (one use, \(minutes) min): \(r.json["code"]?.stringValue ?? "?")")
            print("In the app, add this server with user \(r.json["user"]?.stringValue ?? "?") and type the code as the password.")
        }
    }

    struct AddKey: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "add-key", abstract: "Authorize an OpenSSH public key.")
        @Argument(help: "The public key line (ssh-ed25519 AAAA… comment), or a .pub file.") var key: String
        // @port-skip linux-only: CLI
        func run() async throws {
            var line = key
            if !key.hasPrefix("ssh-"), !key.hasPrefix("ecdsa-"), FileManager.default.fileExists(atPath: key) {
                guard let text = try? String(contentsOfFile: key, encoding: .utf8) else { throw CLIError("can't read \(key)") }
                line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let r = try client().request("POST", "/remote/keys", body: ["key": .string(line)])
            try check(r, "add-key")
            print("Authorized \(r.json["fingerprint"]?.stringValue ?? "key").")
        }
    }

    struct RmKey: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "rm-key", abstract: "Revoke a key (by its number in `remote key ls`, or its fingerprint).")
        @Argument(help: "Its number in `remote key ls`, or its SHA256:… fingerprint (or a part only it has).") var key: String
        // @port-skip linux-only: CLI
        func run() async throws {
            let r = try client().request("DELETE", "/remote/keys/\(ControlClient.encodeSegment(key))")
            try check(r, "rm-key")
            print("Revoked \(key).")
        }
    }
}

/// `bromure-ac gateway`: the multi-user server's SSH front door (systemd:
/// bromure-gw.service, as the gateway account). Settings in
/// $STATE_DIRECTORY/gateway.json (else ~/.local/state/bromure-gw), host key
/// beside it in remote/.
// @port-skip linux-only: multi-user Linux server
struct Gateway: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the multi-user SSH gateway (bromure-gw.service).")

    // @port-skip linux-only: gateway main
    func run() async throws {
        _ = acl_unblock_term_signals()
        let env = ProcessInfo.processInfo.environment
        let state = env["STATE_DIRECTORY"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (env["XDG_STATE_HOME"] ?? NSHomeDirectory() + "/.local/state") + "/bromure-gw"
        let line = try await MainActor.run { try GatewayMain.start(stateDir: state) }
        FileHandle.standardError.write(Data("bromure-ac gateway: \(line)\n".utf8))
        _ = acl_sd_notify("READY=1")
        let stop = AsyncStream<Int32> { cont in
            for sig in [SIGTERM, SIGINT] {
                signal(sig, SIG_IGN)
                let src = DispatchSource.makeSignalSource(signal: sig)
                src.setEventHandler { cont.yield(sig) }
                src.resume()
                Signals.keep(src)
            }
        }
        var it = stop.makeAsyncIterator()
        _ = await it.next()
        await MainActor.run { GatewayMain.stop() }
    }
}

/// `bromure-ac lan-helper` (bromure-lan.service): the multi-user server's
/// LAN address pools (LANHelper).
// @port-skip linux-only: multi-user LAN pools
struct LANHelperCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lan-helper",
        abstract: "Run the LAN address helper (bromure-lan.service: CAP_NET_ADMIN, CAP_NET_BIND_SERVICE).")
    // @port-skip linux-only: multi-user LAN pools
    func run() throws {
        signal(SIGPIPE, SIG_IGN)
        try LANHelper().run()
    }
}

/// `bromure-ac admin` (root): the multi-user server's users.
// @port-skip linux-only: multi-user Linux server administration
struct Admin: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Multi-user server: add, remove and list Bromure users (root).",
        subcommands: [Add.self, Remove.self, List.self, Code.self, Pool.self, P2P.self])

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add a Bromure user (a system account unless --existing).")
        @Argument(help: "Account name.") var name: String
        @Flag(help: "Use this existing login account instead of creating a system account.") var existing = false
        // @port-skip linux-only: admin CLI
        func run() async throws { print(try await MultiUserAdmin.add(name, existing: existing)) }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop and disable a user's daemon (and its VMs).")
        @Argument(help: "Account name.") var name: String
        @Flag(help: "Also delete the user's state (VMs, disks, keys).") var purge = false
        @Flag(help: "Also delete the Unix account.") var deleteAccount = false
        // @port-skip linux-only: admin CLI
        func run() async throws { print(try await MultiUserAdmin.remove(name, purge: purge, deleteAccount: deleteAccount)) }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "The Bromure users, their daemons and VMs.")
        // @port-skip linux-only: admin CLI
        func run() async throws {
            for u in MultiUserAdmin.users() {
                let vms: String
                if case .array(let a)? = (try? MultiUserAdmin.request(u, "GET", "/vms"))?.flatMap({ $0["vms"] }) {
                    vms = "\(a.count) VM(s), \(a.filter { $0["state"]?.stringValue == "running" }.count) running"
                } else { vms = "daemon not answering" }
                print(u.padding(toLength: 20, withPad: " ", startingAt: 0) + vms)
            }
        }
    }

    /// The users' LAN address pools for their clusters' load balancers.
    struct Pool: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "LAN address pools: where each user's cluster load balancers may be published (root).",
            discussion: """
            A granted address becomes one of this server's own addresses while a Service is published on it:             anything on the server listening on 0.0.0.0 (sshd, the gateway…) answers there too, as it already             does on the server's own LAN address.
            """,
            subcommands: [PoolAdd.self, PoolRemove.self, PoolList.self])
    }

    struct P2P: AsyncParsableCommand {
        // Named: the type's name would make it `p2-p`.
        static let configuration = CommandConfiguration(
            commandName: "p2p",
            abstract: "Whether this server's users may be reached over P2P (root; on from the install).",
            discussion: "On, each signed-in user's daemon announces a port of its own (on --bind, by default the gateway's address) that leads only to that user's account through the gateway; off, none does.")
        @Argument(help: "on, off, or nothing to show it.") var state: String?
        @Option(help: "The address users' P2P ports listen on (default: the gateway's bindAddress).") var bind: String?
        // @port-skip linux-only: admin CLI
        func run() async throws {
            var s = P2PSettings.load()
            guard let state else {
                print("P2P: \(s.enabled ? "on" : "off")\(s.enabled ? ", on " + (s.bindAddress ?? "0.0.0.0") : "")")
                return
            }
            guard geteuid() == 0 else { throw ValidationError("admin p2p needs root") }
            switch state {
            case "on":
                s.enabled = true
                if let bind { s.bindAddress = bind } else if s.bindAddress == nil {
                    let gw = (try? Data(contentsOf: URL(fileURLWithPath: "/var/lib/bromure-gw/gateway.json")))
                        .flatMap { try? JSONDecoder().decode(GatewaySettings.self, from: $0) } ?? GatewaySettings()
                    s.bindAddress = gw.bindAddress
                }
            case "off": s.enabled = false
            default: throw ValidationError("on or off")
            }
            try FileManager.default.createDirectory(atPath: "/etc/bromure-ac", withIntermediateDirectories: true)
            // Root's alone: the gateway trusts nothing else (and ignores a
            // switch it doesn't trust, so a failure here is P2P left off).
            guard chown("/etc/bromure-ac", 0, 0) == 0, chmod("/etc/bromure-ac", 0o755) == 0 else {
                throw ValidationError("couldn't make /etc/bromure-ac root's alone: \(String(cString: strerror(errno)))")
            }
            try s.save(P2PSettings.systemPath)
            guard chown(P2PSettings.systemPath, 0, 0) == 0 else {
                throw ValidationError("couldn't make \(P2PSettings.systemPath) root's: \(String(cString: strerror(errno)))")
            }
            // The ingress socket goes with it; the gateway restarts on it.
            var failures: [String] = []
            let sh = { (args: [String]) in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/systemctl")
                p.arguments = args
                do {
                    try p.run()
                    p.waitUntilExit()
                    if p.terminationStatus != 0 { failures.append("systemctl \(args.joined(separator: " ")) exited \(p.terminationStatus)") }
                } catch {
                    failures.append("systemctl \(args.joined(separator: " ")): \(error.localizedDescription)")
                }
            }
            sh(s.enabled ? ["enable", "--now", "bromure-gw-p2p.socket"] : ["disable", "--now", "bromure-gw-p2p.socket"])
            sh(["try-restart", "bromure-gw.service"])
            let saved = "P2P \(s.enabled ? "on, users' ports on " + (s.bindAddress ?? "0.0.0.0") : "off") (saved)"
            guard failures.isEmpty else {
                throw ValidationError("\(saved), but: \(failures.joined(separator: "; ")); the gateway may not follow until it restarts")
            }
            print("\(saved); the gateway restarted; users' daemons follow within 30 s")
        }
    }

    struct PoolAdd: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "add", abstract: "Grant a user a range (a.b.c.d-a.b.c.e, a CIDR, or addresses).")
        @Argument(help: "Account name.") var user: String
        @Argument(help: "The range.") var range: String
        @Option(help: "The LAN interface for every pool (default: the default route's).") var interface: String?
        @Flag(name: .customLong("single-user"),
              help: "The account runs its own single-user daemon (not a Bromure user of this server): its clusters' LAN pools go through the same helper.")
        var singleUser = false
        // @port-skip linux-only: admin CLI
        func run() async throws {
            guard geteuid() == 0 else { throw ValidationError("admin pool needs root") }
            if singleUser {
                guard getpwnam(user) != nil else { throw ValidationError("there's no account \(user)") }
            } else {
                guard MultiUserAdmin.users().contains(user) else {
                    throw ValidationError("\(user) isn't a Bromure user (bromure-ac admin add; --single-user for an account running its own daemon)")
                }
            }
            var file = try LANPoolsFile.load(requireInterface: interface == nil)
            if let interface {
                guard LANRoute.validInterfaceName(interface) else { throw ValidationError("'\(interface)' isn't an interface name") }
                guard LANRoute.exists(interface) else { throw ValidationError("there's no interface \(interface)") }
                file.interface = interface
            }
            guard let iface = file.resolvedInterface() else { throw ValidationError("no LAN interface (no default route; give --interface)") }
            let gw = LANRoute.defaultRoute().flatMap { $0.interface == iface ? $0.gateway : nil }
            let out = try LANPoolsAdmin.adding(range, for: user, to: file, hostAddresses: HostAddresses.read(),
                                               gateway: gw, subnets: LANRoute.subnets(of: iface))
            try LANPoolsAdmin.write(out)
            print("\(user): \(out.grants[user]?.joined(separator: ", ") ?? "") on \(iface)")
        }
    }

    struct PoolRemove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "remove", abstract: "Take a range (or, without one, every range) back from a user.")
        @Argument(help: "Account name.") var user: String
        @Argument(help: "The range, as granted.") var range: String?
        // @port-skip linux-only: admin CLI
        func run() async throws {
            guard geteuid() == 0 else { throw ValidationError("admin pool needs root") }
            var file = try LANPoolsFile.load(requireInterface: false)
            if let range {
                guard file.grants[user]?.contains(range) == true else { throw ValidationError("\(user) has no range '\(range)'") }
                file.grants[user]?.removeAll { $0 == range }
                if file.grants[user]?.isEmpty == true { file.grants[user] = nil }
            } else {
                file.grants[user] = nil
            }
            try LANPoolsAdmin.write(file)
            print("\(user): \(file.grants[user]?.joined(separator: ", ") ?? "no pool")")
        }
    }

    struct PoolList: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "Every user's pool.")
        // @port-skip linux-only: admin CLI
        func run() async throws {
            let file = try LANPoolsFile.load(requireInterface: false)
            print("interface: \(file.resolvedInterface() ?? "?")\(file.interface == nil ? " (default route)" : "")")
            for (u, r) in file.grants.sorted(by: { $0.key < $1.key }) { print(u.padding(toLength: 20, withPad: " ", startingAt: 0) + r.joined(separator: ", ")) }
        }
    }

    struct Code: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "A one-time enrollment code for a user's first login from an app.")
        @Argument(help: "Account name.") var name: String
        @Option(help: "Minutes it stays valid (1-60).") var minutes = 30
        // @port-skip linux-only: admin CLI
        func run() async throws {
            let r = try MultiUserAdmin.request(name, "POST", "/remote/code", ["minutes": .number(Double(minutes))])
            print("Enrollment code for \(name) (one use, \(minutes) min): \(r?["code"]?.stringValue ?? "?")")
        }
    }
}

extension Image.Install {
    /// The last line of an install: the prebuilt image it downloaded (a
    /// bake's own line says "baked", which this isn't).
    // @port-skip linux-only: CLI output
    static func report(_ r: InterimBake.Result, _ o: InterimBake.Options) -> String {
        guard let p = r.prebuilt else { return Image.Bake.reportLine(r, o) }
        let short = p.uuid.prefix(8)
        return "installed the prebuilt image \(p.version) (\(p.description), \(short)) in \(o.outputDir): "
            + "kernel \(r.kernelRelease), \(p.steps) postinstall step\(p.steps == 1 ? "" : "s") in \(Image.Bake.secs(r.setup)), "
            + "total \(Image.Bake.secs(r.total)); base.img \(Image.Bake.mib(r.imageBytes)) apparent, \(Image.Bake.mib(r.imageAllocatedBytes)) allocated"
    }
}
