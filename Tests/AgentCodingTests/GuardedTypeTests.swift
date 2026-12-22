import Foundation
import Testing
@testable import bromure_ac

// `guardedTypeCommand` against a real tmux: a private server (its own socket
// dir), a "bromure" session whose window 0 shows a picker and window 1 a bare
// prompt. Skipped when tmux isn't installed.

@Suite("Guarded typing into agent tabs")
struct GuardedTypeTests {

    private static func tmuxPath() -> String? {
        let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux",
                          NSHomeDirectory() + "/Library/Application Support/BromureSidecar/bin/tmux",
                          NSHomeDirectory() + "/Library/Application Support/BromureNative/bin/tmux"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    private static func status(_ command: String, env: [String: String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var e = ProcessInfo.processInfo.environment
        e.removeValue(forKey: "TMUX")
        for (k, v) in env { e[k] = v }
        p.environment = e
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    private static func sh(_ command: String, env: [String: String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var e = ProcessInfo.processInfo.environment
        e.removeValue(forKey: "TMUX")
        for (k, v) in env { e[k] = v }
        p.environment = e
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        try? p.run()
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test("holds while a picker is open; types and presses Enter at a bare prompt")
    func holdsOnMenus() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gt-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        // Both windows run an "agent" (a process named claude): the typing
        // guard types only into an agent's foreground.
        let picker = "printf 'Try auto mode?\\n\\n❯ 1. Yes, set it up\\n  2. Not now\\n\\nEnter to confirm · Esc to cancel\\n'; exec -a claude cat"
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"bash -c \\\"\(picker)\\\"\" "
                + "&& tmux new-window -t bromure:1 \"bash -c 'exec -a claude cat'\"", env: env)
        Thread.sleep(forTimeInterval: 0.5)

        let text = "[Delegation notice] @peer asks: 1. hello"
        let held = Self.sh(CodingTaskEngine.guardedTypeCommand(tabIndex: 0, text: text), env: env)
        #expect(held.contains(CodingTaskEngine.typeHeldMarker))
        #expect(!Self.sh("tmux capture-pane -p -t bromure:0", env: env).contains("Delegation notice"))

        let typed = Self.sh(CodingTaskEngine.guardedTypeCommand(tabIndex: 1, text: text), env: env)
        #expect(!typed.contains(CodingTaskEngine.typeHeldMarker))
        Thread.sleep(forTimeInterval: 0.3)
        // cat echoes the line once as typed and once more after Enter.
        let pane = Self.sh("tmux capture-pane -p -t bromure:1", env: env)
        #expect(pane.components(separatedBy: "Delegation notice").count - 1 == 2)
    }

    @Test("picker keys and chat keys go only to the window they're for")
    func keysFollowIdentity() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }
        // Two "agents" with a picker footer on screen, tagged like two sessions.
        let picker = "printf 'Pick one\\n❯ 1. Yes\\n  2. No\\nEnter to select\\n'; exec -a claude cat"
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"bash -c \\\"\(picker)\\\"\" "
                + "&& tmux new-window -t bromure:1 \"bash -c \\\"\(picker)\\\"\" "
                + "&& tmux set-option -w -t bromure:0 @display K1 "
                + "&& tmux set-option -w -t bromure:1 @display K2", env: env)
        Thread.sleep(forTimeInterval: 0.5)
        let id1 = Self.sh("tmux display-message -p -t bromure:1 '#{window_id}'", env: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Meant for K1 (window 0) by name, but aimed at index 1 (K2 took it): refused.
        let wrong = PaneTarget.chat(window: 1, windowID: nil, display: "K1", worktree: nil)
        let out = Self.sh(PaneTypeGuard.answerKeysCommand(target: wrong, keys: ["2"]), env: env)
        #expect(out.contains(PaneTypeGuard.refusedMarker + " identity"))
        let keysOut = Self.sh(PaneTypeGuard.keysCommand(target: wrong, keys: ["x"]), env: env)
        #expect(keysOut.contains(PaneTypeGuard.refusedMarker))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(Self.sh("tmux capture-pane -p -t bromure:1", env: env).components(separatedBy: "\n")
            .filter { ["2", "x"].contains($0.trimmingCharacters(in: .whitespaces)) }.isEmpty)

        // K2's own id and name: the digit goes in.
        let right = PaneTarget.chat(window: 1, windowID: id1, display: "K2", worktree: nil)
        // With no picker on screen, an answer whose only key is a digit
        // (a single-select's) sends nothing and fails -- not "answered".
        Self.sh("tmux new-window -t bromure:2 \"bash -c 'printf no-picker; exec -a claude cat'\" "
                + "&& tmux set-option -w -t bromure:2 @display K3", env: env)
        Thread.sleep(forTimeInterval: 0.5)
        let id2 = Self.sh("tmux display-message -p -t bromure:2 '#{window_id}'", env: env)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = PaneTarget.chat(window: 2, windowID: id2, display: "K3", worktree: nil)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: bare, keys: ["2"]), env: env) != 0)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: right, keys: ["2"]), env: env) == 0)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(Self.sh("tmux capture-pane -p -t bromure:1", env: env).components(separatedBy: "\n")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "2" })
    }

    /// Finding: "Inbox reports a submitted answer when the final Enter
    /// fails". A round's digits went in, its Submit Enter didn't; the
    /// trailing digit check's 0 hid the failure, and the session was marked
    /// read. A key tmux refuses fails the answer.
    @Test("a digit that went in and an Enter tmux refused: the answer fails")
    func refusedEnterFails() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ge-\(UUID().uuidString.prefix(8))")
        let shim = dir.appendingPathComponent("shim")
        try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }
        // The same tmux, but its send-keys of Enter fails.
        let wrapper = shim.appendingPathComponent("tmux")
        try "#!/bin/sh\ncase \"$1 $*\" in \"send-keys \"*\" Enter\") exit 1;; esac\nexec '\(tmux)' \"$@\"\n"
            .write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let picker = "printf 'Pick one\\n❯ 1. Yes\\n  2. No\\nEnter to select\\n'; exec -a claude cat"
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"bash -c \\\"\(picker)\\\"\"", env: env)
        Thread.sleep(forTimeInterval: 0.5)

        let keys = ["2", "1", "Enter"]
        var failing = env
        failing["PATH"] = "\(shim.path):\(env["PATH"]!)"
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: failing) != 0)
        // The digits did go in: it's the Enter that failed the answer.
        #expect(Self.sh("tmux capture-pane -p -t bromure:0", env: env).contains("21"))
        // And with a tmux that takes them all: answered.
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) == 0)
    }

    /// Finding: "Digit-only answers leave older Claude pickers waiting for
    /// confirmation". A lone single-select's answer is its digit and a
    /// confirm key: Claude Code 2.1 takes the digit and closes (no Enter
    /// follows: it'd go to the chat), an older picker only moves to it (the
    /// Enter answers it), and one still showing after the Enter fails.
    @Test("a lone single-select: 2.1 gets the digit alone; an older picker its Enter; one still waiting fails")
    func digitThenConfirm() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        let picker = { (row: Int) in
            "printf 'Which one?\\n\\n\(row == 1 ? "❯" : " ") 1. Alpha option\\n\(row == 2 ? "❯" : " ") 2. Beta option\\n\\n"
                + "Enter to select · Esc to cancel\\n'"
        }
        let scripts = [
            // 2.1: the digit answers; anything more is read as the chat's.
            "new": "\(picker(1)); IFS= read -rsn1 d; clear; printf 'answered %s\\n' \"$d\"; "
                + "if IFS= read -rs -t 4 x; then echo GOT-EXTRA; fi; exec -a claude cat",
            // Before 2.1: the digit moves the highlight; Enter answers.
            "old": "\(picker(1)); IFS= read -rsn1 d; clear; \(picker(2)); IFS= read -rs x; clear; "
                + "printf 'answered %s\\n' \"$d\"; exec -a claude cat",
            // A picker that the Enter doesn't close.
            "stuck": "\(picker(1)); IFS= read -rsn1 d; clear; \(picker(2)); IFS= read -rs x; exec -a claude cat",
        ]
        for (i, name) in ["new", "old", "stuck"].enumerated() {
            let file = dir.appendingPathComponent("\(name).sh")
            try scripts[name]!.write(to: file, atomically: true, encoding: .utf8)
            let make = i == 0 ? "tmux new-session -d -s bromure -x 100 -y 20" : "tmux new-window -t bromure:\(i)"
            Self.sh("\(make) \"exec -a claude bash \(file.path)\"", env: env)
        }
        Thread.sleep(forTimeInterval: 0.6)

        let q = TranscriptQuestion(question: "Which one?", header: "", multiSelect: false,
                                   options: [.init(label: "Alpha option", description: ""), .init(label: "Beta option", description: "")])
        let keys = TranscriptQuestion.answerKeys([q], picks: [[1]])
        #expect(keys == ["2", SwitchboardKeys.confirm(label: "Beta option")!])
        #expect(keys.allSatisfy(SwitchboardKeys.answerKeyAllowed))

        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) == 0)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(1), keys: keys), env: env) == 0)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(2), keys: keys), env: env) != 0)
        Thread.sleep(forTimeInterval: 0.4)
        let new = Self.sh("tmux capture-pane -p -t bromure:0", env: env)
        #expect(new.contains("answered 2") && !new.contains("GOT-EXTRA"), "\(new)")
        #expect(Self.sh("tmux capture-pane -p -t bromure:1", env: env).contains("answered 2"))
    }

    /// Finding: "A late picker can submit the default option after the
    /// selected digit was skipped". The digit found no picker on screen; one
    /// that showed up during the beat had its default row highlighted, and
    /// the confirm's Enter answered it: option 2 picked, option 1 sent.
    @Test("a picker that shows up after its digit was skipped gets no Enter: the answer fails, nothing chosen")
    func latePicker() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gl-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        // Nothing on screen at the digit's capture (about 1 s in); the
        // picker, on its default row, before the confirm's (a beat after the
        // digit's, so 2 s or later however slow the captures).
        let script = "sleep 1.85; printf 'Which one?\\n\\n❯ 1. Alpha option\\n  2. Beta option\\n\\n"
            + "Enter to select · Esc to cancel\\n'; IFS= read -rs x; clear; printf 'answered default\\n'; exec -a claude cat"
        let file = dir.appendingPathComponent("late.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"exec -a claude bash \(file.path)\"", env: env)
        Thread.sleep(forTimeInterval: 1.0)

        let keys = ["2", SwitchboardKeys.confirm(label: "Beta option")!]
        #expect(!Self.sh("tmux capture-pane -p -t bromure:0", env: env).contains("Beta"))
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) != 0)
        // The picker did come up, and is still waiting: nothing was chosen.
        Thread.sleep(forTimeInterval: 1.5)
        let screen = Self.sh("tmux capture-pane -p -t bromure:0", env: env)
        #expect(screen.contains("Beta option") && !screen.contains("answered"), "\(screen)")
        // The same with a named key after the digit (a round's Submit).
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: ["2", "Enter"])
                    .replacingOccurrences(of: "if \(PaneTypeGuard.pickerVisibleInTarget)", with: "if false"), env: env) != 0)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!Self.sh("tmux capture-pane -p -t bromure:0", env: env).contains("answered"))
    }

    /// Finding: "Wrapped option labels make a pending picker answer look
    /// delivered". An older picker that wraps the picked option's label
    /// across rows still gets its Enter; one still up that doesn't show the
    /// option gets no blind Enter and fails the answer.
    @Test("a lone single-select: a wrapped label still gets its Enter; an unseen one fails")
    func confirmWrappedOrUnseen() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gw-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        let footer = "\\nEnter to select · Esc to cancel\\n'"
        let first = "printf 'Which one?\\n\\n❯ 1. Alpha\\n  2. Beta option with a\\n     long label\\n\(footer)"
        let scripts = [
            // Before 2.1, the picked label wrapped: the digit moves the highlight; Enter answers.
            "wrapped": "\(first); IFS= read -rsn1 d; clear; "
                + "printf 'Which one?\\n\\n  1. Alpha\\n❯ 2. Beta option with a\\n     long label\\n\(footer); "
                + "IFS= read -rs x; clear; printf 'answered %s\\n' \"$d\"; exec -a claude cat",
            // A picker still up after the digit that doesn't show the option.
            "unseen": "\(first); IFS= read -rsn1 d; clear; "
                + "printf 'Something else?\\n\\n❯ 1. Gamma\\n  2. Delta\\n\(footer); "
                + "IFS= read -rs x; echo GOT-ENTER; exec -a claude cat",
        ]
        for (i, name) in ["wrapped", "unseen"].enumerated() {
            let file = dir.appendingPathComponent("\(name).sh")
            try scripts[name]!.write(to: file, atomically: true, encoding: .utf8)
            let make = i == 0 ? "tmux new-session -d -s bromure -x 100 -y 20" : "tmux new-window -t bromure:\(i)"
            Self.sh("\(make) \"exec -a claude bash \(file.path)\"", env: env)
        }
        Thread.sleep(forTimeInterval: 0.6)

        let keys = ["2", SwitchboardKeys.confirm(label: "Beta option with a long label")!]
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) == 0)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(1), keys: keys), env: env) != 0)
        Thread.sleep(forTimeInterval: 0.4)
        let wrapped = Self.sh("tmux capture-pane -p -t bromure:0", env: env)
        #expect(wrapped.contains("answered 2"), "\(wrapped)")
        let unseen = Self.sh("tmux capture-pane -p -t bromure:1", env: env)
        #expect(!unseen.contains("GOT-ENTER"), "\(unseen)")
    }

    /// Finding: "Whitespace removal can confirm the default on an unrelated
    /// picker". The digit answered the picker at once; another one came up
    /// within the beat, titled "Choose an option" ("anoption" holds "no").
    /// Only the highlighted option counts: no Enter, and the answer fails.
    @Test("a picker that replaced ours within the beat gets no Enter, whatever its title holds")
    func confirmReplacementPicker() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        let script = "printf 'Proceed?\\n\\n❯ 1. yes\\n  2. no\\n\\nEnter to select · Esc to cancel\\n'; "
            + "IFS= read -rsn1 d; clear; printf 'Choose an option\\n\\n❯ 1. Alpha\\n  2. Beta\\n\\nEnter to select · Esc to cancel\\n'; "
            + "IFS= read -rs x; echo GOT-ENTER; exec -a claude cat"
        let file = dir.appendingPathComponent("replaced.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"exec -a claude bash \(file.path)\"", env: env)
        Thread.sleep(forTimeInterval: 0.6)

        let keys = ["2", SwitchboardKeys.confirm(label: "no")!]
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) != 0)
        Thread.sleep(forTimeInterval: 0.4)
        let screen = Self.sh("tmux capture-pane -p -t bromure:0", env: env)
        #expect(screen.contains("Choose an option") && !screen.contains("GOT-ENTER"), "\(screen)")
    }

    /// Finding: "Wrapped version numbers prevent picker confirmation in both
    /// clients". A label wrapping before "3.12" is still that option's label;
    /// a row indented like an option is the next option, not the label.
    @Test("a label wrapping before a version number is confirmed; the next option is not its label")
    func confirmWrappedVersionNumber() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }

        let footer = "\\nEnter to select · Esc to cancel\\n'"
        func picker(_ rows: String) -> String {
            "printf 'Which one?\\n\\n❯ 1. Alpha\\n\(rows)\(footer); IFS= read -rsn1 d; clear; "
                + "printf 'Which one?\\n\\n  1. Alpha\\n\(rows.replacingOccurrences(of: "  2.", with: "❯ 2."))\(footer); "
                + "IFS= read -rs x; clear; printf 'answered %s\\n' \"$d\"; exec -a claude cat"
        }
        let scripts = [picker("  2. Use Python\\n     3.12 for tests\\n  3. No\\n"),
                       picker("  2. Use Python\\n  3. 12 for tests\\n")]
        for (i, body) in scripts.enumerated() {
            let file = dir.appendingPathComponent("\(i).sh")
            try body.write(to: file, atomically: true, encoding: .utf8)
            let make = i == 0 ? "tmux new-session -d -s bromure -x 100 -y 20" : "tmux new-window -t bromure:\(i)"
            Self.sh("\(make) \"exec -a claude bash \(file.path)\"", env: env)
        }
        Thread.sleep(forTimeInterval: 0.6)

        let keys = ["2", SwitchboardKeys.confirm(label: "Use Python 3.12 for tests")!]
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(0), keys: keys), env: env) == 0)
        #expect(Self.status(PaneTypeGuard.answerKeysCommand(target: .index(1), keys: keys), env: env) != 0)
        Thread.sleep(forTimeInterval: 0.4)
        let wrapped = Self.sh("tmux capture-pane -p -t bromure:0", env: env)
        #expect(wrapped.contains("answered 2"), "\(wrapped)")
        let next = Self.sh("tmux capture-pane -p -t bromure:1", env: env)
        #expect(!next.contains("answered"), "\(next)")
    }

    // MARK: J1 — the composer never types into an approval picker

    static let kimiApproval = """
      ▶ Run this command?
      cwd: /home/ubuntu/qa
      $ sleep 90
      ▶ 1. Approve once
        2. Approve for this session
        3. Reject
        4. Reject with feedback
      ↑/↓ select · 1/2/3/4 choose · ↵ confirm
    """
    static let claudePermission = """
     Bash command
       sleep 90
       Run sleep
     Do you want to proceed?
     ❯ 1. Yes
       2. Yes, and don't ask again for sleep commands in /home/ubuntu/qa
       3. No, and tell Claude what to do differently (esc)
    """

    @Test("Host-side menu check: Kimi's and Claude's approval dialogs are open menus; a reply isn't")
    func hostMenuCheck() {
        #expect(AgentPhrases.menuOpen(Self.kimiApproval))
        #expect(AgentPhrases.menuOpen(Self.claudePermission))
        #expect(!AgentPhrases.menuOpen("● Done. Steps:\n  1. Install\n  2. Run\n\n❯ \n"))
    }

    /// Screens with a live input box or a dialog, and whether a menu is up.
    static let menuScreens: [(String, String, Bool)] = {
        let rule = String(repeating: "─", count: 50)
        let box = "\n\n\(rule)\n❯\u{00a0}\n\(rule)\n  ? for shortcuts\n"
        let named = "\n\(rule) my-session ──\n❯\u{00a0}\n\(rule)\n"
        return [
            ("claude", "❯ 1. fix the parser\n● Done." + box, false),
            ("claude", "● Press Esc to cancel, or ↑/↓ to move." + box, false),
            ("claude", "❯ 1. fix the parser\n● Done." + named, false),
            ("claude", claudePermission, true),
            ("claude", "❯ hello\n\(rule)\n" + claudePermission, true),
            ("claude", " ❯ No, exit\n   Yes, I trust this folder\n Enter to confirm · Esc to cancel", true),
            ("codex", "• It says Enter to confirm.\n\n› Ask Codex to do anything\n\n  gpt-5 · 90% left", false),
            ("codex", "› run it\n\n  Would you like to run it?\n› 1. Yes\n  2. No\n  Press enter to confirm or esc to cancel", true),
            ("claude", "● Done.\n\(rule)\n❯ 1. fix the parser\n\(rule)\n  ? for shortcuts", false),
            ("claude", "\(rule)\n❯ 1. Yes\n  2. No\n\(rule)", true),
            // Drawn at the top of a tall window, blank below.
            ("claude", claudePermission + String(repeating: "\n", count: 70), true),
            ("claude", "● Done." + box + String(repeating: "\n", count: 70), false),
            ("kimi", kimiApproval, true),
            // Its dialogs may sit above a box that stays: held, to be safe.
            ("grok", "● Esc to cancel" + box, true),
        ]
    }()

    @Test("What the conversation says above a live input box is no menu; the guest's check agrees with the host's")
    func conversationIsNoMenu() {
        for (agent, screen, open) in Self.menuScreens {
            #expect(AgentPhrases.menuOpen(screen, agent: agent) == open, "host \(agent): \(screen)")
            // The guest's own pipeline, tmux standing in for the capture.
            let b64 = Data(screen.utf8).base64EncodedString()
            let cmd = "tmux() { echo \(b64) | base64 -d; }; _bt=@1; _ba=\(agent); \(PaneTypeGuard.menuFunction)_bm && echo OPEN || echo CLEAR"
            let out = Self.sh(cmd, env: ["LC_ALL": "en_US.UTF-8"])
            #expect(out.contains("OPEN") == open, "guest \(agent): \(screen) → \(out)")
        }
    }

    @Test("Every agent-bound type command (the composer's too) holds on a menu, in the same guest command")
    func composerCommandIsMenuGuarded() {
        let t = PaneTarget.chat(window: 2, windowID: "@4", display: "QH1", worktree: nil)
        let cmd = CodingTaskEngine.typeCommand(target: t, text: "QH1-Q2: hi")
        #expect(cmd.contains("_bm()"))
        #expect(cmd.contains(PaneTypeGuard.heldMarker))
        // Checked before the text and again before the Enter.
        #expect(cmd.components(separatedBy: "if _bm; then").count - 1 == 2)
        // A relaunch command line (a shell in front) isn't.
        #expect(!CodingTaskEngine.shellLineCommand(target: .index(2), line: "kimi").contains("_bm()"))
    }

    @Test("Live tmux: a composer send into Kimi's picker or Claude's permission dialog types nothing")
    func composerRefusesPickers() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }
        // Each window: the dialog's text on screen, then an "agent" (cat
        // under the agent's name) that would echo anything typed.
        func file(_ name: String, _ text: String) -> String {
            let url = dir.appendingPathComponent(name)
            try? text.write(to: url, atomically: true, encoding: .utf8)
            return url.path
        }
        let kimi = file("kimi.txt", Self.kimiApproval)
        let claude = file("claude.txt", Self.claudePermission)
        Self.sh("tmux new-session -d -s bromure -x 120 -y 30 \"bash -c 'cat \(kimi); exec -a kimi cat'\" "
                + "&& tmux new-window -t bromure:1 \"bash -c 'cat \(claude); exec -a claude cat'\"", env: env)
        Thread.sleep(forTimeInterval: 0.6)
        func pane(_ i: Int) -> String { Self.sh("tmux capture-pane -p -t bromure:\(i)", env: env) }

        for (w, text) in [(0, "QH1-Q2: after counting, reply QUEUED-ONE-OK"), (1, "1")] {
            let out = Self.sh(CodingTaskEngine.typeCommand(target: .index(w), text: text), env: env)
            #expect(PaneTypeGuard.held(in: out))
            #expect(PaneTypeGuard.refusal(in: out) == nil)
        }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!pane(0).contains("QH1-Q2"))
        // Nothing reached Claude's dialog: not even the lone digit.
        #expect(!pane(1).components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "1" })

        // The dialog closes (the screen clears): the same send goes in.
        Self.sh("tmux send-keys -t bromure:0 C-l && tmux clear-history -t bromure:0", env: env)
        Self.sh("tmux kill-window -t bromure:0 && tmux new-window -t bromure:0 \"bash -c 'exec -a kimi cat'\"", env: env)
        Thread.sleep(forTimeInterval: 0.5)
        let ok = Self.sh(CodingTaskEngine.typeCommand(target: .index(0), text: "QH1-Q2: hi"), env: env)
        #expect(!PaneTypeGuard.held(in: ok))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(pane(0).contains("QH1-Q2: hi"))
    }

    /// A stand-in for Hermes's input: bracketed paste on, and the first
    /// paste's end mark lost (as Hermes sees it when the mark goes missing):
    /// everything after stays pasted, Enter included, until an end mark
    /// comes. Its box and each submitted line are on screen.
    private static let stuckPasteAgent = #"""
    import os, sys, tty
    tty.setraw(0)
    out = sys.stdout
    out.write("\x1b[?2004h> "); out.flush()
    acc, box, paste, lost = "", "", None, False
    def show(): out.write("\r\x1b[K> " + box); out.flush()
    while True:
        acc += os.read(0, 4096).decode("utf-8", "replace")
        while acc:
            if paste is not None:
                i = acc.find("\x1b[201~")
                if i < 0:
                    paste += acc; acc = ""
                elif not lost:
                    lost = True; paste += acc[:i]; acc = acc[i + 6:]
                else:
                    box += paste + acc[:i]; acc = acc[i + 6:]; paste = None; show()
            elif acc.startswith("\x1b[200~"):
                paste, acc = "", acc[6:]
            elif acc.startswith("\x1b"):
                if len(acc) < 6: break
                acc = acc[1:]
            elif acc[0] == "\r":
                out.write("\r\nSUBMIT:" + box + "\r\n"); box = ""; acc = acc[1:]; show()
            else:
                box += acc[0]; acc = acc[1:]; show()
    """#

    @Test("Live tmux: a paste Hermes never saw end gets its end mark again, then its Enter submits it")
    func hermesStuckPaste() throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Named for the agent (its path is what the guard sees: python
        // re-execs, so `exec -a` would not show).
        for name in ["hermes", "kimi"] {
            try Self.stuckPasteAgent.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }
        // Window 0 is Hermes; window 1 the same input under another agent's name.
        Self.sh("tmux new-session -d -s bromure -x 100 -y 20 \"python3 \(dir.path)/hermes\" "
                + "&& tmux new-window -t bromure:1 \"python3 \(dir.path)/kimi\"", env: env)
        Thread.sleep(forTimeInterval: 0.8)
        func pane(_ i: Int) -> String { Self.sh("tmux capture-pane -p -t bromure:\(i)", env: env) }

        let out = Self.sh(PaneTypeGuard.typeCommand(target: .index(0), text: "what is 2+2"), env: env)
        #expect(PaneTypeGuard.typed(in: out), Comment(rawValue: out))
        #expect(pane(0).contains("SUBMIT:what is 2+2"))
        // Its end mark goes once, for the stuck paste only: the next one
        // shows at once, and gets none (Hermes would type a stray one).
        let again = Self.sh(PaneTypeGuard.typeCommand(target: .index(0), text: "and 3+3"), env: env)
        #expect(PaneTypeGuard.typed(in: again))
        #expect(pane(0).contains("SUBMIT:and 3+3"))
        // Another agent gets no end mark of Bromure's: its paste stays stuck.
        let other = Self.sh(PaneTypeGuard.typeCommand(target: .index(1), text: "hello"), env: env)
        #expect(!PaneTypeGuard.typed(in: other))
        #expect(!pane(1).contains("SUBMIT:"))
    }

    // MARK: P2 — a message arrives whole: one paste, any size, CRLF or not

    @Test("Large text is staged in pieces under the argv cap; the type pastes it from the file")
    func stagingPlan() {
        let big = String(repeating: "abcdefghi\n", count: 20_000)   // 200 KB
        #expect(PaneTypeGuard.needsStaging(big))
        #expect(!PaneTypeGuard.needsStaging("short"))
        let path = PaneTypeGuard.newStagePath()
        let steps = PaneTypeGuard.stageCommands(big, path: path)
        #expect(steps.count > 2)
        #expect(steps.allSatisfy { $0.utf8.count < 100_000 })
        let cmd = PaneTypeGuard.typeCommand(target: .index(1), text: big, staged: path)
        #expect(cmd.utf8.count < 20_000)
        #expect(cmd.contains("paste-buffer -p -r -d"))
        #expect(cmd.contains("rm -f '\(path)'"))
        #expect(!cmd.contains("send-keys -t \"$_bt\" -l"))
        // A path that isn't ours is never interpolated.
        #expect(PaneTypeGuard.stageCommands("x", path: "/tmp/x; rm -rf ~").isEmpty)
    }

    @Test("Outcome: only the success marker is 'typed'; a type that ran and failed is a failure")
    @MainActor
    func outcomeParse() {
        #expect(ChatQueueStore.Outcome.of(PaneTypeGuard.typedMarker + "\n") == .typed)
        #expect(ChatQueueStore.Outcome.of("") == .failed)
        #expect(ChatQueueStore.Outcome.of("command too long\n") == .failed)
        #expect(ChatQueueStore.Outcome.of(nil) == .unreachable)
        #expect(ChatQueueStore.Outcome.of(PaneTypeGuard.heldMarker) == .held)
        #expect(ChatQueueStore.Outcome.of(PaneTypeGuard.refusedMarker + " shell") == .refused(.shell))
    }

    @Test("Live tmux: CRLF text is one message; 20 KB and 200 KB arrive byte for byte")
    func pasteWhole() async throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pw-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin", "LC_ALL": "en_US.UTF-8"]
        defer { Self.sh("tmux kill-server", env: env) }
        let out = dir.appendingPathComponent("out")
        // The "agent": raw mode, no echo, every byte it gets into a file —
        // and, like any TUI, its screen moves when a Return comes in (the
        // type confirms its Enter by that).
        let script = dir.appendingPathComponent("agent.pl")
        try #"""
        binmode STDIN; $| = 1;
        open(my $o, ">>", $ARGV[0]) or die; binmode $o; select((select($o), $| = 1)[0]);
        while (sysread(STDIN, my $b, 65536)) { print $o $b; print STDOUT "\r\nRECEIVED\r\n" if $b =~ /\r/; }
        """#.write(to: script, atomically: true, encoding: .utf8)
        let agent = "bash -c 'stty raw -echo; exec -a kimi perl \(script.path) \(out.path)'"
        Self.sh("tmux new-session -d -s bromure -x 120 -y 30 \"\(agent)\"", env: env)
        Thread.sleep(forTimeInterval: 0.6)

        let crlf = "first line\r\nsecond line\r\nthird é 😀"
        let mid = String((0..<2_100).map { _ in "abcdefghi\n" }.joined().prefix(20_000))
        let huge = String(repeating: "0123456789abcdef é\r\n", count: 10_000)   // ~210 KB, CRLF
        for text in [crlf, mid, huge] {
            try? Data().write(to: out)
            Self.sh("tmux respawn-pane -k -t bromure:0 \"\(agent)\"", env: env)
            Thread.sleep(forTimeInterval: 0.5)
            let res = await PaneTypeGuard.runType(target: .index(0), text: text) { Self.sh($0, env: env) }
            #expect(res.map(PaneTypeGuard.typed(in:)) == true)
            var got = Data()
            for _ in 0..<50 {
                Thread.sleep(forTimeInterval: 0.1)
                got = (try? Data(contentsOf: out)) ?? Data()
                if got.last == 0x0D { break }
            }
            let want = Data(PaneTypeGuard.normalizedText(text).utf8) + Data([0x0D])
            #expect(got.count == want.count)
            #expect(got == want)
            // One message: the only Return is the final one.
            #expect(got.filter { $0 == 0x0D }.count == 1)
        }
        // No staged file left behind.
        let left = (try? FileManager.default.contentsOfDirectory(atPath: "/tmp"))?
            .filter { $0.hasPrefix("bromure-msg-") } ?? []
        #expect(left.isEmpty)
    }

    @Test("Live tmux: a type command that fails (no such server) is a failure, not a success")
    func failingTypeIsNotSuccess() async throws {
        guard let tmux = Self.tmuxPath() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = (tmux as NSString).deletingLastPathComponent
        let env = ["TMUX_TMPDIR": dir.path, "PATH": "\(bin):/usr/bin:/bin"]
        let res = await PaneTypeGuard.runType(target: .index(0), text: "hello") { Self.sh($0, env: env) }
        #expect(ChatQueueStore.Outcome.of(res) != .typed)
    }
}
