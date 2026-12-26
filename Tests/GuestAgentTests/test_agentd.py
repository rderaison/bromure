import json
import os
import pty
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest

from guest import load


class Case(unittest.TestCase):
    def setUp(self):
        self.m = load("bromure-agentd")
        self.logs = []
        self.m.log = lambda *a: self.logs.append(" ".join(map(str, a)))
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.dir = os.path.realpath(d.name)


class Tmux(Case):
    def tmux(self, answer):
        """tmux answers `answer` to everything: (exit code, stderr), or an
        exception to raise."""
        def client(args, timeout=None):
            if isinstance(answer, Exception):
                raise answer
            return subprocess.CompletedProcess(args, answer[0], "", answer[1])
        self.m._tmux_client = client

    def test_only_tmux_saying_so_means_the_session_is_gone(self):
        gone = ["can't find session: bromure", "no server running on /tmp/tmux-1000/default",
                "error connecting to /tmp/tmux-1000/default (No such file or directory)"]
        unknown = [(1, ""), (1, "error connecting to /tmp/t (Resource temporarily unavailable)"),
                   (0, "access not allowed"), subprocess.TimeoutExpired("tmux", 15),
                   OSError(11, "Resource temporarily unavailable"), OSError(12, "Cannot allocate memory")]
        for g in gone:
            self.tmux((1, g))
            self.assertIs(self.m._session_state(), False, g)
        for u in unknown:
            self.tmux(u)
            self.assertIsNone(self.m._session_state(), u)
            self.assertFalse(self.m._has_session())
        self.tmux((0, ""))
        self.assertIs(self.m._session_state(), True)

    def test_the_vm_powers_off_only_after_a_run_of_gone_answers(self):
        def ends(states):
            gone = 0
            for i, s in enumerate(states):
                over, gone = self.m._session_over(s, gone)
                if over:
                    return i
            return None
        self.assertIsNone(ends([True, None, None, None, None, True]))
        self.assertIsNone(ends([True, False, True, False, None, False, False]))
        self.assertEqual(ends([True, False, False, False]), 3)

    def test_the_monitor_outlives_a_failed_probe(self):
        states = iter([True, None, None, None, None, False, True, False, False, False])
        powered = []
        self.m._session_state = lambda: next(states)
        self.m.signal_reboot_if_pending = lambda: None
        self.m._have_sudo = lambda: False
        self.m._sandbox_ctl = lambda op, **k: powered.append(op)
        self.m._SANDBOX["control_socket"] = "x"
        self.m.time = type("T", (), {"sleep": staticmethod(lambda s: None)})
        self.m.session_monitor_service()
        self.assertEqual(powered, ["poweroff"])
        self.assertIsNone(next(states, None), "gave up before the session was really gone")

    def test_a_timed_out_tmux_never_publishes_an_empty_roster(self):
        self.m.OUTBOX = self.dir
        tabs = os.path.join(self.dir, "tabs.txt")
        with open(tabs, "w") as f:
            f.write("0\t1\tbash\n")
        self.m.signal_reboot_if_pending = lambda: None
        self.tmux(subprocess.TimeoutExpired("tmux", 15))
        self.m.publish_roster()
        self.assertTrue(open(tabs).read())
        self.tmux((1, "no server running on /tmp/x"))
        self.m.publish_roster()
        self.assertEqual(open(tabs).read(), "")


