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


if __name__ == "__main__":
    unittest.main()
