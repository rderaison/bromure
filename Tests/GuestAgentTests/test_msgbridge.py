import contextlib
import io
import json
import os
import socket
import tempfile
import threading
import unittest

from guest import load


class Bridge(unittest.TestCase):
    def setUp(self):
        self.m = load("bromure-msgbridge")
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.m.INBOX = os.path.join(d.name, "inbox.jsonl")
        self.m.INBOX_SENT = os.path.join(d.name, "inbox-sent.json")

    def drain(self, *a):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.m.drain(*a)
        r = json.loads(buf.getvalue())
        return [i["text"] for i in r["messages"]], r["batch"]

    def test_a_message_goes_only_once_the_host_has_it(self):
        self.m.append_inbox({"text": "one"})
        self.assertEqual(self.drain("-")[0], ["one"])          # the reply is lost
        self.m.append_inbox({"text": "two"})
        got, batch = self.drain("-")
        self.assertEqual(got, ["one", "two"])
        self.m.append_inbox({"text": "three"})
        got, batch2 = self.drain(batch)
        self.assertEqual(got, ["three"])
        self.assertEqual(self.drain(batch2)[0], [])
        self.assertEqual(os.path.getsize(self.m.INBOX), 0)

    def test_a_host_that_acknowledges_nothing_gets_each_once(self):
        self.m.append_inbox({"text": "one"})
        self.assertEqual(self.drain()[0], ["one"])
        self.assertEqual(self.drain()[0], [])

    def test_the_line_is_in_the_file_before_the_lock_goes(self):
        real, sizes = self.m.fcntl.flock, []

        def flock(f, op):
            if op == self.m.fcntl.LOCK_UN:
                sizes.append(os.path.getsize(self.m.INBOX))
            real(f, op)
        self.m.fcntl = type("F", (), dict(vars(self.m.fcntl), flock=staticmethod(flock)))
        self.m.append_inbox({"text": "one"})
        self.assertGreater(sizes[0], 0)

    def test_a_silent_slack_socket_is_opened_again(self):
        self.m.SLACK_SILENCE = 0.2
        peers, waits = [], []

        class Stop(BaseException):
            pass

        def connect(url, timeout=None):
            waits.append(timeout)
            if len(waits) == 2:
                raise Stop
            ours, theirs = socket.socketpair()
            peers.append(theirs)
            ours.settimeout(timeout)
            return ours
        self.m.ws_connect = connect
        self.m.slack_config = lambda: {"appToken": "xapp-1"}
        self.m.slack_status = lambda **k: None
        self.m.slack_api = lambda *a, **k: (True, {"url": "wss://x"})
        self.m.time = type("T", (), {"sleep": staticmethod(lambda s: None)})

        def run():
            with contextlib.suppress(Stop), contextlib.redirect_stderr(io.StringIO()):
                self.m.slack_loop()
        t = threading.Thread(target=run, daemon=True)
        t.start()
        t.join(5)
        self.assertFalse(t.is_alive(), "still reading a socket nobody writes to")


if __name__ == "__main__":
    unittest.main()
