import Foundation

/// The half of `HermesSetup` that reads and changes Hermes's files.
extension HermesSetup {
    static let events = Profile.hermesHookEvents

    /// What was applied, and to which config.yaml.
    static func recordFile(_ home: String) -> String { home + "/.bromure-sidecar.json" }

    // MARK: Hermes's home

    /// As Hermes finds it: HERMES_HOME, else the profile the user switched to.
    static func home(_ env: [String: String]) -> String {
        if let h = env["HERMES_HOME"], h.hasPrefix("/") { return h }
        let root = (env["HOME"] ?? NSHomeDirectory()) + "/.hermes"
        let active = (try? String(contentsOfFile: root + "/active_profile", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return active.isEmpty || active == "default" || !TranscriptFile.isSessionID(active) ? root : root + "/profiles/" + active
    }

    /// The Python Hermes runs on: the gateway's (the hook's parent), else the
    /// one its installer put in its home.
    static func python(_ home: String) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(getppid(), &buf, UInt32(buf.count)) > 0 {
            let p = String(cString: buf)
            if (p as NSString).lastPathComponent.lowercased().hasPrefix("python") { return p }
        }
        let root = home.components(separatedBy: "/profiles/")[0] + "/tools"
        return ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
            .filter { $0.hasPrefix("python-") }.sorted().map { root + "/" + $0 + "/bin/python3" }
            .last { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: Which tab a chat is in

    static func pane(session: String, home: String) -> Tab? {
        let r = Tmux.run(["list-panes", "-a", "-F", "#{pane_tty} #{pane_id} #{pid}"], timeout: 5)
        return r.status == 0 ? tab(session: session, home: home, panes: r.out) : nil
    }

    // MARK: Applying

    static func ourServers(_ home: String) -> [String] { record(home)["servers"] as? [String] ?? [] }

    private static func record(_ home: String) -> [String: Any] {
        FileManager.default.contents(atPath: recordFile(home)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
    }

    /// The config.yaml, as far as telling whether it changed.
    private static func mark(_ home: String) -> String {
        guard let a = try? FileManager.default.attributesOfItem(atPath: home + "/config.yaml") else { return "none" }
        return "\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)-\((a[.size] as? NSNumber)?.intValue ?? 0)"
    }

    private static func hermes(_ args: [String]) -> HostProcess.Result {
        HostProcess.run(executable: "/usr/bin/env", args: ["hermes", "config"] + args,
                        env: ProcessInfo.processInfo.environment, timeout: 60)
    }

    /// All we'd write into empty settings: a newer Sidecar may want more.
    private static func wants(_ exe: String) -> String {
        plan(servers: [:], hooks: [:], exe: exe).changes.map {
            switch $0 {
            case .set(let k, let v): return "\(k)=\(v)"
            case .unset(let k): return k
            }
        }.joined(separator: "\n")
    }

    /// Before a Hermes session starts: a look at one file, unless Hermes's
    /// settings changed since. Best effort: Hermes starts either way.
    static func apply(exe: String) {
        let home = home(ProcessInfo.processInfo.environment)
        let r = record(home)
        if r["exe"] as? String == exe, r["wants"] as? String == wants(exe), r["config"] as? String == mark(home) { return }
        if r.isEmpty { FileHandle.standardError.write(Data("Adding Bromure's tools to Hermes (once)…\n".utf8)) }
        change(home, exe: exe)
    }

    /// `bromure-sidecar hermes-cleanup`: Hermes as it was, without the copies
    /// of its conversations kept for the chat view.
    static func cleanup() -> Int32 {
        let home = home(ProcessInfo.processInfo.environment)
        guard change(home, exe: nil) else {
            FileHandle.standardError.write(Data("Couldn't change Hermes's settings. Is `hermes` on your PATH?\n".utf8))
            return 1
        }
        try? FileManager.default.removeItem(atPath: recordFile(home))
        try? FileManager.default.removeItem(at: TranscriptFile.hermesRoot(NSHomeDirectory()))
        print("Bromure's hooks and tools are out of Hermes's settings.")
        return 0
    }

    @discardableResult
    private static func change(_ home: String, exe: String?) -> Bool {
        // nil: Hermes didn't answer, or not with what it should: hands off.
        func get(_ key: String) -> [String: Any]? {
            let r = hermes(["get", key, "--json", "--raw"])
            if r.status != 0 { return (r.stdout + r.stderr).lowercased().contains("not set") ? [:] : nil }
            let v = try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8), options: .fragmentsAllowed)
            return v is NSNull ? [:] : v as? [String: Any]
        }
        guard let have = get("mcp_servers"), let hooks = get("hooks") else { return false }
        let (changes, ours) = plan(servers: have, hooks: hooks, exe: exe,
                                   test: ProcessInfo.processInfo.environment.filter { HostEnvironment.testKeys.contains($0.key) })
        for c in changes {
            let r: HostProcess.Result
            switch c {
            case .set(let k, let v): r = hermes(["set", k, v])
            case .unset(let k): r = hermes(["unset", k])
            }
            guard r.status == 0 else { return false }
        }
        let file = home + "/shell-hooks-allowlist.json"
        let raw = FileManager.default.contents(atPath: file)
        let list = raw.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard raw == nil || list != nil else { return false }   // unreadable: not ours to replace
        if let new = approvals(list ?? [:], exe: exe),
           let d = try? JSONSerialization.data(withJSONObject: new, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            guard (try? d.write(to: URL(fileURLWithPath: file), options: .atomic)) != nil else { return false }
            chmod(file, 0o600)
        }
        if let exe {
            let r: [String: Any] = ["exe": exe, "servers": ours, "wants": wants(exe), "config": mark(home)]
            try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys, .withoutEscapingSlashes])
                .write(to: URL(fileURLWithPath: recordFile(home)), options: .atomic)
        }
        return true
    }
}
