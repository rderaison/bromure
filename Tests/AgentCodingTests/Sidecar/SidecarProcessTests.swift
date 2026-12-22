import Foundation
import Testing

@Suite("Mac Sidecar: commands, sockets and branch names")
struct MacSidecarProcessTests {
    private func sh(_ script: String, stdin: Data? = nil, timeout: TimeInterval = 20,
                    onOutput: ((Data) -> Void)? = nil) -> (HostProcess.Result, took: TimeInterval) {
        let t = Date()
        let r = HostProcess.run(executable: "/bin/bash", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"],
                                stdin: stdin, timeout: timeout, onOutput: onOutput)
        return (r, Date().timeIntervalSince(t))
    }

    @Test("both streams, the status, and what goes in")
    func plain() {
        let big = Data(repeating: 0x61, count: 400_000)
        let (r, _) = sh("cat; echo no >&2; exit 3", stdin: big)
        #expect(r.status == 3)
        #expect(r.stdout.utf8.count == big.count)
        #expect(r.stderr == "no\n")
        #expect(!r.timedOut)
        // It ends without reading its input.
        #expect(sh("exit 0", stdin: big).0.status == 0)
        #expect(HostProcess.run(executable: "/no/such", args: [], env: [:], timeout: 5).status == 127)
    }

    @Test("a child left behind doesn't hold the command", .timeLimit(.minutes(1)))
    func leftover() {
        let (r, took) = sh("sleep 30 & echo done")
        #expect(r.stdout == "done\n")
        #expect(r.status == 0 && !r.timedOut)
        #expect(took < 15)
    }

    @Test("a command past its time is stopped, with what it started", .timeLimit(.minutes(1)))
    func timeout() throws {
        let (r, took) = sh("(sleep 60) & echo $!; trap '' TERM; sleep 60; sleep 60", timeout: 1)
        #expect(r.timedOut)
        #expect(took < 15)
        let child = try #require(pid_t(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(child, 0) != 0)
        // Closed its streams, still runs.
        #expect(sh("exec >&- 2>&-; sleep 60", timeout: 1).0.timedOut)
    }

    @Test("output by line, the last one too")
    func lines() {
        var split = LineSplitter(), got: [String] = []
        _ = sh("printf 'one\\r\\n10%%\\r20%%\\nh\\303'; sleep 0.2; printf '\\251llo\\nlast'") { got += split.append($0) }
        if let l = split.finish() { got.append(l) }
        #expect(got == ["one", "10%", "20%", "héllo", "last"])
        #expect(split.finish() == nil)
    }

    @Test("an accept that fails is tried again")
    func accepting() {
        var answers: [(Int32, Int32)] = [(-1, EMFILE), (-1, EINTR), (-1, ECONNABORTED), (900, 0), (-1, EBADF)]
        var taken: [Int32] = [], failures = 0
        AcceptLoop.run(3, pause: 0, failed: { _ in failures += 1 }, accept: { _ in
            let (fd, e) = answers.removeFirst(); errno = e; return fd
        }) { taken.append($0) }
        #expect(taken == [900])
        #expect(failures == 3)
        #expect(answers.isEmpty)
    }

    @Test("a branch's checkout is its own")
    func checkout() {
        let list = """
        worktree /r
        HEAD 1
        branch refs/heads/main

        worktree /w/login-2
        HEAD 1
        branch refs/heads/wt/login-2

        worktree /w/login
        HEAD 1
        branch refs/heads/wt/login
        """
        #expect(WorktreeNames.checkout(of: "wt/login", in: list) == "/w/login")
        #expect(WorktreeNames.checkout(of: "wt/log", in: list) == nil)
    }
}
