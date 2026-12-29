import Foundation

// MARK: - Memory saver: shut an idle workspace down
//
// A workspace with `Profile.memorySaver` on is shut down once nothing has run
// in it for `idleAfter`, and booted again by the next message (its agents
// resume their conversations) or window. Busy, any one of:
//   • a window shows it — here, or a fat client's (Mac or iPad), as the client
//     reports it; someone typed in one of its terminals; a terminal is
//     attached over SSH or the CLI (`vm attach`, the SSH menu);
//   • an agent session is starting, working, or waiting on the user;
//   • a container runs;
//   • the guest's CPU is at `busyCPUPercent` or more;
//   • network traffic: the guest's interfaces (loopback included — what goes
//     through the proxy reaches it on agentd's local port) move
//     `busyNetBytesPerSecond` or more;
//   • a program runs beyond an idle VM's own: `baselineCommands`, Bromure's
//     guest helpers and what they run, shells at a prompt, and the agents
//     with what they started (their MCP servers) — unless it listens on a
//     port (a dev server an agent left running; not the port an agent
//     holds itself, nor Bromure's own).
// Each one seen resets the clock.

enum MemorySaver {
    /// Files on their way into each workspace, by the guest path being
    /// filled: the requests running now, and until when a next piece is
    /// expected. A copy keeps its VM up from its first piece to its rename.
    struct Copies {
        static let why = "a file is being copied"
        /// How long the next piece may take to get here: over a slow link
        /// that's longer than the idle limit, and so are a dropped link's
        /// retries.
        static let nextPiece: TimeInterval = 5 * 60

        /// The file a guest file op fills (nil: it fills none), and whether
        /// another piece may follow it: only a staged upload's do (it ends
        /// with a rename, or a remove when it failed or was stopped).
        static func target(_ op: [String: Any]) -> (path: String, more: Bool)? {
            guard let kind = op["op"] as? String, ["write", "untar", "rename", "remove"].contains(kind),
                  let path = (op["archive"] ?? op["path"]) as? String else { return nil }
            return (path, kind == "write" && (op["staged"] as? Bool == true || op["offset"] != nil))
        }

        private var files: [UUID: [String: (running: Int, until: Date)]] = [:]

        mutating func begin(_ id: UUID, _ path: String) {
            files[id, default: [:]][path, default: (0, .distantPast)].running += 1
        }
        mutating func end(_ id: UUID, _ path: String, more: Bool) {
            guard var c = files[id]?[path] else { return }
            c.running -= 1
            c.until = more ? Date().addingTimeInterval(Self.nextPiece) : .distantPast
            files[id]?[path] = c.running > 0 || more ? c : nil
        }
        func isCopying(_ id: UUID, now: Date = Date()) -> Bool {
            files[id]?.values.contains { $0.running > 0 || $0.until > now } ?? false
        }
        /// Workspaces no longer up have none.
        mutating func keep(only running: Set<UUID>) { files = files.filter { running.contains($0.key) } }
    }

    /// How long a workspace sits idle before it is shut down — short: a boot
    /// takes seconds, and the next message brings it back unseen. The
    /// `memorySaver.idleSeconds` default overrides it (10 s at least).
    static var idleAfter: TimeInterval {
        let v = UserDefaults.standard.double(forKey: "memorySaver.idleSeconds")
        return v >= 10 ? v : 30
    }
    /// A reading as a whole number for a log line or a busy reason, never
    /// trapping (Int(_:) does on a non-finite or huge Double; the guest
    /// feeds these).
    static func whole(_ d: Double) -> String {
        guard d.isFinite else { return "?" }
        return String(Int(max(-1e15, min(1e15, d))))
    }

    /// Whether Memory saver may shut workspace `p` down: its setting on, and
    /// not a `vm run --rm` workspace (`ephemeral`) -- that one's stop
    /// deletes it with its disk, so there would be nothing for the next
    /// message to wake, and its guest-only work would be gone.
    static func watches(_ p: Profile, ephemeral: Bool) -> Bool {
        p.memorySaver && !ephemeral
    }

    /// How often each running workspace is looked at.
    static let checkEvery: TimeInterval = 10
    /// Guest CPU (all cores, %) at or above which the workspace is busy. An
    /// idle VM with an agent at its prompt reads 2–3 %.
    static let busyCPUPercent: Double = 15

