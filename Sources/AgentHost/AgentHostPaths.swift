import Foundation

/// Everything Bromure Sidecar keeps on disk, under
/// ~/Library/Application Support/BromureSidecar/.
enum AgentHostPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("BromureSidecar", isDirectory: true)
    }()
    /// The control API (owner-only); fat clients reach it over SSH.
    static var controlSocket: URL { support.appendingPathComponent("control.sock") }
    /// Held (flock) by the one Sidecar serving this Mac, for its whole life.
    static var instanceLock: URL { support.appendingPathComponent("instance.lock") }
    static var sessionsFile: URL { support.appendingPathComponent("sessions.json") }
    static var hostIDFile: URL { support.appendingPathComponent("host-id") }
    static var tmuxConf: URL { support.appendingPathComponent("tmux.conf") }
    static var claudeSettings: URL { support.appendingPathComponent("claude-settings.json") }
    static var claudeMCPConfig: URL { support.appendingPathComponent("claude-mcp.json") }
    /// Put first on the PATH of every command a client runs here: a `tmux`
    /// that talks to our server and a `ps` that knows GNU's `etimes`.
    static var binDir: URL { support.appendingPathComponent("bin", isDirectory: true) }
    /// Files dropped on a client's composer land here (the client names
    /// /home/ubuntu/.bromure/drops; `HostExec` maps that home to this one).
    static var dropsDir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".bromure/drops", isDirectory: true)
    }
    /// The account's own home (from the user database): where the login
    /// shell finds ~/.zprofile and ~/.zshrc, and installers put binaries
    /// (~/.local/bin). Not NSHomeDirectory(), which a relocated app home
    /// (CFFIXED_USER_HOME) moves away from the user's shell setup.
    static let userHome: String = {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let s = String(cString: dir)
            if !s.isEmpty { return s }
        }
        return NSHomeDirectory()
    }()
    static var logFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/BromureSidecar/bromure-sidecar.log")
    }

    /// The executable itself (where the app bundle is).
    static var executable: String {
        Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments[0]
    }

    /// What agents call back into (their hooks, the delegation MCP, the
    /// `find` shim, `bromure-claude`): a link in bin/, repointed at every
    /// launch — an agent outlives the app, and a renamed or moved app must
    /// not leave its hooks calling a path that's gone.
    static var stableExecutable: String { binDir.appendingPathComponent("bromure-sidecar").path }

    /// Point `stableExecutable` at this binary.
    static func linkStableExecutable() {
        let link = stableExecutable
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == executable { return }
        try? FileManager.default.removeItem(atPath: link)
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: executable)
        // A `bromure-claude` installed before (the menu's Install command)
        // named the binary itself: point it at the stable link instead.
        let launcher = NSHomeDirectory() + "/.local/bin/bromure-claude"
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: launcher), dest != link {
            try? FileManager.default.removeItem(atPath: launcher)
            try? FileManager.default.createSymbolicLink(atPath: launcher, withDestinationPath: link)
        }
    }

    /// Bromure Native → Bromure Sidecar: its folder (enrollment, keys,
    /// sessions) and preferences move over once. The old folder is left as a
    /// symlink — agents started before the rename name files in it.
    static func migrateFromNative() {
        let fm = FileManager.default
        let old = support.deletingLastPathComponent().appendingPathComponent("BromureNative")
        if !fm.fileExists(atPath: support.path),
           (try? old.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
           fm.fileExists(atPath: old.path),
           (try? fm.moveItem(at: old, to: support)) != nil {
            try? fm.createSymbolicLink(at: old, withDestinationURL: support)
        }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedFromNative"),
              let legacy = UserDefaults(suiteName: "io.bromure.native") else { return }
        for key in ["sshPort", "attach.target", "machineName", "p2p.published",
                    "migratedFromAgentHost", "debugExec"] {
            if defaults.object(forKey: key) == nil, let v = legacy.object(forKey: key) { defaults.set(v, forKey: key) }
        }
        defaults.set(true, forKey: "migratedFromNative")
    }

    /// Bromure Agent Host → Bromure Native (pre-release builds): its folder
    /// and preferences move over once. The old folder is left as a symlink —
    /// agents started before the move still name files in it.
    static func migrateFromAgentHost() {
        let fm = FileManager.default
        let old = support.deletingLastPathComponent().appendingPathComponent("BromureAgentHost")
        if !fm.fileExists(atPath: support.path),
           (try? old.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
           fm.fileExists(atPath: old.path),
           (try? fm.moveItem(at: old, to: support)) != nil {
            try? fm.createSymbolicLink(at: old, withDestinationURL: support)
        }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedFromAgentHost"),
              let legacy = UserDefaults(suiteName: "io.bromure.agent-host") else { return }
        for key in ["sshPort", "attach.target", "machineName", "p2p.published"] {
            if defaults.object(forKey: key) == nil, let v = legacy.object(forKey: key) { defaults.set(v, forKey: key) }
        }
        defaults.set(true, forKey: "migratedFromAgentHost")
    }

    static func ensure() {
        let fm = FileManager.default
        try? fm.createDirectory(at: support, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
}

/// Stderr + a log file (a menu-bar app's stderr goes nowhere).
enum AgentHostLog {
    private static let queue = DispatchQueue(label: "agent-host.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func log(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
        queue.async {
            let url = AgentHostPaths.logFile
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
                try? h.close()
            }
        }
    }
}

/// One Sidecar per Mac: the embedded one (Bromure AC's This Mac) and the
/// standalone app share the tmux server, the sessions file and the sockets.
/// See SocketOwnership for the race this closes.
enum SidecarInstance {
    nonisolated(unsafe) private static var lockFD: Int32 = -1

    /// Become this Mac's Sidecar, before anything is started or bound; false
    /// when another one already is. Held until this process ends.
    static func claim() -> Bool {
        if lockFD >= 0 { return true }
        guard let fd = SocketOwnership.claim(lockPath: AgentHostPaths.instanceLock.path) else { return false }
        // A Sidecar from before the lock shows only as a live socket.
        if SocketOwnership.isLive(AgentHostPaths.controlSocket.path) {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }
}
