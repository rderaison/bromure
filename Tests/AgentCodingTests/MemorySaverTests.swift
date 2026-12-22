import Foundation
import Testing
#if canImport(ACLinux)
@testable import ACLinux
#else
@testable import bromure_ac
#endif

/// Memory saver: what counts as busy in a workspace (captured from a real
/// guest with `MemorySaver.probeCommand`), and the setting itself.
@Suite("Memory saver")
struct MemorySaverTests {
    /// An idle workspace: the VM's own, a shell in tab 0, Claude Code at its
    /// prompt in tab 1 with Bromure's MCP servers under it, a kernel thread
    /// and the probe itself.
    static let idle = """
        1\t0\tsystemd\t0\t/sbin/init
        200\t1\tsystemd-journal\t0\t/usr/lib/systemd/systemd-journald
        269\t1\tsystemd-udevd\t0\t/usr/lib/systemd/systemd-udevd
        280\t1\tsystemd-network\t0\t/usr/lib/systemd/systemd-networkd
        347\t1\tsystemd-resolve\t0\t/usr/lib/systemd/systemd-resolved
        355\t1\tpython3\t1\t/usr/bin/python3 /mnt/bromure-meta/bromure-agentd.py
        356\t1\tdbus-daemon\t0\t@dbus-daemon --system --address=systemd: --nofork --nopidfile --systemd-activation --syslo
        359\t1\tsystemd-logind\t0\t/usr/lib/systemd/systemd-logind
        366\t1\tagetty\t0\t/sbin/agetty -o -p -- \\u --keep-baud 115200,57600,38400,9600 - vt220
        369\t1\tlogin\t0\t/bin/login -f --
        377\t1\tcontainerd\t0\t/usr/bin/containerd
        1074\t1\tsystemd\t0\t/usr/lib/systemd/systemd --user
        1086\t1074\t(sd-pam)\t0\t(sd-pam)
        1341\t369\tbash\t0\t-bash
        1965\t1\tdockerd\t0\t/usr/bin/dockerd -H fd:// --containerd=/run/containerd/containerd.sock
        2224\t1\ttmux: server\t0\ttmux new-session -d -s bromure -c /home/ubuntu
        2225\t2224\tbash\t0\t-bash
        3525\t2224\tbash\t0\tbash -l
        3567\t3525\tclaude\t0\tclaude
        3644\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-automations-mcp.py
        3645\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-browser-mcp.py
        3646\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-delegation-mcp.py
        3699\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-display-mcp.py
        3700\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-infra-mcp.py
        3702\t1074\tdbus-daemon\t0\t/usr/bin/dbus-daemon --session --address=systemd: --nofork --nopidfile --systemd-activ
        3\t2\tpool_workqueue_release\t0\t
        39606\t355\tpython3\t0\t/usr/bin/python3 -I -c # bromure-idle-probe import os
        """

    /// The same with `sleep 900` in tab 0 and `python3 -m http.server` in a
    /// new tab (listening).
    static let busy = """
        1\t0\tsystemd\t0\t/sbin/init
        200\t1\tsystemd-journal\t0\t/usr/lib/systemd/systemd-journald
        269\t1\tsystemd-udevd\t0\t/usr/lib/systemd/systemd-udevd
        280\t1\tsystemd-network\t0\t/usr/lib/systemd/systemd-networkd
        347\t1\tsystemd-resolve\t0\t/usr/lib/systemd/systemd-resolved
        355\t1\tpython3\t1\t/usr/bin/python3 /mnt/bromure-meta/bromure-agentd.py
        356\t1\tdbus-daemon\t0\t@dbus-daemon --system --address=systemd: --nofork --nopidfile --systemd-activation --syslo
        359\t1\tsystemd-logind\t0\t/usr/lib/systemd/systemd-logind
        366\t1\tagetty\t0\t/sbin/agetty -o -p -- \\u --keep-baud 115200,57600,38400,9600 - vt220
        369\t1\tlogin\t0\t/bin/login -f --
        377\t1\tcontainerd\t0\t/usr/bin/containerd
        1074\t1\tsystemd\t0\t/usr/lib/systemd/systemd --user
        1086\t1074\t(sd-pam)\t0\t(sd-pam)
        1341\t369\tbash\t0\t-bash
        1965\t1\tdockerd\t0\t/usr/bin/dockerd -H fd:// --containerd=/run/containerd/containerd.sock
        2224\t1\ttmux: server\t0\ttmux new-session -d -s bromure -c /home/ubuntu
        2225\t2224\tbash\t0\t-bash
        3525\t2224\tbash\t0\tbash -l
        3567\t3525\tclaude\t0\tclaude
        3644\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-automations-mcp.py
        3645\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-browser-mcp.py
        3646\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-delegation-mcp.py
        3699\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-display-mcp.py
        3700\t3567\tpython3\t0\tpython3 /mnt/bromure-meta/bromure-infra-mcp.py
        3702\t1074\tdbus-daemon\t0\t/usr/bin/dbus-daemon --session --address=systemd: --nofork --nopidfile --systemd-activ
        40074\t2225\tsleep\t0\tsleep 900
        40076\t2224\tbash\t0\t-bash
        40129\t40076\tpython3\t1\tpython3 -m http.server 8765
        """

    @Test("An idle VM with an agent at its prompt runs nothing that keeps it up")
    func idleVM() {
        let procs = MemorySaver.parse(Self.idle)
        #expect(procs.count >= 25)
        #expect(procs.contains { $0.comm == "claude" })
        #expect(procs.first { $0.args.contains("bromure-agentd.py") }?.listening == true)
        #expect(MemorySaver.busyPrograms(procs) == [])
    }