class Configs(Case):
    def setUp(self):
        super().setUp()
        self.m.HOME = self.m.HOME_MOUNT = self.dir
        # A slow parse holds each writer between its read and its write.
        real = json.load

        def slow(f):
            v = real(f)
            time.sleep(0.01)
            return v
        self.m.json = type("J", (), dict(vars(json), load=staticmethod(slow)))

    def together(self, fns):
        errors = []

        def run(fn):
            try:
                fn()
            except Exception as e:  # noqa: BLE001
                errors.append(e)
        ts = [threading.Thread(target=run, args=(f,)) for f in fns]
        [t.start() for t in ts]
        [t.join() for t in ts]
        self.assertEqual(errors, [])

    def test_tasks_launched_together_all_keep_their_trust(self):
        dirs = []
        for i in range(12):
            dirs.append(os.path.join(self.dir, "repo%d" % i))
            os.mkdir(dirs[-1])
        path = os.path.join(self.dir, ".claude.json")
        with open(path, "w") as f:
            json.dump({"mine": 1}, f)
        os.chmod(path, 0o600)
        self.together([lambda d=d: self.m._pretrust("claude", d) for d in dirs]
                      + [lambda: self.m._preaccept_yolo("claude"),
                         lambda: self.m._approve_claude_api_key("k" * 20)])
        cfg = json.load(open(path))
        self.assertEqual([d for d in dirs if not cfg["projects"].get(d, {}).get("hasTrustDialogAccepted")], [])
        self.assertTrue(cfg["bypassPermissionsModeAccepted"])
        self.assertEqual(cfg["customApiKeyResponses"]["approved"], ["k" * 20])
        self.assertEqual(cfg["mine"], 1)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertEqual([n for n in os.listdir(self.dir) if ".tmp" in n], [])

    def test_a_linked_config_stays_a_link(self):
        real = os.path.join(self.dir, "dotfiles.json")
        with open(real, "w") as f:
            f.write("{}")
        link = os.path.join(self.dir, ".claude.json")
        os.symlink(real, link)
        self.m._pretrust("claude", self.dir)
        self.assertTrue(os.path.islink(link))
        self.assertIn("projects", json.load(open(real)))

    def test_a_worktree_added_while_another_goes_keeps_its_entry(self):
        os.environ["HOME"], home = self.dir, os.environ.get("HOME")
        self.addCleanup(lambda: os.environ.__setitem__("HOME", home or ""))
        for i in range(20):
            self.m._wt_registry_add("r", "old%d" % i, "main", "d", "claude")
        real = self.m._replace_file

        def slow(*a, **k):
            time.sleep(0.005)
            real(*a, **k)
        self.m._replace_file = slow
        self.together([lambda i=i: self.m._wt_registry_del("r", "old%d" % i) for i in range(20)]
                      + [lambda i=i: self.m._wt_registry_add("r", "new%d" % i, "main", "d", "claude")
                         for i in range(20)])
        left = {row[0] for row in self.m._read_registry("r")}
        self.assertEqual(left, {"new%d" % i for i in range(20)})

    def test_grok_is_asked_about_the_file_it_reads(self):
        shim = "/mnt/bromure-meta/bromure-delegation-mcp.py"
        os.mkdir(os.path.join(self.dir, ".grok"))
        with open(os.path.join(self.dir, ".grok", "user-settings.json"), "w") as f:
            json.dump({"mcpServers": {"delegation": {"args": [shim]}}}, f)
        self.assertFalse(self.m._user_scope_mcp_has("grok", shim))
        with open(os.path.join(self.dir, ".claude.json"), "w") as f:
            json.dump({"mcpServers": {"delegation": {"args": [shim]}}}, f)
        self.assertTrue(self.m._user_scope_mcp_has("grok", shim))


class Docker(Case):
    def test_a_hung_dockerd_keeps_the_last_list_and_the_loop(self):
        m = self.m
        m.OUTBOX = self.dir
        m._docker_running = lambda: True
        with open(os.path.join(self.dir, "docker.txt"), "w") as f:
            f.write("before")
        passed = []

        def run(args, **k):
            passed.append(k.get("timeout"))
            raise subprocess.TimeoutExpired(args, k.get("timeout"))
        m.subprocess = type("S", (), dict(vars(subprocess), run=staticmethod(run)))
        ticks = []

        def sleep(s):
            ticks.append(s)
            if len(ticks) == 2:
                m._RUNNING.clear()
        m.time = type("T", (), {"sleep": staticmethod(sleep)})
        m._RUNNING.set()
        m.docker_loop_service()
        self.assertEqual(open(os.path.join(self.dir, "docker.txt")).read(), "before")
        self.assertEqual(passed, [m.DOCKER_STATUS_TIMEOUT] * 2)


class Proxy(Case):
    def test_a_bridge_dockerd_added_later_is_let_in(self):
        m = self.m
        asked, served = [], []
        out = ["", "3: br-1 inet 192.168.48.1/20 scope global br-1\n"]
        m.subprocess = type("S", (), dict(vars(subprocess), check_output=staticmethod(
            lambda *a, **k: (asked.append(1), out[min(len(asked) - 1, 1)])[1])))
        m._bridge_log = lambda *a: None
        m._bridge = lambda conn, *a: served.append(conn)
        peers = iter([("c1", ("192.168.48.2", 1)), ("c2", ("192.168.48.3", 1))])

        class Listener:
            def setsockopt(self, *a): pass
            def bind(self, a): pass
            def listen(self, n): pass
            def accept(self): return next(peers)
        m.socket = type("S", (), dict(vars(socket), socket=lambda *a: Listener()))
        m._client_preamble = lambda a: b""
        with self.assertRaises(StopIteration):
            m.bridge_http_proxy_service()
        time.sleep(0.2)
        self.assertEqual(served, ["c1", "c2"])
        self.assertEqual(len(asked), 2, "asked at start, then once for the first stranger")