    /// Network traffic (bytes in and out on all the guest's interfaces, per
    /// second since the last probe) at or above which the workspace is busy.
    /// An idle VM with an agent at its prompt moves ~0.6 KB/s (loopback).
    static let busyNetBytesPerSecond: Double = 8 * 1024

    /// How recently a fat client must have said it shows a workspace for it
    /// to count as watched: a few of its polls (every 0.75–5 s).
    static let remoteViewerFresh: TimeInterval = 15

    /// Marks the probe, so it never counts itself.
    static let probeMarker = "bromure-idle-probe"
    /// First `#net⇥<bytes>` (received + sent, all interfaces, since boot),
    /// then one line per process: `pid⇥ppid⇥comm⇥listening(0/1)⇥args⇥argv`
    /// — `args` the command line with spaces between its words, `argv` the
    /// same words joined by U+001F, so a word holding spaces stays one
    /// (`fish -C 'set -gx EDITOR vim'`, `bash --rcfile '/tmp/my rc'`). Listening
    /// = holds a TCP socket in LISTEN (another user's sockets, root's
    /// daemons, aren't readable: those are the VM's own).
    static let probeCommand = """
        /usr/bin/python3 -I -c '# \(probeMarker)
        import os
        try:
            tot = 0
            for line in open("/proc/net/dev").read().splitlines()[2:]:
                f = line.split(":", 1)[1].split()
                tot += int(f[0]) + int(f[8])
            print("#net\\t%d" % tot)
        except (OSError, IndexError, ValueError):
            pass
        inodes = set()
        for t in ("/proc/net/tcp", "/proc/net/tcp6"):
            try:
                for line in open(t).read().splitlines()[1:]:
                    f = line.split()
                    if len(f) > 9 and f[3] == "0A":
                        inodes.add(f[9])
            except OSError:
                pass
        for d in os.listdir("/proc"):
            if not d.isdigit():
                continue
            try:
                stat = open("/proc/%s/stat" % d, "rb").read()
                ppid = stat.rsplit(b")", 1)[1].split()[1].decode()
                comm = open("/proc/%s/comm" % d).read().strip()
                raw = open("/proc/%s/cmdline" % d, "rb").read()
                args = raw.replace(b"\\0", b" ").strip().decode("utf-8", "replace")
                argv = [w.decode("utf-8", "replace") for w in raw.rstrip(b"\\0").split(b"\\0")] if raw else []
            except (OSError, IndexError):
                continue
            listening = 0
            if inodes:
                try:
                    for fd in os.listdir("/proc/%s/fd" % d):
                        l = os.readlink("/proc/%s/fd/%s" % (d, fd))
                        if l.startswith("socket:[") and l[8:-1] in inodes:
                            listening = 1
                            break
                except OSError:
                    pass
            clean = lambda w: w.replace("\\t", " ").replace("\\n", " ").replace("\\x1f", " ")
            print("\\t".join((d, ppid, clean(comm), str(listening), clean(args), "\\x1f".join(clean(w) for w in argv))))
        '
        """

    /// What an idle VM runs (`comm`, at most 15 characters).
    static let baselineCommands: Set<String> = [
        "systemd", "(sd-pam)", "systemd-journal", "systemd-udevd", "systemd-network",
        "systemd-resolve", "systemd-logind", "systemd-timesyn", "systemd-userdbd",
        "systemd-userwor", "dbus-daemon", "agetty", "login", "containerd", "dockerd",
        "cron", "rsyslogd", "polkitd", "chronyd", "irqbalance", "udisksd", "multipathd",
        "snapd", "ModemManager", "networkd-dispat", "packagekitd", "unattended-upgr",
        "tmux: server", "bash", "sh", "dash", "zsh", "fish", "sudo", "su",
    ]
    static let shells: Set<String> = ["bash", "sh", "dash", "zsh", "fish"]

    /// A shell running a command — `bash -c '…'`, `sh script.sh` — rather
    /// than one waiting at a prompt (`-bash`, `bash -l`, `zsh -i`). Its own
    /// work (`read -t 600`, a `while` loop of builtins) shows no other
    /// process, so with no child left it is the busy one.
    static func shellRunsCommand(_ p: Proc) -> Bool { shellRun(p) != nil }