    @Test("A quiet command in a shell and a server in another tab keep it up")
    func busyVM() {
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(Self.busy)) == ["sleep", "python3"])
    }

    @Test("A port an agent holds, or one of Bromure's own programs, doesn't keep the VM up; a server does")
    func agentPort() {
        func busy(_ line: String) -> [String] { MemorySaver.busyPrograms(MemorySaver.parse(line)) }
        // As seen in an idle workspace: two Claudes with a port each, and
        // agentd with the local models' (11434).
        #expect(busy("""
            1192100\t1\tpython3\t1\t/usr/bin/python3 -s /usr/local/lib/bromure/agentd-launch.py
            1767887\t650\tclaude\t1\tclaude --resume 31491ee5-4430-4774-a808-010e209d3665
            1767888\t650\tclaude\t1\tclaude --resume 8bad9982-09f1-48b2-8aa2-0c2f65a62a98
            """).isEmpty)
        #expect(busy("10\t1\tnode\t1\tnode /usr/lib/node_modules/@openai/codex/bin/codex.js").isEmpty)
        #expect(busy("10\t1\tpython3\t1\tpython3 /mnt/bromure-meta/bromure-vm-bridge.py").isEmpty)
        // Hermes's gateway answers messages from outside: up.
        #expect(busy("10\t1\thermes\t1\tpython3 -m hermes_cli.main --profile default gateway run --quiet") == ["hermes"])
        // A server an agent started and left running, or anyone's: up.
        #expect(busy("10\t1\tclaude\t1\tclaude\n11\t10\tnode\t1\tnode server.js") == ["node"])
        #expect(busy("10\t1\tnode\t1\tnode claude-demo-server.js") == ["node"])
        #expect(busy("10\t1\tpython3\t1\tpython3 -m http.server 11434") == ["python3"])
    }

    @Test("What an agent runs is its own, unless it listens on a port")
    func agentChildren() {
        let lines = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "10\t1\ttmux: server\t0\ttmux new-session -d -s bromure",
            "11\t10\tbash\t0\tbash -l",
            "12\t11\tnode\t0\tnode /usr/lib/node_modules/@openai/codex/bin/codex.js",
            "13\t12\tnode\t0\tnode /home/ubuntu/.npm/_npx/x/mcp-server-git",
            "14\t12\tbash\t0\t/bin/bash -c npm run dev",
            "15\t14\tnode\t1\tnode /home/ubuntu/app/node_modules/.bin/vite",
            "20\t10\tbash\t0\t-bash",
            "21\t20\tvim\t0\tvim notes.md",
            "30\t1\tpython3\t1\t/usr/bin/python3 /mnt/bromure-meta/bromure-agentd.py",
            "31\t30\tbash\t0\tbash -c tmux list-panes",
            "32\t31\tps\t0\tps -t pts/1 -o args=",
            // A systemd service started on demand.
            "35\t1\tsystemd-timedat\t0\t/usr/lib/systemd/systemd-timedated",
            // agentd from its fast-boot launcher (a later boot of the image).
            "40\t1\tpython3\t1\t/usr/bin/python3 -s /usr/local/lib/bromure/agentd-launch.py",
            "41\t40\tbash\t0\tbash -c tmux list-windows",
            "42\t41\ttmux\t0\ttmux list-windows -t bromure",
            // Hermes's gateway: the agent itself, listening (it answers
            // messages from outside) — it keeps the VM up. Its MCP servers and
            // supervisor are its own.
            "50\t1\thermes\t1\t/opt/hermes/tools/python-3.14.9/bin/python3 -m hermes_cli.main --profile default gateway run --quiet --idle-exit",
            "51\t50\tsh\t0\t/bin/sh /opt/hermes/hermes-agent/hermes_cli/process_supervisor.sh 50",
            "52\t50\tpython3\t0\t/usr/bin/python3 /mnt/bromure-meta/bromure-infra-mcp.py",
        ].joined(separator: "\n")
        // codex's MCP server is its own; the dev server it started listens;
        // vim in a shell is the user's; agentd's commands are the VM's;
        // Hermes's gateway listens.
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines)) == ["node", "vim", "hermes"])
        #expect(MemorySaver.isAgent(.init(pid: 12, ppid: 11, comm: "node", listening: false,
                                          args: "node /usr/lib/node_modules/@openai/codex/bin/codex.js")))
        #expect(!MemorySaver.isAgent(.init(pid: 11, ppid: 10, comm: "bash", listening: false,
                                           args: "bash -c claude --continue")))
    }

    @Test("An agent is a program's own name, or its interpreter's script — never another program's argument")
    func agentByProgram() {
        // Regression: `isAgent` searched the first argument of any program,
        // and since argv keeps multiword arguments whole, `gzip 'backup
        // gemini.tar'` matched Gemini: the job, taken for an idle agent, was
        // left out of what keeps the VM up — shut down mid-compression.
        func proc(_ comm: String, _ argv: [String]) -> MemorySaver.Proc {
            .init(pid: 9, ppid: 1, comm: comm, listening: false, args: argv.joined(separator: " "), argv: argv)
        }
        #expect(!MemorySaver.isAgent(proc("gzip", ["gzip", "backup gemini.tar"])))
        #expect(!MemorySaver.isAgent(proc("gzip", ["gzip", "gemini.tar"])))
        #expect(!MemorySaver.isAgent(proc("vim", ["vim", "notes about cursor.md"])))
        #expect(!MemorySaver.isAgent(proc("cp", ["cp", "amp.json", "/tmp/claude.json"])))
        // A terminal's job with such a name keeps the VM up.
        let job = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n"
            + "21\t20\tgzip\t0\tgzip backup gemini.tar\tgzip\u{1F}backup gemini.tar"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(job)) == ["gzip"])
        // Agents: by name, or the script their interpreter runs.
        #expect(MemorySaver.isAgent(proc("claude", ["claude", "--continue"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "--no-warnings", "/opt/gemini/gemini.js", "chat"])))
        #expect(MemorySaver.isAgent(proc("python3", ["/usr/bin/python3", "-m", "hermes_cli.main", "gateway"])))
        #expect(MemorySaver.isAgent(proc("MainThread", ["/home/u/.local/bin/aider", "--yes"])))
        // An interpreter's inline code or a data argument isn't its script.
        #expect(!MemorySaver.isAgent(proc("node", ["node", "-e", "require('claude')"])))
        #expect(!MemorySaver.isAgent(proc("python3", ["python3", "-c", "print('gemini')"])))
        #expect(!MemorySaver.isAgent(proc("node", ["node", "server.js", "codex.json"])))
        // An option's value isn't the script; `deno run` / `bun run` aren't either.
        #expect(!MemorySaver.isAgent(proc("node", ["node", "-r", "claude-hooks", "server.js"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "--require", "tsx", "/opt/codex/codex.js"])))
        #expect(MemorySaver.isAgent(proc("bun", ["bun", "run", "/opt/amp/amp.js"])))
        // Regression (CWE-697): one option table for every interpreter took
        // Python's `-I` (isolated mode, no value) as taking one, and `run`
        // as Bun's and Deno's subcommand for all — the script became the
        // data file, `gemini.tar`, and the job an idle agent.
        #expect(!MemorySaver.isAgent(proc("python3", ["python3", "-I", "backup.py", "gemini.tar"])))
        #expect(!MemorySaver.isAgent(proc("python3", ["python3", "run", "gemini.tar"])))
        #expect(MemorySaver.isAgent(proc("python3", ["python3", "-I", "/opt/aider/aider.py"])))
        #expect(MemorySaver.isAgent(proc("python3", ["python3", "-W", "ignore", "-m", "hermes_cli.main"])))
        // Ruby's and Perl's -I do take a directory.
        #expect(!MemorySaver.isAgent(proc("ruby", ["ruby", "-I", "lib", "backup.rb", "codex.tar"])))
        #expect(MemorySaver.isAgent(proc("ruby", ["ruby", "-I", "/opt/claude", "claude.rb"])))
        // Deno: `-c` is a config file, not inline code; `deno eval` is.
        #expect(MemorySaver.isAgent(proc("deno", ["deno", "run", "-c", "deno.json", "/opt/amp/amp.ts"])))
        #expect(!MemorySaver.isAgent(proc("deno", ["deno", "eval", "console.log('claude')"])))
        // Regression (CWE-697): Bun takes Node's --require/--import (as
        // --preload); its table lacked them, so the preload was the script.
        for flag in ["--require", "--import", "-r", "--preload"] {
            #expect(!MemorySaver.isAgent(proc("bun", ["bun", flag, "./claude-hooks.js", "backup.ts"])))
            let job = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tbun\t0\t"
                + "bun \(flag) ./claude-hooks.js backup.ts\tbun\u{1F}\(flag)\u{1F}./claude-hooks.js\u{1F}backup.ts"
            #expect(MemorySaver.busyPrograms(MemorySaver.parse(job)) == ["bun"])
        }
        #expect(MemorySaver.isAgent(proc("bun", ["bun", "--require", "./hooks.js", "/opt/amp/amp.js"])))
        // Regression (CWE-697): Bun's table took Node's options and more,
        // most of which Bun doesn't follow with a value — `-c ./backup.ts`
        // swallowed the script and the data, `gemini.tar`, became it.
        for flag in ["-c", "--inspect-port", "--env-file-if-exists", "--diagnostic-dir", "--input-type"] {
            #expect(!MemorySaver.isAgent(proc("bun", ["bun", flag, "./backup.ts", "gemini.tar"])))
            let job = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tbun\t0\t"
                + "bun \(flag) ./backup.ts gemini.tar\tbun\u{1F}\(flag)\u{1F}./backup.ts\u{1F}gemini.tar"
            #expect(MemorySaver.busyPrograms(MemorySaver.parse(job)) == ["bun"])
        }
        // …and those Bun does follow with a value still take it: the value
        // isn't the script.
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--env-file", "gemini.env", "backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--cwd", "/opt/amp", "backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "-d", "codex=1", "-F", "claude", "backup.ts"])))
        #expect(MemorySaver.isAgent(proc("bun", ["bun", "--env-file", ".env", "/opt/amp/amp.js"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--user-agent", "gemini", "./backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--drop", "gemini", "--feature", "codex", "./backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--cpu-prof", "--cpu-prof-dir", "/opt/amp", "./backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("bun", ["bun", "--cron-title", "gemini", "--cron-period", "* * * * *", "./backup.ts"])))
        #expect(!MemorySaver.isAgent(proc("deno", ["deno", "run", "--lock", "./backup.ts", "gemini.tar"])))
        // Node's other separate-value options, the same way.
        #expect(!MemorySaver.isAgent(proc("node", ["node", "--title", "codex", "backup.js"])))
        #expect(!MemorySaver.isAgent(proc("node", ["node", "--input-type", "module", "--env-file", "gemini.env", "job.js"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "--title", "x", "/opt/codex/codex.js"])))
        // Regression (CWE-697): bundled short options, code attached —
        // `-e's/foo/bar/'` is one word — were skipped, and the input file
        // became the script (Gemini).
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-p", "-es/foo/bar/g", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-pe", "s/foo/bar/g", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-i.bak", "-lne", "print", "codex.txt"])))
        // -l and -0 take digits only: the bundle's `e` is still the code.
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-lne", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-0777ne", "print", "claude.txt"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-le", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-l012e", "gemini.log"])))
        // Regression (CWE-697): `-0x/srv/M` is `-0` then `-x/srv/M`, not a
        // hex value: its directory's `M` took `backup.pl` as its value, and
        // `gemini.log` became the script.
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-0x/srv/M", "backup.pl", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-0x/tmp/M", "backup.pl", "gemini.log"])))
        let extract = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tperl\t0\t"
            + "perl -0x/srv/M backup.pl gemini.log\tperl\u{1F}-0x/srv/M\u{1F}backup.pl\u{1F}gemini.log"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(extract)) == ["perl"])
        // An all-hex -0x is the record separator; Ruby's -0 is octal only,
        // its -x a directory too.
        #expect(MemorySaver.isAgent(proc("perl", ["perl", "-0x1F", "/opt/codex/codex.pl"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-0x1F", "-ne", "print", "gemini.log"])))
        #expect(!MemorySaver.isAgent(proc("ruby", ["ruby", "-0x/opt/I", "backup.rb", "claude.log"])))
        #expect(!MemorySaver.isAgent(proc("ruby", ["ruby", "-pe", "gsub(/a/, 'b')", "claude.txt"])))
        #expect(!MemorySaver.isAgent(proc("python3", ["python3", "-Ic", "print(1)", "gemini.tar"])))
        #expect(!MemorySaver.isAgent(proc("node", ["node", "--eval=require('x')", "amp.js"])))
        #expect(MemorySaver.isAgent(proc("python3", ["python3", "-mhermes_cli.main", "gateway"])))
        #expect(MemorySaver.isAgent(proc("python3", ["python3", "-Wignore", "-u", "/opt/aider/aider.py"])))
        #expect(MemorySaver.isAgent(proc("perl", ["perl", "-Ilib", "-w", "/opt/codex/codex.pl"])))
        #expect(!MemorySaver.isAgent(proc("perl", ["perl", "-I", "codex", "backup.pl"])))
        let filter = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tperl\t0\t"
            + "perl -p -es/foo/bar/g gemini.log\tperl\u{1F}-p\u{1F}-es/foo/bar/g\u{1F}gemini.log"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(filter)) == ["perl"])
        // Regression (CWE-697): an interpreter's module or script was
        // matched like a program name — any agent's name as a word in it —
        // so `tools.gemini_export` was Gemini. Now it must BE the agent's
        // entry point: the module's package root, the script's own name,
        // or a file inside the agent's installed package.
        for argv in [["python3", "-mtools.gemini_export", "backup.json"],
                     ["python3", "-m", "tools.gemini_export", "backup.json"],
                     ["python3", "-m", "gemini_export", "backup.json"],
                     ["python3", "-m", "tools.hermes_cli.main"],
                     ["node", "gemini-pack.js"], ["python3", "claude_helper.py"],
                     ["node", "/home/ubuntu/codex/backup.js"],
                     ["node", "/home/ubuntu/app/node_modules/left-pad/claude.json.js", "x"]] {
            #expect(!MemorySaver.isAgent(proc(argv[0], argv)), "\(argv)")
        }
        let export = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tpython3\t0\t"
            + "python3 -mtools.gemini_export backup.json\tpython3\u{1F}-mtools.gemini_export\u{1F}backup.json"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(export)) == ["python3"])
        // Regression (CWE-697): only the package's own directory counts --
        // a `cursor` folder inside another package isn't Cursor, nor an
        // agent-named package under another scope.
        for argv in [["node", "/app/node_modules/reporting/cursor/export.js"],
                     ["node", "/app/node_modules/@acme/reports/claude-code/run.js"],
                     ["node", "/app/node_modules/@acme/codex/index.js"],
                     ["python3", "/usr/lib/python3/site-packages/reporting/aider/export.py"],
                     ["node", "/app/node_modules/@anthropic-ai"], ["node", "/app/node_modules/node_modules"]] {
            #expect(!MemorySaver.isAgent(proc(argv[0], argv)), "\(argv)")
        }
        let nodeExport = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tnode\t0\t"
            + "node /app/node_modules/reporting/cursor/export.js\tnode\u{1F}/app/node_modules/reporting/cursor/export.js"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(nodeExport)) == ["node"])
        #expect(MemorySaver.isAgent(proc("node", ["node", "/usr/lib/node_modules/@oh-my-pi/pi-coding-agent/dist/cli.js"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"])))
        #expect(MemorySaver.isAgent(proc("node", ["node", "/usr/lib/node_modules/@ampcode/cli/dist/main.js"])))
        // Regression (CWE-697): names match as written -- `AMP.py` is
        // another file than Amp's, and its job keeps the workspace up.
        for argv in [["python3", "/work/AMP.py"], ["node", "/srv/Claude.js"], ["python3", "-m", "Hermes_CLI.main"],
                     ["node", "/usr/lib/node_modules/@x/Gemini-CLI/index.js"]] {
            #expect(!MemorySaver.isAgent(proc(argv[0], argv)), "\(argv)")
        }
        let amp = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tpython3\t0\t"
            + "python3 /work/AMP.py\tpython3\u{1F}/work/AMP.py"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(amp)) == ["python3"])
        // Regression (CWE-248): a script named after an install directory
        // ran a range backwards and crashed the host. A job, not an agent.
        for dir in ["node_modules", "site-packages", "dist-packages"] {
            for argv in [["perl", "-0x/srv/M", dir, "input.txt"], ["node", dir], ["python3", "/srv/\(dir)"]] {
                #expect(!MemorySaver.isAgent(proc(argv[0], argv)), "\(argv)")
                let probe = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\t\(argv[0])\t0\t"
                    + argv.joined(separator: " ") + "\t" + argv.joined(separator: "\u{1F}")
                #expect(MemorySaver.busyPrograms(MemorySaver.parse(probe)) == [argv[0]], "\(argv)")
            }
        }
        // A guest controls every word of these: no command line may trap
        // the parser (it runs in the host app). Random ones, from pieces.
        let pieces = ["-", "--", "-0", "-0x", "-0xff", "-l", "-e", "-m", "-M", "-x", "-mX", "-I", "-c", "--cwd",
                      "--eval=1", "-r", "=", ".", "/", "//", "a/", "/a", "node_modules", "site-packages",
                      "dist-packages", "node_modules/", "/node_modules", "@x/claude-code", "claude", "a.b.c",
                      "x.", ".x", "-W", "-X", "-C", "-i", "-F", ""]
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<3000 {
            let prog = ["perl", "node", "python3", "bun", "deno", "ruby"].randomElement(using: &rng)!
            let argv = [prog] + (0..<Int.random(in: 0...5, using: &rng)).map { _ in
                (0..<Int.random(in: 1...3, using: &rng)).map { _ in pieces.randomElement(using: &rng)! }.joined()
            }
            _ = MemorySaver.isAgent(proc(prog, argv))
        }
        // The agents' own entry points still are.
        for argv in [["python3", "-m", "hermes_cli.main", "gateway"], ["python3", "-maider"],
                     ["node", "/usr/bin/claude"], ["node", "/usr/local/bin/gemini", "-p", "x"],
                     ["node", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js"],
                     ["node", "/usr/lib/node_modules/@google/gemini-cli/dist/index.js"],
                     ["node", "/home/u/.npm-global/lib/node_modules/opencode-ai/bin/opencode"],
                     ["python3", "/usr/lib/python3/dist-packages/aider/main.py"]] {
            #expect(MemorySaver.isAgent(proc(argv[0], argv)), "\(argv)")
        }
        // Either job, from a terminal, keeps the VM up.
        for argv in [["python3", "-I", "backup.py", "gemini.tar"], ["python3", "run", "gemini.tar"]] {
            let job = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tbash\t0\t-bash\n21\t20\tpython3\t0\t"
                + argv.joined(separator: " ") + "\t" + argv.joined(separator: "\u{1F}")
            #expect(MemorySaver.busyPrograms(MemorySaver.parse(job)) == ["python3"])
        }
    }

    @Test("A Switchboard keeps its workspace up while starting or running, not after a failed launch")
    func switchboardRecord() {
        // Regression: a launch that failed left a record with no tab, not
        // starting and not ended — counted as running, the workspace never
        // shut down.
        let ws = UUID()
        var sb = AgentSession(profileID: ws, tool: .claude, title: "Switchboard")
        sb.role = AgentSession.switchboardRole
        sb.launchingSince = Date()
        #expect(MemorySaver.runsSwitchboard(ws, in: [sb]))             // starting
        sb.launchingSince = nil
        sb.lastError = "agent-tab: workspace unreachable"
        #expect(!MemorySaver.runsSwitchboard(ws, in: [sb]))            // failed
        sb.windowIndex = 3
        #expect(MemorySaver.runsSwitchboard(ws, in: [sb]))             // running
        #expect(!MemorySaver.runsSwitchboard(UUID(), in: [sb]))        // another workspace
        sb.archivedAt = Date()
        #expect(!MemorySaver.runsSwitchboard(ws, in: [sb]))
        // An ordinary session is no Switchboard.
        let plain = AgentSession(profileID: ws, tool: .claude, title: "x", windowIndex: 1)
        #expect(!MemorySaver.runsSwitchboard(ws, in: [plain]))
    }

    @Test("A job an agent's tool started keeps it up after the turn; the agent's own servers don't")
    func agentJobs() {
        // Regression: everything under an agent was its own, so a background
        // build it started (no port, little CPU) was killed by a shutdown
        // once the agent said done.
        let lines = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "10\t1\ttmux: server\t0\ttmux new-session -d -s bromure",
            "11\t10\tbash\t0\tbash -l",
            "12\t11\tclaude\t0\tclaude",
            // Its Bash tool's background job.
            "13\t12\tbash\t0\t/bin/bash -c -l make all 2>&1 | tee build.log",
            "14\t13\tmake\t0\tmake all",
            "15\t13\ttee\t0\ttee build.log",
            // An MCP server it started itself, through npx (whose own shell
            // is under npm, not the agent).
            "20\t12\tnpm exec\t0\tnpm exec @modelcontextprotocol/server-git",
            "21\t20\tsh\t0\tsh -c mcp-server-git",
            "22\t21\tnode\t0\tnode /home/ubuntu/.npm/_npx/x/mcp-server-git",
            "23\t12\tuvx\t0\tuvx mcp-server-fetch",
            // A shell it keeps open between commands, idle.
            "30\t12\tbash\t0\tbash",
        ].joined(separator: "\n")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines)) == ["make", "tee"])
        // Once the job is over, nothing.
        let after = lines.split(separator: "\n").filter { !$0.hasPrefix("13\t") && !$0.hasPrefix("14\t") && !$0.hasPrefix("15\t") }
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(after.joined(separator: "\n"))) == [])
        // A script the agent runs itself (Hermes's supervisor) is its own,
        // childless or not.
        let supervisor = "1\t0\tsystemd\t0\t/sbin/init\n50\t1\tclaude\t0\tclaude\n51\t50\tsh\t0\t/bin/sh ./supervisor.sh 50"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(supervisor)) == [])
        // Behind a sandbox (Claude Code's and Codex's bwrap on Linux) or
        // another launcher, a tool's job is still a job; the agent's own
        // programs behind one are still its.
        let sandboxed = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "60\t1\tclaude\t0\tclaude",
            "61\t60\tbwrap\t0\tbwrap --ro-bind / / --dev /dev -- bash -c python3 process.py",
            "62\t61\tbwrap\t0\tbwrap --ro-bind / / --dev /dev -- bash -c python3 process.py",
            "63\t62\tbash\t0\tbash -c python3 process.py",
            "64\t63\tpython3\t0\tpython3 process.py",
            "70\t1\tcodex\t0\tcodex",
            "71\t70\ttimeout\t0\ttimeout 600 bash -lc make",
            "72\t71\tbash\t0\tbash -lc make",
            "73\t72\tmake\t0\tmake",
            "80\t60\tbwrap\t0\tbwrap -- node mcp-server.js",
            "81\t80\tnode\t0\tnode mcp-server.js",
        ].joined(separator: "\n")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(sandboxed)) == ["python3", "make"])
    }

    @Test("A stdio MCP server configured through a shell is the agent's own; a tool's shell job still isn't")
    func shellWrappedMCP() {
        // Regression: a server configured as `sh -c 'node server.js'` (or a
        // wrapper script that waits for its server) is the agent's direct
        // child shell, like a tool call's — its idle server kept the
        // workspace up for the agent's whole run.
        let servers = [
            MCPServer(name: "inline", transport: .stdio, command: "/bin/sh",
                      arguments: ["-c", "node /home/ubuntu/server.js"]),
            MCPServer(name: "wrapper", transport: .stdio, command: "/bin/bash",
                      arguments: ["/home/ubuntu/start-server.sh"]),
            MCPServer(name: "raw", rawJSON: #"{"command":"bash","args":["-lc","python3 -m srv --stdio"]}"#),
            MCPServer(name: "off", transport: .stdio, command: "sh", arguments: ["-c", "make"], enabled: false),
            MCPServer(name: "web", transport: .http, url: "https://example.com/mcp"),
        ]
        let launchers = MemorySaver.mcpLaunchers(servers)
        #expect(launchers == ["sh -c node /home/ubuntu/server.js", "bash /home/ubuntu/start-server.sh",
                              "bash -lc python3 -m srv --stdio"])
        let lines = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "12\t1\tclaude\t0\tclaude",
            "13\t12\tsh\t0\tsh -c node /home/ubuntu/server.js",
            "14\t13\tnode\t0\tnode /home/ubuntu/server.js",
            "15\t12\tbash\t0\t/bin/bash /home/ubuntu/start-server.sh",
            "16\t15\tnode\t0\tnode /home/ubuntu/server.js",
            "17\t12\tbash\t0\tbash -lc python3 -m srv --stdio",
            "18\t17\tpython3\t0\tpython3 -m srv --stdio",
            // Next to them, the background build its tool started.
            "20\t12\tbash\t0\t/bin/bash -c -l make all",
            "21\t20\tmake\t0\tmake all",
        ].joined(separator: "\n")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines), mcpLaunchers: launchers) == ["make"])
        // Unknown to the profile, the inline ones are jobs as before.
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines)) == ["node", "python3", "make"])
        // The same command line run as a tool call (disabled server) is a job.
        let job = "1\t0\tsystemd\t0\t/sbin/init\n12\t1\tclaude\t0\tclaude\n13\t12\tsh\t0\tsh -c make\n14\t13\tmake\t0\tmake"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(job), mcpLaunchers: launchers) == ["make"])
        // A launcher's server that listens on a port still keeps it up.
        let listening = lines.replacingOccurrences(of: "14\t13\tnode\t0\t", with: "14\t13\tnode\t1\t")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(listening), mcpLaunchers: launchers) == ["node", "make"])
    }

    @Test("A shell option's value with spaces is one word: a shell at its prompt stays idle")
    func multiwordOptions() throws {
        // Regression: the probe flattened argv with spaces, so `fish -C 'set
        // -gx EDITOR vim'` read as `-C set`, flag `-gx`, script `EDITOR` — a
        // shell at its prompt counted as running a script, forever busy.
        func line(_ pid: Int, _ ppid: Int, _ comm: String, _ argv: [String]) -> String {
            "\(pid)\t\(ppid)\t\(comm)\t0\t\(argv.joined(separator: " "))\t\(argv.joined(separator: "\u{1F}"))"
        }
        let idle = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "10\t1\ttmux: server\t0\ttmux new-session -d -s bromure",
            line(11, 10, "fish", ["fish", "-C", "set -gx EDITOR vim"]),
            line(12, 10, "bash", ["bash", "--rcfile", "/tmp/my rc"]),
        ].joined(separator: "\n")
        let procs = MemorySaver.parse(idle)
        #expect(procs.first { $0.pid == 11 }?.words == ["fish", "-C", "set -gx EDITOR vim"])
        #expect(MemorySaver.busyPrograms(procs) == [])
        // A real script after the multiword option is still a script.
        let script = MemorySaver.parse(line(20, 1, "bash", ["bash", "--rcfile", "/tmp/my rc", "job.sh"]))
        #expect(script.first.map(MemorySaver.shellRun) == .script)
        let inline = MemorySaver.parse(line(21, 1, "fish", ["fish", "-C", "set x 1", "-c", "echo $x"]))
        #expect(inline.first.map(MemorySaver.shellRun) == .inline)
        // Without the argv field (an older line), the spaces still split.
        #expect(MemorySaver.parse("5\t1\tbash\t0\tbash -c true").first?.words == ["bash", "-c", "true"])
        // The probe that prints the field still compiles.
        let py = URL(fileURLWithPath: "/usr/bin/python3")
        if FileManager.default.isExecutableFile(atPath: py.path) {
            let cmd = MemorySaver.probeCommand
            let start = try #require(cmd.range(of: "-c '"))
            let body = String(cmd[start.upperBound...].dropLast(1).drop { $0 != "#" })
            let src = body.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(src.contains("argv = [") && src.contains("x1f"))   // the probe's code, not nothing
            let p = Process()
            p.executableURL = py
            p.arguments = ["-I", "-c", "import sys; compile(sys.stdin.read(), 'probe', 'exec')"]
            let pipe = Pipe()
            p.standardInput = pipe
            try p.run()
            pipe.fileHandleForWriting.write(Data(String(src.dropLast(src.hasSuffix("'") ? 1 : 0)).utf8))
            try pipe.fileHandleForWriting.close()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }
    }

    @Test("An MCP server configured behind a wrapper and a shell is the agent's; an unconfigured wrapped build isn't")
    func wrappedShellMCP() {
        // Regression: for `claude → timeout → sh → node` the walk looked
        // through `timeout` and compared only `sh -c …` against the config,
        // which starts with `timeout 1d` — the idle server kept the VM up.
        let launchers = MemorySaver.mcpLaunchers([
            MCPServer(name: "srv", transport: .stdio, command: "timeout",
                      arguments: ["1d", "sh", "-c", "node server.js; wait"]),
        ])
        func line(_ pid: Int, _ ppid: Int, _ comm: String, _ argv: [String]) -> String {
            "\(pid)\t\(ppid)\t\(comm)\t0\t\(argv.joined(separator: " "))\t\(argv.joined(separator: "\u{1F}"))"
        }
        let lines = [
            "1\t0\tsystemd\t0\t/sbin/init",
            line(12, 1, "claude", ["claude"]),
            line(13, 12, "timeout", ["timeout", "1d", "sh", "-c", "node server.js; wait"]),
            line(14, 13, "sh", ["sh", "-c", "node server.js; wait"]),
            line(15, 14, "node", ["node", "server.js"]),
            // Next to it, a build its tool ran through the same wrapper.
            line(20, 12, "timeout", ["timeout", "600", "bash", "-c", "make all"]),
            line(21, 20, "bash", ["bash", "-c", "make all"]),
            line(22, 21, "make", ["make", "all"]),
        ].joined(separator: "\n")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines), mcpLaunchers: launchers) == ["make"])
        // Not configured: both are jobs.
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines)) == ["node", "make"])
    }

    @Test("A shell running builtins keeps it up; one at a prompt, or whose child decides, doesn't")
    func shellBuiltins() {
        // Regression: every bash/sh/… was the VM's own by its name, so
        // `bash -c 'read -t 600 answer; …'` (no child, no CPU) was shut down.
        let lines = [
            "1\t0\tsystemd\t0\t/sbin/init",
            "10\t1\ttmux: server\t0\ttmux new-session -d -s bromure",
            "11\t10\tbash\t0\t-bash",
            "12\t11\tbash\t0\tbash -c read -t 600 answer; printf %s $answer",
        ].joined(separator: "\n")
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(lines)) == ["bash"])
        // A script of builtins too; at a prompt, a shell is idle.
        let script = "1\t0\tsystemd\t0\t/sbin/init\n20\t1\tsh\t0\tsh ./wait-for-it.sh\n21\t1\tzsh\t0\tzsh -i"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(script)) == ["sh"])
        // Under an agent, a shell its tool runs is a job too (see agentJobs).
        let agent = "1\t0\tsystemd\t0\t/sbin/init\n30\t1\tclaude\t0\tclaude\n31\t30\tbash\t0\t/bin/bash -c read -t 600"
        #expect(MemorySaver.busyPrograms(MemorySaver.parse(agent)) == ["bash"])

        func runs(_ args: String, _ comm: String = "bash") -> Bool {
            MemorySaver.shellRunsCommand(.init(pid: 5, ppid: 1, comm: comm, listening: false, args: args))
        }
        #expect(runs("bash -c true") && runs("bash -lc true") && runs("/bin/sh script.sh"))
        #expect(runs("fish --command true", "fish") && runs("bash -- script.sh"))
        #expect(!runs("-bash") && !runs("bash -l") && !runs("bash --login -i"))
        #expect(!runs("bash --rcfile /etc/x.rc") && !runs("zsh -o vi", "zsh") && !runs("fish -C x", "fish"))
        #expect(runs("fish --command=true", "fish") && runs("sh -C ./wait-for-it.sh", "sh"))
        #expect(runs("dash -e script.sh", "dash") && !runs("fish -p /tmp/prof", "fish"))
        #expect(!runs("python3 -c x", "python3"))
    }

    @Test("The host's own signals: a window, a starting session, a turn, a question, a container")
    func busyReasons() {
        #expect(MemorySaver.busyReason(.init()) == nil)
        #expect(MemorySaver.busyReason(.init(agentStatuses: [.done, .done])) == nil)
        #expect(MemorySaver.busyReason(.init(onScreen: true)) != nil)
        #expect(MemorySaver.busyReason(.init(remoteViewer: true)) != nil)
        #expect(MemorySaver.busyReason(.init(terminalAttached: true)) != nil)
        #expect(MemorySaver.busyReason(.init(sessionLaunching: true)) != nil)
        #expect(MemorySaver.busyReason(.init(switchboardHere: true)) != nil)
        #expect(MemorySaver.busyReason(.init(agentStatuses: [.done, .working])) != nil)
        #expect(MemorySaver.busyReason(.init(agentStatuses: [.needsInput])) != nil)
        #expect(MemorySaver.busyReason(.init(runningContainers: 1)) != nil)
    }

    @Test("Network traffic: the probe's counter, and its rate between probes")
    func network() {
        #expect(MemorySaver.netBytes("#net\t123456\n1\t0\tsystemd\t0\t/sbin/init") == 123456)
        #expect(MemorySaver.netBytes("1\t0\tsystemd\t0\t/sbin/init") == nil)
        // The counter line isn't a process.
        #expect(MemorySaver.parse("#net\t99\n1\t0\tsystemd\t0\t/sbin/init").count == 1)
        // An idle VM (measured: ~5.7 KB per 10 s on loopback) is quiet; a
        // download isn't.
        let idle = MemorySaver.netRate(from: 1_000_000, to: 1_005_744, seconds: 10)!
        #expect(idle < MemorySaver.busyNetBytesPerSecond)
        let download = MemorySaver.netRate(from: 1_000_000, to: 6_000_000, seconds: 10)!
        #expect(download >= MemorySaver.busyNetBytesPerSecond)
        // A rebooted guest's counter starts over: no rate.
        #expect(MemorySaver.netRate(from: 5_000, to: 100, seconds: 10) == nil)
    }

    @Test("Typing is stamped per workspace")
    func typing() {
        let t = TerminalAttaches()
        #expect(t.lastInput("A") == nil)
        t.typed("A")
        #expect(t.lastInput("A") != nil && t.lastInput("B") == nil)
    }

    @Test("An SSH or vm attach terminal counts while attached, per workspace")
    func sshAttach() {
        // Regression: after the fat-client viewing fix, a terminal attached
        // over SSH or `vm attach` with no typing let its workspace shut down
        // under the user.
        let t = TerminalAttaches()
        t.attached("A"); t.attached("A")
        #expect(t.count("A") == 2 && t.count("B") == 0)
        t.detached("A")
        #expect(t.count("A") == 1)
        t.detached("A"); t.detached("A")   // an extra detach doesn't go negative
        #expect(t.count("A") == 0)
        t.attached("A")
        #expect(t.count("A") == 1)
    }

    @Test("Guest numbers never trap: vitals are bounded, log lines clamp (CWE-681)")
    func guestNumbers() {
        #expect(GuestOutboxReports.vitalsNumber("1e30", in: GuestOutboxReports.percentRange) == 0)
        #expect(GuestOutboxReports.vitalsNumber("nan", in: GuestOutboxReports.percentRange) == 0)
        #expect(GuestOutboxReports.vitalsNumber("-inf", in: GuestOutboxReports.loadRange) == 0)
        #expect(GuestOutboxReports.vitalsNumber("42.5", in: GuestOutboxReports.percentRange) == 42.5)
        #expect(MemorySaver.whole(1e30) == "1000000000000000")
        #expect(MemorySaver.whole(.nan) == "?" && MemorySaver.whole(.infinity) == "?")
        #expect(MemorySaver.whole(37.9) == "37")
        // A guest counter jump over a short interval: a huge rate, still a line.
        let rate = MemorySaver.netRate(from: 0, to: UInt64.max, seconds: 0.001)!
        #expect(MemorySaver.whole(rate / 1024) == "1000000000000000")
    }

    @Test("A vm run --rm workspace is never shut down: its stop would delete it")
    func ephemeralNotWatched() throws {
        let root = testTemp.appendingPathComponent("ms-rm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(rootDir: root)
        let p = Profile(name: "rm", tool: .claude, authMode: .token)
        _ = try store.save(p)
        #expect(MemorySaver.watches(p, ephemeral: store.isEphemeral(p)))
        store.markEphemeral(p)
        #expect(!MemorySaver.watches(p, ephemeral: store.isEphemeral(p)))
        var off = p
        off.memorySaver = false
        #expect(!MemorySaver.watches(off, ephemeral: false))
    }

    @Test("A fat client keeps up only the workspaces it says it shows")
    func remoteViewers() {
        // Regression: activity in a client viewing A used to count for every
        // workspace with a terminal attached (one global "remote active").
        let a = UUID(), b = UUID()
        let v = RemoteViewers()
        let t0 = Date()
        v.keep(only: [a, b], now: t0)   // both running
        v.note(header: " \(a.uuidString.lowercased()) ", at: t0)   // as the server reads it
        #expect(v.watching(a, within: 15, now: t0.addingTimeInterval(5)))
        #expect(!v.watching(b, within: 15, now: t0.addingTimeInterval(5)))
        // No longer reported (the client moved on, or went away): released.
        #expect(!v.watching(a, within: 15, now: t0.addingTimeInterval(20)))
        // Several at once; junk ignored.
        v.note(header: "\(a.uuidString),not-a-uuid,\(b.uuidString)", at: t0)
        #expect(v.watching(a, within: 15, now: t0) && v.watching(b, within: 15, now: t0))
    }

    @Test("Polls naming made-up or gone workspaces leave nothing behind (CWE-401)")
    func remoteViewersBounded() {
        // Regression: every id a client sent was kept for good — fresh ones
        // on each poll grew the daemon without bound.
        let a = UUID(), gone = UUID()
        let v = RemoteViewers()
        let t0 = Date()
        v.keep(only: [a, gone], now: t0)
        for i in 0..<10_000 {
            v.note(header: "\(UUID().uuidString),\(UUID().uuidString)", at: t0.addingTimeInterval(Double(i) / 1000))
        }
        #expect(v.count == 0)
        v.note(header: "\(a.uuidString),\(gone.uuidString)", at: t0)
        #expect(v.count == 2)
        // Deleted or stopped: its entry goes at the next tick.
        v.keep(only: [a], now: t0.addingTimeInterval(1))
        #expect(v.count == 1 && !v.watching(gone, within: 15, now: t0.addingTimeInterval(1)))
        // Stale: gone once anything touches it, even with no tick.
        v.note(header: UUID().uuidString, at: t0.addingTimeInterval(30))
        #expect(v.count == 0)
        // Running again but never named on a poll since: still not watched.
        v.keep(only: [a, gone], now: t0.addingTimeInterval(31))
        #expect(!v.watching(gone, within: 15, now: t0.addingTimeInterval(31)))
    }

    @Test("Memory saver is on unless a workspace turns it off; only off is written")
    func setting() throws {
        let fresh = Profile(name: "w", tool: .claude, authMode: .token)
        #expect(fresh.memorySaver)
        let on = String(decoding: try JSONEncoder().encode(fresh), as: UTF8.self)
        #expect(!on.contains("memorySaver"))
        var off = fresh
        off.memorySaver = false
        let data = try JSONEncoder().encode(off)
        #expect(String(decoding: data, as: UTF8.self).contains("\"memorySaver\":false"))
        #expect(try JSONDecoder().decode(Profile.self, from: data).memorySaver == false)
        #expect(try JSONDecoder().decode(Profile.self, from: try JSONEncoder().encode(fresh)).memorySaver)
    }
}