class Interactive(Case):
    """_run_interactive, as the host drives it over the vsock."""

    def run_it(self, req, frames, timeout=15):
        m = self.m
        m.META = "/nonexistent"
        m.openshell_requested = lambda: False
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        t = threading.Thread(target=lambda: (m._run_interactive(theirs, req), theirs.close()), daemon=True)
        t.start()
        for f in frames:
            if callable(f):
                f()
            else:
                ours.sendall(m._frame(*f))
        ours.settimeout(timeout)
        out, code, buf = b"", None, b""
        while True:
            try:
                chunk = ours.recv(65536)
            except socket.timeout:
                return out, "HUNG"
            if not chunk:
                return out, code
            buf += chunk
            while len(buf) >= 5 and len(buf) >= 5 + struct.unpack(">I", buf[1:5])[0]:
                n = struct.unpack(">I", buf[1:5])[0]
                kind, payload, buf = buf[0], buf[5:5 + n], buf[5 + n:]
                if kind == m.FRAME_DATA:
                    out += payload
                elif kind == m.FRAME_EXIT:
                    code = struct.unpack(">i", payload)[0]

    def test_the_end_of_stdin_reaches_the_command(self):
        for text in (b"hello\n", b"no newline", b""):
            out, code = self.run_it({"cmd": "cat; echo ended"},
                                    [(self.m.FRAME_DATA, text), (self.m.FRAME_EOF,)])
            self.assertEqual(code, 0, (text, out))
            self.assertIn(b"ended", out)
            self.assertIn(text.strip(), out)

    def test_a_program_in_raw_mode_is_not_typed_a_control_d(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        keys = self.m._PtyInput()
        self.assertEqual(keys._eof_keys(master), b"\x04")
        import tty
        tty.setraw(slave)
        self.assertEqual(keys._eof_keys(master), b"")

    def test_closing_a_view_types_nothing_into_its_tab(self):
        self.m.ensure_sandbox_server = lambda *a: True
        self.m._wait_session_step = lambda: None
        self.m._view_attach_command = lambda *a: "cat; echo ended"
        out, code = self.run_it({"view": "v"}, [(self.m.FRAME_EOF,)], timeout=2)
        self.assertEqual(code, "HUNG")
        self.assertNotIn(b"ended", out)

    def test_a_large_paste_into_a_program_that_echoes_it_gets_through(self):
        line = b"x" * 99 + b"\n"
        n = 6000
        cmd = "stty raw -echo; echo READY; head -c %d | tee /dev/tty | wc -c; stty sane" % (len(line) * n)
        frames = [lambda: time.sleep(1)] + [(self.m.FRAME_DATA, line * 600)] * (n // 600)
        out, code = self.run_it({"cmd": cmd}, frames, timeout=20)
        self.assertEqual(code, 0)
        self.assertIn(str(len(line) * n).encode(), out)



class Loopback(Case):
    def test_the_host_hears_when_the_server_ends_its_answer(self):
        self.m._loopback_log = lambda *a: None
        host, guest = socket.socketpair()
        ours, server = socket.socketpair()
        self.m._loopback_connect = lambda port: (ours, "127.0.0.1")
        done = []

        class Guest:
            """A vsock as Linux closes it: with a recv() waiting, close()
            alone tells the other end nothing."""
            def shutdown(self, how):
                if how == socket.SHUT_RDWR:
                    done.append("shutdown")
                guest.shutdown(how)

            def close(self):
                done.append("close")

            def __getattr__(self, name):
                return getattr(guest, name)

        t = threading.Thread(target=self.m._loopback_handle, args=(Guest(),), daemon=True)
        t.start()
        host.sendall(b"8000\nGET / HTTP/1.0\r\n\r\n")
        self.assertTrue(server.recv(100).startswith(b"GET / "))
        server.sendall(b"HTTP/1.0 200 OK\r\n\r\nhi")
        server.close()
        host.settimeout(5)
        got = b""
        while chunk := host.recv(100):
            got += chunk
        self.assertTrue(got.endswith(b"hi"))
        t.join(5)
        self.assertEqual(done, ["shutdown", "close"])
        host.close(); guest.close(); ours.close()


if __name__ == "__main__":
    unittest.main()