    /// A shell's command: given inline (`-c`, fish's `--command`) or a script
    /// file. An agent's tool calls are inline; a script it starts itself
    /// (Hermes's process supervisor) is its own machinery.
    enum ShellRun { case inline, script }
    static func shellRun(_ p: Proc) -> ShellRun? {
        guard shells.contains(p.comm) else { return nil }
        // Options that take a value: the value isn't a script. (fish's -C
        // is its init command; elsewhere -C is noclobber, valueless.)
        let valued: Set<String> = p.comm == "fish"
            ? ["-C", "--init-command", "-p", "--profile", "-f", "--features", "-d", "--debug"]
            : ["--rcfile", "--init-file", "-o", "+o", "-O", "+O"]
        var args = p.words.dropFirst()
        while let a = args.first {
            args = args.dropFirst()
            if a == "--" { return args.isEmpty ? nil : .script }     // a script follows
            if valued.contains(a) { args = args.dropFirst(); continue }
            if a == "--command" || a.hasPrefix("--command=") { return .inline }   // fish
            if a.hasPrefix("--") { continue }
            if a.hasPrefix("-") || a.hasPrefix("+") {
                if a.dropFirst().contains("c") { return .inline }    // -c, -lc, -ec…
                continue
            }
            return .script
        }
        return nil
    }

    /// The VM's own: `baselineCommands`, and any systemd service (they come
    /// and go on demand — systemd-timedated, systemd-hostnamed…).
    static func isBaseline(_ p: Proc) -> Bool {
        baselineCommands.contains(p.comm) || p.comm.hasPrefix("systemd-")
    }
    /// Bromure's guest helpers: agentd, the MCP servers and the token agents
    /// run from the meta share; agentd's fast-boot launcher (which runs it in
    /// its own process once the image has it) from /usr/local/lib/bromure.
    /// What they run is the VM's own too: agentd runs the host's probes and
    /// polls.
    static let helperPaths = ["/mnt/bromure-meta/", "/usr/local/lib/bromure/"]
    static func isHelper(_ p: Proc) -> Bool { helperPaths.contains { p.args.contains($0) } }

    struct Proc: Equatable {
        let pid: Int
        let ppid: Int
        let comm: String
        let listening: Bool
        let args: String
        /// The command line's words as the process got them (nil: only
        /// `args` known — then split at its spaces).
        var argv: [String]? = nil

        /// Its words: a quoted option value with spaces is one.
        var words: [String] { argv ?? args.split(separator: " ").map(String.init) }
    }

    static func parse(_ out: String) -> [Proc] {
        out.split(whereSeparator: \.isNewline).compactMap { raw in
            let f = raw.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5, let pid = Int(f[0]), let ppid = Int(f[1]) else { return nil }
            let argv = f.count > 5 && !f[5].isEmpty
                ? f[5].split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init) : nil
            return Proc(pid: pid, ppid: ppid, comm: f[2], listening: f[3] == "1",
                        args: f[4].isEmpty ? f[2] : f[4], argv: argv)
        }
    }

    /// The agents, by the names their processes show (as the session
    /// engine's tab probe knows them).
    static let agentPattern: NSRegularExpression = {
        let names = AgentSessionEngine.agentNames.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        return try! NSRegularExpression(pattern: "(^|[^A-Za-z0-9])(\(names))([^A-Za-z]|$)")
    }()

    /// The program is an agent: its name, or the script its interpreter
    /// runs (`node …/codex.js`, `python3 -m hermes_cli.main`). Not a shell
    /// whose command names one — nor any other program's argument: `gzip
    /// 'backup gemini.tar'` is a job, not Gemini (its file name was matched,
    /// and the job, taken for an idle agent, could be shut down mid-run).
    static func isAgent(_ p: Proc) -> Bool {
        if isBaseline(p) { return false }
        func named(_ t: String) -> Bool {
            agentPattern.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil
        }
        let words = p.words
        let program = words.first.map { ($0 as NSString).lastPathComponent } ?? ""
        if named(p.comm) || named(program) { return true }
        guard let interpreter = Interpreter(program) ?? Interpreter(p.comm),
              let entry = interpreter.script(words.dropFirst()) else { return false }
        return isAgentEntry(entry)
    }

    /// An interpreter's script or module that IS an agent's entry point —
    /// matched exactly, not as a word somewhere in its name (as a program's
    /// own name is): `tools.gemini_export`, `gemini-pack.js` or a
    /// `claude_helper.py` aren't Gemini or Claude, and the job, taken for an
    /// idle agent, could be shut down mid-run.
    ///
    /// - A Python module: its package root is the agent's (`hermes_cli.main`).
    /// - A script: its name is the agent's, extension aside (`…/codex.js`,
    ///   a `/usr/bin/claude` shim), or it's inside the agent's installed
    ///   package (`node_modules/@anthropic-ai/claude-code/cli.js`).
    static func isAgentEntry(_ entry: Interpreter.Entry) -> Bool {
        switch entry {
        case .module(let m):
            return agentPackage(String(m.split(separator: ".").first ?? ""))
        case .path(let path):
            let parts = path.split(separator: "/").map(String.init)
            guard let leaf = parts.last else { return false }
            let stem = (leaf as NSString).deletingPathExtension   // `codex.js`, not `claude.json.js`
            if agentPackage(stem) { return true }
            // Inside an installed package (node_modules, site-packages…):
            // the package's own directory, never one further in --
            // `node_modules/reporting/cursor/export.js` is the `reporting`
            // package's, not Cursor (Finding CWE-697). Before the leaf
            // only: a script named `node_modules` ran the range backwards.
            let installs: Set<String> = ["node_modules", "site-packages", "dist-packages"]
            let dirs = parts.dropLast()
            guard let root = dirs.lastIndex(where: installs.contains), root + 1 < dirs.endIndex else { return false }
            let package = dirs[root + 1]
            guard package.hasPrefix("@") else { return agentPackage(package) }
            // A scoped npm package: the agent's own, scope and name.
            guard root + 2 < dirs.endIndex else { return false }
            return agentScopedPackages.contains(package + "/" + dirs[root + 2])
        }
    }

    /// The agents' scoped npm packages (as the installer names them).
    static let agentScopedPackages: Set<String> = [
        "@anthropic-ai/claude-code", "@openai/codex", "@google/gemini-cli",
        "@moonshot-ai/kimi-code", "@oh-my-pi/pi-coding-agent", "@sourcegraph/amp", "@ampcode/cli",
    ]

    /// An agent's name, alone or as its package names it (`claude-code`,
    /// `gemini-cli`, `hermes_cli`, `kimi-code`, `opencode-ai`, `cursor-agent`).
    /// As written, as a program's name is: every agent's own is lowercase,
    /// and on a guest `AMP.py` is another file than `amp.py` -- lowercased,
    /// it was Amp, and the job could be shut down mid-run (Finding CWE-697).
    static func agentPackage(_ name: String) -> Bool {
        agentPackagePattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }
    private static let agentPackagePattern: NSRegularExpression = {
        let names = AgentSessionEngine.agentNames.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
        return try! NSRegularExpression(pattern: "^(\(names))([-_](cli|code|ai|agent))?$")
    }()

    /// A program that runs a script (named after its agent: `codex.js`),
    /// each with its own options: which take a value, which run inline
    /// code. One table for all took Python's `-I` (isolated mode, no
    /// value) for Ruby's (an include directory): `python3 -I backup.py
    /// gemini.tar`'s script was `gemini.tar` — Gemini, and the backup, taken
    /// for an idle agent, could be shut down mid-run.
    enum Interpreter {
        case python, node, bun, deno, ruby, perl

        /// What it runs: a script's path, or a Python `-m` module.
        enum Entry: Equatable { case path(String), module(String) }

        init?(_ name: String) {
            switch name {
            case "node", "nodejs": self = .node
            case "bun": self = .bun
            case "deno": self = .deno
            case "ruby": self = .ruby
            case "perl": self = .perl
            default:
                guard name.hasPrefix("python") else { return nil }
                self = .python
            }
        }

        /// Options followed by a separate value. A wrong entry either way
        /// makes the wrong word the script: one missing makes its value it
        /// (`bun --require ./claude-hooks.js backup.ts` ran Claude), one
        /// listed that takes no separate value swallows the real script and
        /// makes the next argument it (`bun -c ./backup.ts gemini.tar` ran
        /// Gemini) — either way the job, taken for an idle agent, could be
        /// shut down mid-run. So Bun's are the ones checked, with Bun 1.4.2,
        /// to take the next word — its preload and the aliases it takes from
        /// Node (`--require`, `--import`) among them; not `-c`/`--config`,
        /// nor Node's `--inspect-port`, `--input-type`… it follows with none.
        var valued: Set<String> {
            switch self {
            case .python: return ["-W", "-X", "--check-hash-based-pycs"]
            case .node: return Self.nodeValued
            case .bun:
                return ["-r", "--preload", "--require", "--import", "--cwd", "--env-file",
                        "-d", "--define", "--port", "--shell", "-l", "--loader",
                        "--tsconfig-override", "--max-http-header-size", "-F", "--filter",
                        "--title", "--conditions", "--redirect-warnings", "--main-fields",
                        "--extension-order", "--jsx-factory", "--jsx-fragment",
                        "--jsx-import-source", "--jsx-runtime", "--elide-lines", "--console-depth",
                        "--user-agent", "--disable-warning", "--watch-kill-signal",
                        "--trace-event-categories", "--cpu-prof-name", "--cpu-prof-dir",
                        "--cpu-prof-interval", "--heap-prof-name", "--heap-prof-dir",
                        "--heap-prof-interval", "--install", "--unhandled-rejections",
                        "--dns-result-order", "--cron-title", "--cron-period", "--fetch-preconnect",
                        "--drop", "--feature"]
            case .deno:
                // Not `--lock`: its file only comes as `--lock=FILE`.
                return ["-c", "--config", "-L", "--log-level", "--import-map",
                        "--cert", "--location", "--seed", "--ext"]
            case .ruby:
                return ["-I", "-r", "-C", "-E", "--encoding", "--external-encoding", "--internal-encoding",
                        "--enable", "--disable"]
            case .perl: return ["-I", "-M", "-m"]
            }
        }

        /// Node's options that take a separate value (`--name value`).
        private static let nodeValued: Set<String> = [
            "-r", "--require", "--import", "--loader", "--experimental-loader", "-C", "--conditions",
            "--input-type", "--inspect-port", "--debug-port", "--title", "--env-file", "--env-file-if-exists",
            "--watch-path", "--redirect-warnings", "--icu-data-dir", "--openssl-config", "--diagnostic-dir",
            "--report-dir", "--report-directory", "--report-filename", "--report-signal",
            "--heapsnapshot-signal", "--secure-heap", "--secure-heap-min", "--disable-warning",
            "--experimental-default-type", "--unhandled-rejections", "--dns-result-order",
            "--test-reporter", "--test-reporter-destination", "--test-name-pattern", "--test-skip-pattern",
            "--tls-cipher-list", "--tls-keylog", "--localstorage-file", "--trace-event-categories",
            "--trace-event-file-pattern", "--cpu-prof-dir", "--cpu-prof-name", "--heap-prof-dir",
            "--heap-prof-name",
        ]

        /// Options whose code is inline: no script.
        var inline: Set<String> {
            switch self {
            case .python: return ["-c"]
            case .node, .bun: return ["-e", "--eval", "-p", "--print"]
            case .deno: return []   // `deno eval`, a subcommand
            case .ruby: return ["-e"]
            case .perl: return ["-e", "-E"]
            }
        }

        /// Python, Ruby and Perl read short options letter by letter, a
        /// value attached or in the next word: `-pe's/a/b/'`, `-Ic 'code'`,
        /// `-Wignore`, `-mhermes_cli.main`. Matching whole words only, `perl
        /// -p -e's/foo/bar/' gemini.log` skipped its inline code and took the
        /// input file for the script — Gemini, and the filter, taken for an
        /// idle agent, could be shut down mid-read.
        private var bundles: Bool { self == .python || self == .ruby || self == .perl }

        /// The letters whose value is the rest of the word, or the next one
        /// when that's empty.
        private var valuedLetters: Set<Character> {
            switch self {
            case .python: return ["W", "X"]
            case .ruby: return ["I", "r", "C", "E"]
            case .perl: return ["I", "M", "m"]
            default: return []
            }
        }

        /// The letters whose value, if any, is only the rest of the word
        /// (`-i.bak`, `-F:`).
        private var attachedLetters: Set<Character> {
            switch self {
            case .ruby: return ["F", "i", "x", "W", "T", "K"]
            case .perl: return ["i", "x", "C", "d", "D", "F"]
            default: return []
            }
        }

        /// The letters whose value is only digits, the bundle going on after
        /// them (`-lne`, `-0777ne`: the `e` is still read).
        private var digitLetters: Set<Character> {
            switch self {
            case .ruby: return ["0"]
            case .perl: return ["0", "l"]
            default: return []
            }
        }

        /// One bundled short-option word: its inline code (nil), a Python
        /// module, or how many following words it takes (0 or 1).
        private enum Bundle { case inline, module(String?), takes(Int) }
        private func bundle(_ word: String) -> Bundle {
            var letters = Substring(word.dropFirst())
            while let c = letters.first {
                letters = letters.dropFirst()
                if inline.contains("-" + String(c)) { return .inline }   // the code: attached, or next
                if self == .python, c == "m" { return .module(letters.isEmpty ? nil : String(letters)) }
                if valuedLetters.contains(c) { return .takes(letters.isEmpty ? 1 : 0) }
                if attachedLetters.contains(c) { return .takes(0) }
                if digitLetters.contains(c) {
                    // Octal (`-l0`, `-0777`), or Perl's hex after `x`
                    // (`-0x1F`) — only when all the rest is hex: `-0x/tmp/M`
                    // is `-0` then `-x/tmp/M` (a directory), whose `M` read
                    // as an option took the script, `backup.pl`, for its
                    // value. Not `e` either, which in `-le` is the code.
                    if self == .perl, c == "0", letters.first == "x",
                       letters.dropFirst().allSatisfy(\.isHexDigit) {
                        letters = ""
                    } else {
                        letters = letters.drop(while: { ("0"..."7").contains($0) })
                    }
                }
            }
            return .takes(0)
        }

        /// The script it runs: its first argument that isn't an option (or
        /// an option's value, or Bun's and Deno's `run`), or a Python `-m`
        /// module. nil for inline code.
        func script(_ args: ArraySlice<String>) -> Entry? {
            var it = args.makeIterator()
            var first = true
            while let a = it.next() {
                defer { first = false }
                if a == "--" { return it.next().map(Entry.path) }
                if bundles, a.hasPrefix("-"), !a.hasPrefix("--"), a.count > 1 {
                    switch bundle(a) {
                    case .inline: return nil
                    case .module(let m): return (m ?? it.next()).map(Entry.module)
                    case .takes(let n): if n > 0 { _ = it.next() }
                    }
                    continue
                }
                if inline.contains(a) { return nil }
                // `--eval=code`, `--print=code`: inline too.
                if let eq = a.firstIndex(of: "="), inline.contains(String(a[..<eq])) { return nil }
                if valued.contains(a) { _ = it.next(); continue }
                if a.hasPrefix("-") { continue }
                if first, self == .bun || self == .deno {
                    if a == "run" { continue }
                    if self == .deno, a == "eval" { return nil }
                }
                return .path(a)
            }
            return nil
        }
    }

    /// A program whose descendants are the VM's own or an agent's.
    private static func covers(_ p: Proc) -> Bool {
        p.args.contains(probeMarker) || isHelper(p) || isAgent(p)
    }

    /// The command lines the profile's stdio MCP servers are started with,
    /// as the probe shows a process's (`launchKey`): an agent starts each
    /// itself and keeps it for its whole run. One configured through a
    /// shell (`sh -c 'node server.js'`) reads like a tool call's shell
    /// otherwise — its idle server kept the workspace up for good.
    static func mcpLaunchers(_ servers: [MCPServer]) -> Set<String> {
        var out = Set<String>()
        for s in servers where s.enabled {
            var command = s.command, args = s.arguments
            // Raw JSON (used as-is in the agent's config when it parses).
            if !s.rawJSON.isEmpty, let data = s.rawJSON.data(using: .utf8),
               let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                guard let c = raw["command"] as? String else { continue }
                command = c; args = raw["args"] as? [String] ?? []
            } else if s.transport != .stdio {
                continue
            }
            guard !command.isEmpty else { continue }
            out.insert(launchKey([command] + args))
        }
        return out
    }

    /// A command line compared by: its words space-joined (tabs and newlines
    /// as spaces, as the probe prints them), the program by its name alone
    /// (`sh` and `/bin/sh` alike).
    static func launchKey(_ words: [String]) -> String {
        guard let first = words.first else { return "" }
        let all = [(first as NSString).lastPathComponent] + words.dropFirst()
        return all.joined(separator: " ")
            .replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Launchers an agent may run its commands through, which stay as their
    /// parent: a sandbox (`bwrap` — Claude Code's and Codex's on Linux),
    /// `timeout`, `sudo`… Seen through: what they run is the agent's command.
    /// (`comm`, at most 15 characters.)
    static let commandWrappers: Set<String> = [
        "bwrap", "firejail", "nsjail", "unshare", "setsid", "timeout", "sudo", "su",
        "runuser", "nice", "ionice", "env", "nohup", "stdbuf", "flock", "script",
    ]

    /// The programs that keep the VM busy, by name, without repeats.
    /// `mcpLaunchers`: the profile's (`mcpLaunchers(_:)`) — an agent's child
    /// running one of those is its own, shell or not.
    static func busyPrograms(_ procs: [Proc], mcpLaunchers: Set<String> = []) -> [String] {
        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        // An agent's own programs (its MCP servers, which it starts itself
        // and which run as long as it does) are its; a job its tool started
        // through a shell (`bash -c 'make'`, a background build, or a shell
        // it keeps for its commands) is work still going after the agent's
        // turn ended — not covered, also behind a sandbox or other launcher
        // (`bwrap … bash -c 'make'`). A script it runs itself is its own.
        func covered(_ p: Proc) -> Bool {
            var cur: Proc? = p
            var below: Proc?
            // The agent's direct child, wrapper or not: what an MCP server's
            // config names (`timeout 1d sh -c 'node server.js'` starts with
            // `timeout`, not with the shell behind it).
            var direct: Proc?
            var n = 0
            while let c = cur, c.pid > 1, n < 64 {
                if covers(c) {
                    if let b = below, isAgent(c), shells.contains(b.comm), shellRun(b) != .script,
                       ![b, direct].contains(where: { $0.map { mcpLaunchers.contains(launchKey($0.words)) } ?? false }) {
                        return false
                    }
                    return true
                }
                // The agent's child that counts is the first below any
                // launchers it went through.
                if below == nil || !commandWrappers.contains(c.comm) { below = c }
                direct = c
                cur = byPID[c.ppid]; n += 1
            }
            return false
        }
        let parents = Set(procs.map(\.ppid))
        var out: [String] = []
        for p in procs.sorted(by: { $0.pid < $1.pid }) {
            if p.pid <= 2 || p.ppid == 2 { continue }                // init, kernel threads
            if p.args.contains(probeMarker) { continue }
            // A shell at a prompt is the VM's own; one running a command with
            // no child is running it itself (builtins). With children, those
            // say whether it's busy (`bash -c claude` is the agent's).
            let working = shellRunsCommand(p) && !parents.contains(p.pid)
            let mine = (isBaseline(p) && !working) || isHelper(p)
            // Listening: a server, wherever it was started — unless it is the
            // VM's own (agentd's ports, systemd-resolved). A port an
            // agent holds itself says nothing (Claude Code keeps one open
            // for as long as it runs), but Hermes's gateway stays busy: it
            // takes messages from outside and runs its own schedule, which
            // an off VM can't.
            let serves = p.listening && (!isAgent(p) || isGateway(p))
            let busy = serves ? !mine : !(mine || covered(p))
            guard busy else { continue }
            let name = p.comm.isEmpty ? p.args : p.comm
            if !out.contains(name) { out.append(name) }
        }
        return out
    }

    /// Hermes's gateway (`hermes … gateway run`).
    static func isGateway(_ p: Proc) -> Bool { isAgent(p) && p.words.dropFirst().contains("gateway") }

    /// The workspace runs the Switchboard: one starting, or bound to a live
    /// tab. A record left by a launch that failed (no tab, not starting,
    /// not ended either) isn't — it kept the machine up for good.
    static func runsSwitchboard(_ id: Profile.ID, in sessions: [AgentSession]) -> Bool {
        sessions.contains {
            $0.profileID == id && $0.isSwitchboard && !$0.isArchived && !$0.isDeleted
                && ($0.isLaunching || $0.windowIndex != nil)
        }
    }

    /// The probe's network byte counter (nil: none reported).
    static func netBytes(_ out: String) -> UInt64? {
        for raw in out.split(whereSeparator: \.isNewline) where raw.hasPrefix("#net\t") {
            return UInt64(raw.dropFirst(5))
        }
        return nil
    }

    /// Bytes per second between two readings of the counter; nil when it
    /// went backwards (the guest rebooted) or no time passed.
    static func netRate(from old: UInt64, to new: UInt64, seconds: TimeInterval) -> Double? {
        guard new >= old, seconds > 0 else { return nil }
        return Double(new - old) / seconds
    }

    /// What a workspace looks like at one check, before the process probe
    /// (run only when this says idle).
    struct Snapshot {
        var onScreen = false
        /// A fat client (Mac or iPad) has it on screen, as it reported on a
        /// recent poll.
        var remoteViewer = false
        /// Someone is connected to one of its terminals over SSH or the CLI
        /// (`vm attach`, `vm exec -it`, the SSH menu).
        var terminalAttached = false
        var sessionLaunching = false
        /// A delegation message is on its way to a session here (see
        /// `DelegationEngine.holdsWorkspaceAwake`).
        var messageOwed = false
        /// A Switchboard lives here: phone messages and findings are typed
        /// straight into it, with no wake on the way.
        var switchboardHere = false
        /// A second agent checks a finished task here: headless, so no tab
        /// shows it working, and quiet while its model thinks.
        var taskChecked = false
        var agentStatuses: [AgentStatus] = []
        var runningContainers = 0
    }

    /// Why the workspace is busy now; nil when nothing here keeps it up.
    static func busyReason(_ s: Snapshot) -> String? {
        if s.onScreen { return "a window shows it" }
        if s.remoteViewer { return "a remote console has it open" }
        if s.terminalAttached { return "a terminal is attached (SSH or vm attach)" }
        if s.sessionLaunching { return "a session is starting" }
        if s.messageOwed { return "a message is on its way to a session here" }
        if s.switchboardHere { return "the Switchboard runs here" }
        if s.taskChecked { return "a task's work is being checked" }
        if s.agentStatuses.contains(.working) { return "an agent is working" }
        if s.agentStatuses.contains(.needsInput) { return "an agent is waiting for an answer" }
        if s.runningContainers > 0 { return "\(s.runningContainers) container(s) running" }
        return nil
    }
}

/// Terminals attached to each workspace through the server's interactive
/// pump, and when someone last typed in one. Typing counts in any of them —
/// the app's own terminal surfaces, a fat client's (Mac or iPad), the SSH
/// menu's, `vm attach`. Only the SSH/CLI ones are counted as attached
/// (`attached`/`detached`): someone is connected there, whatever they do; a
/// GUI terminal (guiConsent) says whether it's watched by being on screen
/// (`onScreen`, `RemoteViewers`). Keyed by the workspace's id (uuidString).
/// Fed from the pump threads.
final class TerminalAttaches: @unchecked Sendable {
    static let shared = TerminalAttaches()
    private let lock = NSLock()
    private var live: [String: Int] = [:]
    private var lastTyped: [String: Date] = [:]

    func attached(_ id: String) { lock.lock(); live[id, default: 0] += 1; lock.unlock() }
    func detached(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        let n = (live[id] ?? 1) - 1
        live[id] = n > 0 ? n : nil
    }
    func count(_ id: String) -> Int { lock.lock(); defer { lock.unlock() }; return live[id] ?? 0 }

    func typed(_ id: String) { lock.lock(); lastTyped[id] = Date(); lock.unlock() }
    func lastInput(_ id: String) -> Date? { lock.lock(); defer { lock.unlock() }; return lastTyped[id] }
}

/// The workspaces fat clients (Mac or iPad) show, as each says on its
/// `/state` polls (`X-Bromure-Viewing`): per workspace, when a client last
/// said it had it on screen. A client's activity elsewhere — another
/// workspace, a terminal it left attached to this one — says nothing here.
/// Only running workspaces' ids are kept, and only while fresh: a client
/// sending made-up ids on every poll can't grow it (CWE-401).
final class RemoteViewers: @unchecked Sendable {
    static let shared = RemoteViewers()
    private let lock = NSLock()
    private var seen: [UUID: Date] = [:]
    /// The running workspaces, as Memory saver's last tick saw them.
    private var running: Set<UUID> = []

    /// A poll's header value: workspace ids, comma-separated. Any other id
    /// (never a workspace, deleted, not running) is ignored.
    func note(header: String, at now: Date = Date()) {
        let ids = header.split(separator: ",").compactMap {
            UUID(uuidString: $0.trimmingCharacters(in: .whitespaces))
        }
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        prune(now)
        for id in ids where running.contains(id) { seen[id] = now }
    }

    /// Memory saver's tick: the workspaces running now. The others' entries go.
    func keep(only ids: Set<UUID>, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        running = ids
        prune(now)
    }

    /// Entries held now (tests).
    var count: Int { lock.lock(); defer { lock.unlock() }; return seen.count }

    /// Drops what no `watching` can count any more: not running, or older
    /// than the freshness window. Under `lock`.
    private func prune(_ now: Date) {
        seen = seen.filter { running.contains($0.key) && now.timeIntervalSince($0.value) < MemorySaver.remoteViewerFresh }
    }

    /// A client said it shows workspace `id` within the last `seconds`.
    func watching(_ id: UUID, within seconds: TimeInterval, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let at = seen[id] else { return false }
        return now.timeIntervalSince(at) < seconds
    }
}
